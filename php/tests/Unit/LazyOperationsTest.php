<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\Cloud\Core\Iterator\ItemIterator;
use Google\Cloud\Core\Iterator\PageIterator;
use Google\Rpc\Code;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreAttributes;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\FakeTransport;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class LazyOperationsTest extends TestCase
{
    public function test_list_documents_traces_the_iteration(): void
    {
        $documents = $this->client()->collection('cities')->listDocuments();
        // @phpstan-ignore staticMethod.alreadyNarrowedType (checks at runtime that the hook keeps the declared return type)
        self::assertInstanceOf(ItemIterator::class, $documents);
        self::assertSame([], $this->names(), 'nothing runs until the results are read');

        $ids = [];
        foreach ($documents as $document) {
            $ids[] = $document->id();
        }

        self::assertSame(['tokyo', 'osaka'], $ids);
        self::assertSame(<<<TREE
            CollectionReference.ListDocuments
              ListDocuments
            TREE, $this->tree());
    }

    public function test_the_span_is_parented_where_the_results_are_read(): void
    {
        $documents = $this->client()->collection('cities')->listDocuments();
        $tracer = $this->tracerProvider->getTracer('test');
        $outer = $tracer->spanBuilder('reader')->startSpan();
        $scope = $outer->activate();

        try {
            iterator_to_array($documents);
        } finally {
            $scope->detach();
            $outer->end();
        }

        self::assertSame(<<<TREE
            reader
              CollectionReference.ListDocuments
                ListDocuments
            TREE, $this->tree());
    }

    public function test_code_between_reads_is_not_a_child(): void
    {
        $tracer = $this->tracerProvider->getTracer('test');
        foreach ($this->client()->collection('cities')->listDocuments() as $document) {
            $tracer->spanBuilder('between ' . $document->id())->startSpan()->end();
        }

        self::assertFalse($this->span('between tokyo')->getParentContext()->isValid());
    }

    public function test_list_collections(): void
    {
        $ids = array_map(static fn($c) => $c->id(), iterator_to_array($this->client()->document('users/alice')->collections()));

        self::assertSame(['notes', 'tags'], $ids);
        self::assertSame(<<<TREE
            DocumentReference.ListCollections
              ListCollectionIds
            TREE, $this->tree());
        self::assertSame('users', $this->span('DocumentReference.ListCollections')->getAttributes()->get('db.collection.name'));
    }

    public function test_an_iterator_dropped_after_the_first_item_still_ends_its_span(): void
    {
        foreach ($this->client()->collection('cities')->listDocuments() as $document) {
            break;
        }
        unset($document);

        self::assertContains('CollectionReference.ListDocuments', $this->names());
    }

    public function test_a_failed_page_marks_the_span(): void
    {
        $this->transport->on('ListDocuments', static fn() => FakeTransport::error(Code::PERMISSION_DENIED, 'denied'));

        try {
            iterator_to_array($this->client()->collection('cities')->listDocuments());
            self::fail('expected an exception');
        } catch (\Exception) {
        }

        self::assertSame(StatusCode::STATUS_ERROR, $this->span('CollectionReference.ListDocuments')->getStatus()->getCode());
    }

    public function test_iterate_by_page_shares_the_operation_span(): void
    {
        $documents = $this->client()->collection('cities')->listDocuments();
        $pages = $documents->iterateByPage();
        self::assertInstanceOf(PageIterator::class, $pages);
        self::assertSame([], $this->names(), 'iterateByPage does not read until iterated');

        $count = 0;
        foreach ($pages as $page) {
            self::assertIsArray($page);
            $count += count($page);
        }

        self::assertSame(2, $count);
        self::assertSame(<<<TREE
            CollectionReference.ListDocuments
              ListDocuments
            TREE, $this->tree());
    }

    public function test_rewinding_starts_a_new_span_after_completion_or_early_break(): void
    {
        $documents = $this->client()->collection('cities')->listDocuments();
        iterator_to_array($documents);
        iterator_to_array($documents);

        self::assertCount(
            2,
            array_filter($this->names(), static fn(string $n): bool => $n === 'CollectionReference.ListDocuments'),
        );

        foreach ($documents as $ignored) {
            break;
        }
        iterator_to_array($documents);

        self::assertCount(
            4,
            array_filter($this->names(), static fn(string $n): bool => $n === 'CollectionReference.ListDocuments'),
        );
    }

    public function test_read_time_attributes_apply_when_iterated(): void
    {
        $documents = $this->client()->collection('cities')->listDocuments();
        FirestoreAttributes::getCurrent()
            ->withAttribute('app.tenant', 't1')
            ->run(static fn() => iterator_to_array($documents));

        self::assertSame('t1', $this->span('CollectionReference.ListDocuments')->getAttributes()->get('app.tenant'));
    }
}
