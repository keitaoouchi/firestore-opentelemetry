<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use OpenTelemetry\API\Trace\SpanInterface;
use Throwable;

/**
 * Observes one RPC attempt and finishes its CLIENT span at most once.
 *
 * @internal
 */
final class RpcTracker
{
    private int $responses = 0;
    private bool $ended = false;

    public function __construct(private readonly SpanInterface $span) {}

    public function response(): void
    {
        $this->responses++;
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
        if ($exception !== null) {
            Recorder::recordError($this->span, $exception);
        }
        if ($stream) {
            $this->span->setAttribute('gcp.firestore.response_count', $this->responses);
        }
        $this->span->end();
    }

    public function __destruct()
    {
        // Ensures cancelled or abandoned async promises do not leak an open span.
        $this->end();
    }
}
