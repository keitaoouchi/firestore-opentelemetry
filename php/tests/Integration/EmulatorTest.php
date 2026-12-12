<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Integration;

use Google\ApiCore\Call;
use Google\ApiCore\Middleware\MiddlewareInterface;
use Google\Cloud\Firestore\CollectionReference;
use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\Transaction;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Peek;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

/**
 * Runs against the Firestore emulator over gRPC:
 *
 *     FIRESTORE_EMULATOR_HOST=127.0.0.1:8086 vendor/bin/phpunit --testsuite integration
 */
final class EmulatorTest extends TestCase
{
    private FirestoreClient $db;
    private CollectionReference $cities;

    protected function setUp(): void
    {
        $host = getenv('FIRESTORE_EMULATOR_HOST');
        if (!$host) {
            self::markTestSkipped('FIRESTORE_EMULATOR_HOST is not set');
        }
        if (!extension_loaded('grpc')) {
            self::markTestSkipped('the grpc extension is not loaded');
        }
        parent::setUp();
        $this->db = new FirestoreClient(['projectId' => 'demo-otel']);
        $this->cities = $this->db->collection('cities-' . bin2hex(random_bytes(4)));
    }

    public function test_write_and_read(): void
    {
        $doc = $this->cities->document('tokyo');
        $doc->set(['population' => 14]);
        $snapshot = $doc->snapshot();

        self::assertSame(14, $snapshot['population']);
        self::assertSame(<<<TREE
            DocumentReference.Set
              Batch.Commit
                Commit
            DocumentReference.Get
              BatchGetDocuments
            TREE, $this->tree());
        self::assertSame(getenv('FIRESTORE_EMULATOR_HOST'), $this->span('Commit')->getAttributes()->get('gcp.firestore.settings.host'));
        self::assertSame('demo-otel', $this->span('DocumentReference.Get')->getAttributes()->get('gcp.firestore.settings.project_id'));
    }

    public function test_queries_and_listing(): void
    {
        $this->cities->document('tokyo')->set(['population' => 14]);
        $this->cities->document('osaka')->set(['population' => 3]);
        $this->spans->exchangeArray([]);

        self::assertSame(1, $this->cities->where('population', '>', 10)->documents()->size());
        self::assertSame(2, $this->cities->count());
        self::assertCount(2, iterator_to_array($this->cities->listDocuments()));

        self::assertSame(<<<TREE
            Query.Get
              RunQuery
            AggregationQuery.Get
              RunAggregationQuery
            CollectionReference.ListDocuments
              ListDocuments
            TREE, $this->tree());
        self::assertSame(1, $this->span('Query.Get')->getAttributes()->get('gcp.firestore.doc_count'));
    }

    public function test_transaction(): void
    {
        $tokyo = $this->cities->document('tokyo');
        $tokyo->set(['population' => 14]);
        $this->spans->exchangeArray([]);

        $this->db->runTransaction(function (Transaction $t) use ($tokyo): void {
            $population = $t->snapshot($tokyo)['population'];
            $t->runQuery($this->cities->limit(1));
            $t->update($tokyo, [['path' => 'population', 'value' => $population + 1]]);
        });

        self::assertSame(15, $tokyo->snapshot()['population']);
        self::assertStringStartsWith(<<<TREE
            Transaction.Run
              BeginTransaction
              Transaction.Get.Document
                BatchGetDocuments
              Transaction.Get.Query
                RunQuery
              Transaction.Commit
                Commit
            TREE, $this->tree());
    }

    public function test_bulk_writer(): void
    {
        $this->allowBatchWrites();
        $writer = $this->db->bulkWriter(['maxBatchSize' => 2]);
        foreach (['a', 'b', 'c'] as $id) {
            $writer->set($this->cities->document($id), ['n' => 1]);
        }
        $writer->close();

        self::assertSame(<<<TREE
            BulkWriter.Commit
              BatchWrite
            BulkWriter.Commit
              BatchWrite
            TREE, $this->tree());
    }

    /** The emulator accepts BatchWrite only from an administrator. */
    private function allowBatchWrites(): void
    {
        $gapic = Peek::property($this->db, 'gapicClient');
        $gapic->addMiddleware(static fn(callable $next) => new class ($next) implements MiddlewareInterface {
            /** @var callable */
            private $next;

            public function __construct(callable $next)
            {
                $this->next = $next;
            }

            /** @param array<string, mixed> $options */
            public function __invoke(Call $call, array $options)
            {
                $options['headers']['authorization'] = ['Bearer owner'];

                return ($this->next)($call, $options);
            }
        });
    }
}
