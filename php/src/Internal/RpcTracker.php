<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use OpenTelemetry\API\Trace\SpanInterface;
use Throwable;

/**
 * Records one RPC attempt, either as its own span or as events on the
 * operation span (rpc_spans: event, like the Node.js client).
 *
 * @internal
 */
final class RpcTracker
{
    private int $responses = 0;
    private bool $ended = false;

    private function __construct(
        private readonly SpanInterface $span,
        private readonly string $rpc,
        private readonly bool $events,
    ) {
    }

    /** The RPC has its own span, from the call until the response or the end of the stream. */
    public static function span(SpanInterface $span, string $rpc): self
    {
        return new self($span, $rpc, false);
    }

    /** The RPC is recorded as events on $span, the operation span. */
    public static function events(SpanInterface $span, string $rpc): self
    {
        $span->addEvent("Firestore.$rpc: Start");

        return new self($span, $rpc, true);
    }

    public function response(): void
    {
        $this->responses++;
        if ($this->events && $this->responses === 1) {
            $this->span->addEvent("Firestore.{$this->rpc}: First response received");
        }
    }

    /**
     * @param bool $stream Whether to record the number of responses.
     */
    public function end(?Throwable $exception = null, bool $stream = false): void
    {
        if ($this->ended) {
            return;
        }
        $this->ended = true;
        if ($this->events) {
            if ($exception === null) {
                $this->span->addEvent(
                    "Firestore.{$this->rpc}: Completed",
                    $stream ? ['gcp.firestore.response_count' => $this->responses] : [],
                );
            }

            return;
        }
        if ($exception !== null) {
            Recorder::recordError($this->span, $exception);
        }
        if ($stream) {
            $this->span->setAttribute('gcp.firestore.response_count', $this->responses);
        }
        $this->span->end();
    }
}
