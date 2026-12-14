<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\Cloud\Firestore\Aggregate;
use Google\Cloud\Firestore\Transaction;
use Google\Rpc\Code;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\FakeTransport;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class TransactionTest extends TestCase
{
    public function test_reads_and_the_commit_are_named_for_the_transaction(): void
    {
        $db = $this->client();
        $db->runTransaction(static function (Transaction $t) use ($db): void {
            $t->snapshot($db->document('cities/tokyo'));
            $t->runQuery($db->collection('cities')->limit(1));
            $t->runAggregateQuery($db->collection('cities')->addAggregation(Aggregate::count()));
            $t->documents(['cities/tokyo', 'cities/osaka']);
            $t->set($db->document('cities/kyoto'), ['n' => 3]);
        });

        self::assertSame(<<<TREE
            Transaction.Run
              BeginTransaction
              Transaction.Get.Document
                BatchGetDocuments
              Transaction.Get.Query
                RunQuery
              Transaction.Get.AggregationQuery
                RunAggregationQuery
              Transaction.Get.Documents
                BatchGetDocuments
              Transaction.Commit
                Commit
            TREE, $this->tree());
        self::assertSame(1, $this->span('Transaction.Get.Document')->getAttributes()->get('gcp.firestore.doc_count'));
        self::assertSame(2, $this->span('Transaction.Get.Query')->getAttributes()->get('gcp.firestore.doc_count'));
        self::assertSame(2, $this->span('Transaction.Get.Documents')->getAttributes()->get('gcp.firestore.doc_count'));
    }

    public function test_a_transaction_without_writes_rolls_back(): void
    {
        $db = $this->client();
        $db->runTransaction(static fn(Transaction $t) => $t->snapshot($db->document('cities/tokyo')), ['maxRetries' => 2]);

        self::assertSame(<<<TREE
            Transaction.Run
              BeginTransaction
              Transaction.Get.Document
                BatchGetDocuments
              Transaction.Rollback
                Rollback
            TREE, $this->tree());
    }

    public function test_an_aborted_commit_is_retried_inside_the_same_run(): void
    {
        $attempts = 0;
        $this->transport->on('Commit', static function ($request) use (&$attempts) {
            return ++$attempts === 1
                ? FakeTransport::error(Code::ABORTED, 'contention')
                : (new \Google\Cloud\Firestore\V1\CommitResponse())->setCommitTime(new \Google\Protobuf\Timestamp())
                    ->setWriteResults([new \Google\Cloud\Firestore\V1\WriteResult()]);
        });
        $db = $this->client();
        $db->runTransaction(static fn(Transaction $t) => $t->set($db->document('cities/kyoto'), ['n' => 3]));

        $run = $this->span('Transaction.Run');
        self::assertCount(2, array_filter($this->names(), static fn($n) => $n === 'Transaction.Commit'));
        self::assertSame(StatusCode::STATUS_UNSET, $run->getStatus()->getCode());
    }

    public function test_snapshot_records_collection_path_and_document_reference_doc_count(): void
    {
        $this->instrument(new FirestoreConfiguration(recordDocumentPaths: true));
        $db = $this->client();

        $db->runTransaction(static function (Transaction $t) use ($db): void {
            $doc = $db->document('cities/tokyo');
            $t->snapshot($doc);
            $doc->snapshot(['transaction' => 'tx-1']);
        });

        $spans = array_values(array_filter($this->spans(), static fn($s) => $s->getName() === 'Transaction.Get.Document'));
        self::assertCount(2, $spans);
        self::assertSame('cities', $spans[0]->getAttributes()->get('db.collection.name'));
        self::assertSame('cities/tokyo', $spans[0]->getAttributes()->get('gcp.firestore.document_path'));
        self::assertSame(1, $spans[0]->getAttributes()->get('gcp.firestore.doc_count'));
        self::assertSame(1, $spans[1]->getAttributes()->get('gcp.firestore.doc_count'));
    }

    public function test_leaked_child_scope_in_transaction_callback_does_not_leak_transaction_span(): void
    {
        $db = $this->client();
        $tracer = $this->tracerProvider->getTracer('test');
        $leakedScope = null;
        $userSpan = $tracer->spanBuilder('user.leaked')->startSpan();

        // DebugScope emits an E_USER_NOTICE when a parent scope detaches ahead of a leaked child scope.
        set_error_handler(static fn(int $errno): bool => $errno === E_USER_NOTICE);

        try {
            $db->runTransaction(static function (Transaction $t) use ($db, $userSpan, &$leakedScope): void {
                $leakedScope = $userSpan->activate();
                $t->set($db->document('cities/kyoto'), ['n' => 3]);
            });
            $runSpanId = $this->span('Transaction.Run')->getSpanId();
            self::assertNotSame($runSpanId, Span::getCurrent()->getContext()->getSpanId());
        } finally {
            restore_error_handler();
            $leakedScope?->detach();
            $userSpan->end();
        }
    }

    public function test_exception_in_nested_pre_hook_does_not_corrupt_enclosing_transaction_frame(): void
    {
        $db = $this->client();
        $brokenDoc = (new \ReflectionClass(\Google\Cloud\Firestore\DocumentReference::class))->newInstanceWithoutConstructor();

        $db->runTransaction(static function (Transaction $t) use ($db, $brokenDoc): void {
            try {
                // DocumentReference::parent() fails in the pre-hook because $brokenDoc is uninitialized.
                $t->snapshot($brokenDoc);
            } catch (\Throwable) {
                // Swallow the error and continue inside the still-active Transaction.Run span.
            }
            $t->set($db->document('cities/kyoto'), ['n' => 3]);
        });

        self::assertSame(<<<TREE
            Transaction.Run
              BeginTransaction
              Transaction.Commit
                Commit
            TREE, $this->tree());
    }
}
