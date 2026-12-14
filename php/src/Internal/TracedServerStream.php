<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use BadMethodCallException;
use Google\ApiCore\ServerStream;
use Throwable;

/**
 * A ServerStream that reports its responses and its end to an RpcTracker.
 *
 * Firestore reads a stream through readAll(), a generator. The RPC ends when
 * the generator finishes, throws, or is released after the caller stops
 * reading early, as DocumentReference::snapshot() does after one response.
 *
 * @internal
 */
final class TracedServerStream extends ServerStream
{
    public function __construct(private readonly ServerStream $inner, private readonly RpcTracker $tracker)
    {
        parent::__construct($inner->getServerStreamingCall());
    }

    public function readAll()
    {
        $error = null;

        try {
            foreach ($this->inner->readAll() as $key => $response) {
                $this->tracker->response();
                yield $key => $response;
            }
        } catch (Throwable $e) {
            $error = $e;

            throw $e;
        } finally {
            $this->tracker->end($error, stream: true);
        }
    }

    public function getServerStreamingCall()
    {
        return $this->inner->getServerStreamingCall();
    }

    public function __clone(): void
    {
        throw new BadMethodCallException('TracedServerStream cannot be cloned.');
    }

    public function __destruct()
    {
        // A stream that is never read still ends its RPC.
        $this->tracker->end(stream: true);
    }
}
