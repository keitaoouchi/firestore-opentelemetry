<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Closure;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\Context\Context;
use Throwable;

/**
 * A reusable cursor session for lazy iterators, started when results are first read.
 *
 * The span gets the context that is current when the results are read,
 * which is when the RPCs run. It is made current only during each step,
 * never between steps, so code that runs between two reads does not
 * become its child. Rewinding ends any active generation and returns to Idle.
 *
 * @internal
 */
final class LazySpan
{
    private const IDLE = 0;
    private const ACTIVE = 1;
    private const PASSTHROUGH = 2;
    private const TERMINAL = 3;

    private ?SpanInterface $span = null;
    private int $state = self::IDLE;

    /**
     * @param Closure(): ?SpanInterface $start
     */
    public function __construct(private readonly Closure $start) {}

    /**
     * Ends any active generation and resets the session so re-iteration can start a fresh span.
     */
    public function reset(): void
    {
        $this->end();
        $this->state = self::IDLE;
    }

    /**
     * Runs one step of the iteration inside the span.
     *
     * @template T
     * @param Closure(): T $step
     * @return T
     */
    public function step(Closure $step): mixed
    {
        if ($this->state === self::IDLE) {
            $span = ($this->start)();
            if ($span === null) {
                $this->state = self::PASSTHROUGH;

                return $step();
            }
            $this->span = $span;
            $this->state = self::ACTIVE;
        }

        if ($this->state !== self::ACTIVE || $this->span === null) {
            return $step();
        }

        $span = $this->span;
        $scope = $span->storeInContext(Context::getCurrent())->activate();

        try {
            return $step();
        } catch (Throwable $e) {
            Recorder::recordError($span, $e);
            $this->end();

            throw $e;
        } finally {
            $scope->detach();
        }
    }

    /** Ends the active span, if started. Later calls do nothing until reset(). */
    public function end(): void
    {
        if ($this->state === self::ACTIVE && $this->span !== null) {
            $span = $this->span;
            $this->span = null;
            $this->state = self::TERMINAL;
            $span->end();
        }
    }

    public function __destruct()
    {
        $this->end();
    }
}
