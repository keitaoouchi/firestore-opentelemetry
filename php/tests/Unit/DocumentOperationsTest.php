<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\ApiCore\Call;
use Google\Cloud\Core\Exception\NotFoundException;
use Google\Cloud\Firestore\V1\CommitRequest;
use Google\Cloud\Firestore\V1\CommitResponse;
use Google\Rpc\Code;
use GuzzleHttp\Promise\Create;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\RpcMiddleware;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\FakeTransport;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class DocumentOperationsTest extends TestCase
{
    public function test_set_traces_the_operation_its_batch_and_the_rpc(): void
    {
        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame(<<<TREE
            DocumentReference.Set
              Batch.Commit
                Commit
            TREE, $this->tree());
        self::assertSame(SpanKind::KIND_INTERNAL, $this->span('DocumentReference.Set')->getKind());
        self::assertSame(SpanKind::KIND_CLIENT, $this->span('Commit')->getKind());
    }

    public function test_operation_spans_carry_the_database_and_collection(): void
    {
        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame([
            'db.system.name' => 'gcp.firestore',
            'db.operation.name' => 'DocumentReference.Set',
            'gcp.resource.name' => '//firestore.googleapis.com/projects/test-project/databases/(default)',
            'gcp.firestore.settings.project_id' => 'test-project',
            'gcp.firestore.settings.database_id' => '(default)',
            'gcp.firestore.settings.host' => 'firestore.googleapis.com:443',
            'db.collection.name' => 'cities',
        ], $this->sorted($this->span('DocumentReference.Set')->getAttributes()->toArray()));
    }

    public function test_rpc_spans_take_the_database_from_the_request(): void
    {
        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        $attributes = $this->span('Commit')->getAttributes()->toArray();
        self::assertSame('Commit', $attributes['db.operation.name']);
        self::assertSame('test-project', $attributes['gcp.firestore.settings.project_id']);
        self::assertSame('(default)', $attributes['gcp.firestore.settings.database_id']);
        self::assertArrayNotHasKey('db.collection.name', $attributes);
    }

    public function test_create_update_and_delete(): void
    {
        $doc = $this->client()->document('cities/tokyo');
        $doc->create(['n' => 1]);
        $doc->update([['path' => 'n', 'value' => 2]]);
        $doc->delete();

        self::assertSame(
            ['Commit', 'Batch.Commit', 'DocumentReference.Create', 'Commit', 'Batch.Commit', 'DocumentReference.Update', 'Commit', 'Batch.Commit', 'DocumentReference.Delete'],
            $this->names(),
        );
    }

    public function test_get_reads_one_response_of_the_stream(): void
    {
        $snapshot = $this->client()->document('cities/tokyo')->snapshot();

        self::assertTrue($snapshot->exists());
        self::assertSame(<<<TREE
            DocumentReference.Get
              BatchGetDocuments
            TREE, $this->tree());
        self::assertSame(1, $this->span('BatchGetDocuments')->getAttributes()->get('gcp.firestore.response_count'));
    }

    public function test_add_creates_a_document(): void
    {
        $this->client()->collection('cities')->add(['n' => 1]);

        self::assertSame(<<<TREE
            CollectionReference.Add
              DocumentReference.Create
                Batch.Commit
                  Commit
            TREE, $this->tree());
        self::assertSame('cities', $this->span('CollectionReference.Add')->getAttributes()->get('db.collection.name'));
    }

    public function test_a_failed_rpc_marks_every_span_on_its_way_up(): void
    {
        $this->transport->on('Commit', static fn() => FakeTransport::error(Code::NOT_FOUND, 'no such document'));

        try {
            $this->client()->document('cities/tokyo')->update([['path' => 'n', 'value' => 2]]);
            self::fail('expected NotFoundException');
        } catch (NotFoundException) {
        }

        foreach (['DocumentReference.Update', 'Batch.Commit', 'Commit'] as $name) {
            $span = $this->span($name);
            self::assertSame(StatusCode::STATUS_ERROR, $span->getStatus()->getCode(), $name);
            self::assertNotEmpty($span->getEvents(), "$name records the exception");
        }
        self::assertSame(NotFoundException::class, $this->span('DocumentReference.Update')->getAttributes()->get('error.type'));
        self::assertSame(\Google\ApiCore\ApiException::class, $this->span('Commit')->getAttributes()->get('error.type'));
    }

    public function test_spans_after_an_operation_are_not_its_children(): void
    {
        $tracer = $this->tracerProvider->getTracer('test');
        $this->client()->document('cities/tokyo')->set(['n' => 1]);
        $tracer->spanBuilder('after')->startSpan()->end();

        self::assertFalse($this->span('after')->getParentContext()->isValid());
    }

    public function test_rpc_middleware_handles_slashless_method_and_string_rejection(): void
    {
        $middleware = new RpcMiddleware(
            static fn(): mixed => Create::rejectionFor('transport closed'),
            'firestore.googleapis.com:443',
        );
        $request = (new CommitRequest())->setDatabase('projects/test-project/databases/(default)');
        $call = new Call('Commit', CommitResponse::class, $request);

        try {
            $middleware($call, [])->wait();
            self::fail('expected rejection exception');
        } catch (\Throwable) {
        }

        $span = $this->span('Commit');
        self::assertSame(StatusCode::STATUS_ERROR, $span->getStatus()->getCode());
        self::assertNotEmpty($span->getEvents());
    }

    /**
     * @param array<string, mixed> $attributes
     * @return array<string, mixed>
     */
    private function sorted(array $attributes): array
    {
        $order = ['db.system.name', 'db.operation.name', 'gcp.resource.name', 'gcp.firestore.settings.project_id', 'gcp.firestore.settings.database_id', 'gcp.firestore.settings.host', 'db.collection.name'];
        $sorted = [];
        foreach ($order as $key) {
            if (array_key_exists($key, $attributes)) {
                $sorted[$key] = $attributes[$key];
                unset($attributes[$key]);
            }
        }

        return $sorted + $attributes;
    }
}
