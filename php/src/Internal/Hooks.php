<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use ArrayAccess;
use Fiber;
use Google\ApiCore\Middleware\MiddlewareInterface;
use Google\Cloud\Firestore\DocumentReference;
use Google\Cloud\Firestore\Transaction;
use Google\Cloud\Firestore\V1\Client\FirestoreClient as GapicClient;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\HookManager;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\HookManagerInterface;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\NoopHookManager;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\Context\Context;
use OpenTelemetry\Context\ScopeInterface;
use Throwable;
use WeakMap;

/**
 * Registers the hooks, once per process.
 *
 * A hook cannot be removed once registered, so registering twice would
 * record every operation twice. Instead the hooks look up the current
 * Recorder on each call, and registering again only replaces it: the
 * latest tracer provider and configuration win.
 *
 * @internal
 */
final class Hooks
{
    private static ?Recorder $recorder = null;
    private static bool $installed = false;

    /** @var ?WeakMap<GapicClient, true> */
    private static ?WeakMap $clients = null;

    /**
     * Per-fiber LIFO stack of frames opened by hookCall().
     * Storing the exact ScopeInterface we activated guarantees the post hook
     * detaches our own scope even if user code leaks a child scope, and avoids
     * attaching any sentinel context when instrumentation is disabled.
     *
     * @var array<int, list<?array{scope: ScopeInterface, span: SpanInterface, recordDocCount: bool}>>
     */
    private static array $active = [];

    public static function install(HookManagerInterface $hookManager, Recorder $recorder): void
    {
        self::$recorder = $recorder;
        if (self::$installed || $hookManager instanceof NoopHookManager) {
            return;
        }

        foreach (Operations::all() as $operation) {
            self::hookCall($hookManager, $operation);
        }
        self::hookRpcs($hookManager);
        self::$installed = true;
    }

    public static function recorder(): ?Recorder
    {
        return self::$recorder;
    }

    /**
     * Stops recording. The hooks stay registered and do nothing.
     */
    public static function uninstall(): void
    {
        self::$recorder = null;
    }

    private static function fiberKey(): int
    {
        $fiber = Fiber::getCurrent();

        return $fiber !== null ? spl_object_id($fiber) : 0;
    }

    /**
     * The pre hook starts a span and activates it; the post hook detaches that
     * exact scope and ends the span.
     */
    private static function hookCall(HookManagerInterface $hookManager, Traced $operation): void
    {
        $hookManager->hook(
            $operation->class,
            $operation->method,
            static function (object $subject, array $params) use ($operation): void {
                $fiberKey = self::fiberKey();
                // Push a null slot first so an exception thrown inside the pre hook
                // cannot cause the paired post hook to pop an enclosing operation's frame.
                self::$active[$fiberKey][] = null;
                $index = array_key_last(self::$active[$fiberKey]);

                $context = Context::getCurrent();
                $recorder = self::$recorder;
                if ($recorder === null || HookManager::disabled($context)) {
                    return;
                }
                $name = $operation->spanName($params);
                $attributeSubject = ($subject instanceof Transaction && ($params[0] ?? null) instanceof DocumentReference)
                    ? $params[0]
                    : $subject;
                $extra = $recorder->subjectAttributes($attributeSubject);
                $span = $recorder->startOperation($name, $recorder->attributes($name, Target::of($subject), $extra));

                try {
                    $scope = $span->storeInContext($context)->activate();
                } catch (Throwable $e) {
                    $span->end();

                    throw $e;
                }
                self::$active[$fiberKey][$index] = [
                    'scope' => $scope,
                    'span' => $span,
                    'recordDocCount' => $operation->shouldRecordDocCount($params),
                ];
            },
            static function (object $subject, array $params, mixed $result, ?Throwable $exception): void {
                $fiberKey = self::fiberKey();
                if (empty(self::$active[$fiberKey])) {
                    return;
                }
                $frame = array_pop(self::$active[$fiberKey]);
                if (self::$active[$fiberKey] === []) {
                    unset(self::$active[$fiberKey]);
                }
                if ($frame === null) {
                    return;
                }
                $frame['scope']->detach();
                $span = $frame['span'];
                if ($exception !== null) {
                    Recorder::recordError($span, $exception);
                } elseif ($frame['recordDocCount'] && ($count = Recorder::documentCount($result)) !== null) {
                    $span->setAttribute('gcp.firestore.doc_count', $count);
                }
                $span->end();
            },
        );
    }

    /**
     * RPC spans come from a gax middleware. Every generated client gets one
     * on construction, and pre-existing clients get one on first call stack build.
     */
    private static function hookRpcs(HookManagerInterface $hookManager): void
    {
        $hookManager->hook(
            GapicClient::class,
            '__construct',
            null,
            static function (GapicClient $client, array $params, mixed $result, ?Throwable $exception): void {
                if ($exception !== null) {
                    return;
                }
                $options = $params[0] ?? [];
                $endpoint = is_array($options) || $options instanceof ArrayAccess ? ($options['apiEndpoint'] ?? null) : null;
                $host = is_string($endpoint) && $endpoint !== '' ? $endpoint : null;
                self::ensureRpcMiddleware($client, $host);
            },
        );
        $hookManager->hook(
            GapicClient::class,
            'createCallStack',
            static function (GapicClient $client): void {
                self::ensureRpcMiddleware($client);
            },
        );
    }

    private static function ensureRpcMiddleware(GapicClient $client, ?string $host = null): void
    {
        self::$clients ??= new WeakMap();
        if (isset(self::$clients[$client])) {
            return;
        }
        $resolvedHost = ($host !== null ? Target::normalizeHost($host) : null)
            ?? Target::hostOf($client)
            ?? Target::DEFAULT_HOST;
        Target::rememberHost($client, $resolvedHost);
        $client->prependMiddleware(
            static fn(callable $next): MiddlewareInterface => new RpcMiddleware($next, $resolvedHost),
        );
        self::$clients[$client] = true;
    }
}
