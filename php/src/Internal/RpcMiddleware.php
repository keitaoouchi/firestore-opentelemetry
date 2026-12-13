<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Closure;
use Google\ApiCore\Call;
use Google\ApiCore\Middleware\MiddlewareInterface;
use Google\ApiCore\ServerStream;
use Google\Cloud\Firestore\V1\BeginTransactionRequest;
use GuzzleHttp\Promise\Create;
use GuzzleHttp\Promise\PromiseInterface;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\HookManager;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Context\Context;
use Throwable;
use WeakMap;

/**
 * A gax middleware that records every RPC attempt of the generated client.
 *
 * Added with prependMiddleware(), it runs inside gax's retry middleware,
 * right before the transport, so each attempt gets its own span.
 *
 * @internal
 */
final class RpcMiddleware implements MiddlewareInterface
{
    /** @var ?WeakMap<SpanInterface, array<string, true>> */
    private static ?WeakMap $retriedTransactions = null;

    /** @var Closure(Call, array<mixed>): mixed */
    private readonly Closure $next;

    /**
     * @param callable(Call, array<mixed>): mixed $next The rest of the call stack: a
     *     MiddlewareInterface, or a Closure before google/gax 1.40.
     */
    public function __construct(callable $next, private readonly ?string $host)
    {
        $this->next = Closure::fromCallable($next);
    }

    /**
     * @param array<string, mixed> $options
     */
    #[\Override]
    public function __invoke(Call $call, array $options)
    {
        $recorder = Hooks::recorder();
        if ($recorder === null || HookManager::disabled()) {
            return ($this->next)($call, $options);
        }

        $method = $call->getMethod();
        $slash = strrpos($method, '/');
        $rpc = $slash === false ? $method : substr($method, $slash + 1);
        $request = $call->getMessage();

        // runTransaction retries an aborted transaction by beginning a new one
        // that names the previous one; deduplicate if gax retries BeginTransaction.
        if ($request instanceof BeginTransactionRequest) {
            $retryTx = $request->getOptions()?->getReadWrite()?->getRetryTransaction();
            if (is_string($retryTx) && $retryTx !== '') {
                self::recordTransactionRetry($retryTx);
            }
        }

        if ($recorder->rpcsAsEvents()) {
            $tracker = RpcTracker::events(Span::getCurrent(), $rpc);
            $scope = null;
        } else {
            $span = $recorder->startSpan(
                $rpc,
                SpanKind::KIND_CLIENT,
                $recorder->attributes($rpc, Target::ofRequest($request, $this->host)),
            );
            $tracker = RpcTracker::span($span, $rpc);
            // Current while the call starts, so transport-level instrumentation nests underneath.
            $scope = $span->storeInContext(Context::getCurrent())->activate();
        }

        try {
            $result = ($this->next)($call, $options);
        } catch (Throwable $e) {
            $tracker->end($e);

            throw $e;
        } finally {
            $scope?->detach();
        }

        if ($result instanceof PromiseInterface) {
            return $result->then(
                static function (mixed $response) use ($tracker): mixed {
                    $tracker->end();

                    return $response;
                },
                static function (mixed $reason) use ($tracker): PromiseInterface {
                    $tracker->end(Create::exceptionFor($reason));

                    return Create::rejectionFor($reason);
                },
            );
        }
        if ($result instanceof ServerStream) {
            return new TracedServerStream($result, $tracker);
        }
        // Bidirectional and client streams (Listen, Write) are not used by the
        // handwritten client; record their start only.
        $tracker->end();

        return $result;
    }

    private static function recordTransactionRetry(string $retryTransaction): void
    {
        $current = Span::getCurrent();
        if (!$current->isRecording()) {
            return;
        }
        self::$retriedTransactions ??= new WeakMap();
        $seen = self::$retriedTransactions[$current] ?? [];
        if (isset($seen[$retryTransaction])) {
            return;
        }
        $seen[$retryTransaction] = true;
        self::$retriedTransactions[$current] = $seen;
        $current->addEvent('Initiate transaction retry');
    }
}
