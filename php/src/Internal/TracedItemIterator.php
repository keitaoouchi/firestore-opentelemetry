<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\Cloud\Core\Iterator\ItemIterator;

/**
 * An ItemIterator whose page fetches run inside an operation span.
 *
 * listDocuments() and collections() return an ItemIterator and fetch pages
 * only when it is iterated. This takes the place of the returned iterator,
 * so callers still get an ItemIterator, and ends the span when the items
 * run out or the iterator is released.
 *
 * @internal
 * @template T
 * @extends ItemIterator<T>
 */
final class TracedItemIterator extends ItemIterator
{
    /**
     * @param ItemIterator<T> $inner
     */
    public function __construct(private readonly ItemIterator $inner, private readonly LazySpan $span)
    {
        // The parent's state is unused: every method delegates to $inner.
    }

    #[\Override]
    public function nextResultToken()
    {
        return $this->inner->nextResultToken();
    }

    #[\Override]
    public function iterateByPage()
    {
        return $this->inner->iterateByPage();
    }

    #[\Override]
    #[\ReturnTypeWillChange]
    public function rewind()
    {
        return $this->span->step(fn () => $this->inner->rewind());
    }

    #[\Override]
    public function current(): mixed
    {
        return $this->span->step(fn () => $this->inner->current());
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
        return $this->span->step(fn () => $this->inner->next());
    }

    #[\Override]
    public function valid(): bool
    {
        $valid = $this->span->step(fn () => $this->inner->valid());
        if (!$valid) {
            $this->span->end();
        }

        return $valid;
    }
}
