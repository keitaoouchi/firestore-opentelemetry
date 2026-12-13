<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\Cloud\Core\Iterator\PageIterator;

/**
 * A PageIterator sibling view sharing the same cursor session as its TracedItemIterator.
 *
 * @internal
 */
final class TracedPageIterator extends PageIterator
{
    public function __construct(private readonly PageIterator $inner, private readonly LazySpan $span)
    {
        // The parent's state is unused: every method delegates to $inner.
    }

    #[\Override]
    public function nextResultToken()
    {
        return $this->inner->nextResultToken();
    }

    #[\Override]
    #[\ReturnTypeWillChange]
    public function rewind()
    {
        $this->span->reset();

        return $this->inner->rewind();
    }

    /** @return ?array<mixed> */
    #[\Override]
    public function current(): mixed
    {
        /** @var ?array<mixed> */
        return $this->span->step(fn(): mixed => $this->inner->current());
    }

    #[\Override]
    public function key(): mixed
    {
        return $this->inner->key();
    }

    #[\Override]
    #[\ReturnTypeWillChange]
    public function next()
    {
        return $this->span->step(fn() => $this->inner->next());
    }

    #[\Override]
    public function valid(): bool
    {
        $valid = $this->span->step(fn() => $this->inner->valid());
        if (!$valid) {
            $this->span->end();
        }

        return $valid;
    }
}
