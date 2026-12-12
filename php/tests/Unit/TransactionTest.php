<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\Cloud\Firestore\Aggregate;
use Google\Cloud\Firestore\Transaction;
use Google\Rpc\Code;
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
        $run = $this->span('Transaction.Run')->getAttributes();
        self::assertSame('READ_WRITE', $run->get('gcp.firestore.transaction_type'));
        self::assertSame(6, $run->get('gcp.firestore.attempts_allowed'));
    }

    public function test_a_transaction_without_writes_rolls_back(): void
    {
        $db = $this->client();
        $db->runTransaction(static fn (Transaction $t) => $t->snapshot($db->document('cities/tokyo')), ['maxRetries' => 2]);

        self::assertSame(<<<TREE
            Transaction.Run
              BeginTransaction
              Transaction.Get.Document
                BatchGetDocuments
              Transaction.Rollback
                Rollback
            TREE, $this->tree());
        self::assertSame(3, $this->span('Transaction.Run')->getAttributes()->get('gcp.firestore.attempts_allowed'));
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
        $db->runTransaction(static fn (Transaction $t) => $t->set($db->document('cities/kyoto'), ['n' => 3]));

        $run = $this->span('Transaction.Run');
        self::assertSame(['Initiate transaction retry'], array_map(static fn ($e) => $e->getName(), $run->getEvents()));
        self::assertCount(2, array_filter($this->names(), static fn ($n) => $n === 'Transaction.Commit'));
        self::assertSame(\OpenTelemetry\API\Trace\StatusCode::STATUS_UNSET, $run->getStatus()->getCode());
    }
}
