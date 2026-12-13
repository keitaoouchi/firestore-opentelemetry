<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\Cloud\Core\Iterator\ItemIterator;
use Google\Cloud\Core\Iterator\PageIterator;
use Iterator;

/**
 * An ItemIterator whose page fetches run inside an operation span.
 *
 * listDocuments() and collections() return an ItemIterator and fetch pages
 * only when it is iterated. This takes the place of the returned iterator,
 * so callers still get an ItemIterator, and ends the span when the items
 * run out, the iterator is rewound, or the last session view is released.
 *
 * @internal
 * @template T
 * @extends ItemIterator<T>
 */
final class TracedItemIterator extends ItemIterator
{
    /** @var ?Iterator<mixed, mixed> */
    private ?Iterator $pages = null;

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
    public function iterateByPage(): Iterator
    {
        if ($this->pages !== null) {
            return $this->pages;
        }
        $inner = $this->inner->iterateByPage();

        return $this->pages = $inner instanceof PageIterator ? new TracedPageIterator($inner, $this->span) : $inner;
    }

    #[\Override]
    #[\ReturnTypeWillChange]
    public function rewind()
    {
        $this->span->reset();

        return $this->inner->rewind();
    }

    #[\Override]
    public function current(): mixed
    {
        return $this->span->step(fn() => $this->inner->current());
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
