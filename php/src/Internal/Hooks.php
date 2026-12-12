<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\ApiCore\Middleware\MiddlewareInterface;
use Google\Cloud\Core\Iterator\ItemIterator;
use Google\Cloud\Firestore\V1\Client\FirestoreClient as GapicClient;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\HookManagerInterface;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\Context\Context;
use OpenTelemetry\Context\ContextKeyInterface;
use Throwable;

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

    public static function install(HookManagerInterface $hookManager, Recorder $recorder): void
    {
        self::$recorder = $recorder;
        if (self::$installed) {
            return;
        }
        self::$installed = true;

        foreach (Operations::all() as $operation) {
            match ($operation->shape) {
                Shape::Call, Shape::Transaction => self::hookCall($hookManager, $operation),
                Shape::Lazy => self::hookLazy($hookManager, $operation),
            };
        }
        self::hookRpcs($hookManager);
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

    /**
     * The pre hook starts a span and makes it current; the post hook ends it.
     *
     * The pre hook always attaches a context, so the post hook always has
     * one to detach. OWNED holds the span this hook started, or null when
     * it started none, so the post hook never ends a span it does not own.
     */
    private static function hookCall(HookManagerInterface $hookManager, Traced $operation): void
    {
        $hookManager->hook(
            $operation->class,
            $operation->method,
            static function (object $subject, array $params) use ($operation): void {
                $context = Context::getCurrent();
                $recorder = self::$recorder;
                if ($recorder === null) {
                    Context::storage()->attach($context->with(self::owned(), null));

                    return;
                }
                $name = $operation->spanName($params);
                $extra = $recorder->subjectAttributes($subject);
                if ($operation->shape === Shape::Transaction) {
                    $extra['gcp.firestore.transaction_type'] = 'READ_WRITE';
                    $extra['gcp.firestore.attempts_allowed'] = (int) ($params[$operation->options]['maxRetries'] ?? 5) + 1;
                }
                $span = $recorder->startOperation($name, $recorder->attributes($name, Target::of($subject), $extra));
                Context::storage()->attach($span->storeInContext($context)->with(self::owned(), $span));
            },
            static function (object $subject, array $params, mixed $result, ?Throwable $exception) use ($operation): void {
                $scope = Context::storage()->scope();
                if ($scope === null) {
                    return;
                }
                $span = $scope->context()->get(self::owned());
                $scope->detach();
                if (!$span instanceof SpanInterface) {
                    return;
                }
                if ($exception !== null) {
                    Recorder::recordError($span, $exception);
                } elseif ($operation->docCount && ($count = Recorder::documentCount($result)) !== null) {
                    $span->setAttribute('gcp.firestore.doc_count', $count);
                }
                $span->end();
            },
        );
    }

    /**
     * The post hook swaps the returned ItemIterator for one that traces its
     * iteration. A post hook replaces the return value only when the closure
     * declares a return type, hence ": mixed".
     */
    private static function hookLazy(HookManagerInterface $hookManager, Traced $operation): void
    {
        $hookManager->hook(
            $operation->class,
            $operation->method,
            null,
            static function (object $subject, array $params, mixed $result, ?Throwable $exception) use ($operation): mixed {
                $recorder = self::$recorder;
                if ($recorder === null || $exception !== null || !$result instanceof ItemIterator || $result instanceof TracedItemIterator) {
                    return $result;
                }
                $name = $operation->spanName($params);
                $attributes = $recorder->attributes($name, Target::of($subject), $recorder->subjectAttributes($subject));

                return new TracedItemIterator(
                    $result,
                    new LazySpan(static fn (): SpanInterface => $recorder->startOperation($name, $attributes)),
                );
            },
        );
    }

    /**
     * RPC spans come from a gax middleware. Every generated client gets one
     * as it is created, through a post hook on its constructor.
     */
    private static function hookRpcs(HookManagerInterface $hookManager): void
    {
        $hookManager->hook(
            GapicClient::class,
            '__construct',
            null,
            static function (GapicClient $client, array $params): void {
                $options = $params[0] ?? [];
                $endpoint = is_array($options) || $options instanceof \ArrayAccess ? ($options['apiEndpoint'] ?? null) : null;
                $host = is_string($endpoint) ? $endpoint : Target::DEFAULT_HOST;
                Target::rememberHost($client, $host);
                $client->prependMiddleware(
                    static fn (callable $next): MiddlewareInterface => new RpcMiddleware($next, $host),
                );
            },
        );
    }

    /**
     * @return ContextKeyInterface<?SpanInterface>
     */
    private static function owned(): ContextKeyInterface
    {
        static $key;

        return $key ??= Context::createKey(self::class . '::owned');
    }
}
