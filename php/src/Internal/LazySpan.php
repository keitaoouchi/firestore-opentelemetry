<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Closure;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\Context\Context;
use Throwable;

/**
 * A span over lazy results, started when they are first read.
 *
 * The span gets the context that is current when the results are read,
 * which is when the RPCs run. It is made current only during each step,
 * never between steps, so code that runs between two reads does not
 * become its child.
 *
 * @internal
 */
final class LazySpan
{
    private ?SpanInterface $span = null;
    private bool $ended = false;

    /**
     * @param Closure(): SpanInterface $start
     */
    public function __construct(private readonly Closure $start)
    {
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
        if ($this->ended) {
            return $step();
        }
        $this->span ??= ($this->start)();
        $scope = $this->span->storeInContext(Context::getCurrent())->activate();
        try {
            return $step();
        } catch (Throwable $e) {
            Recorder::recordError($this->span, $e);
            $this->end();

            throw $e;
        } finally {
            $scope->detach();
        }
    }

    /** Ends the span, if it started. Later calls do nothing. */
    public function end(): void
    {
        if (!$this->ended && $this->span !== null) {
            $this->ended = true;
            $this->span->end();
        }
    }

    public function __destruct()
    {
        $this->end();
    }
}
