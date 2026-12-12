<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\Rpc\Code;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\FakeTransport;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class QueryOperationsTest extends TestCase
{
    public function test_query_get_counts_documents_and_responses(): void
    {
        $snapshot = $this->client()->collection('cities')->where('n', '>', 0)->documents();

        self::assertSame(2, $snapshot->size());
        self::assertSame(<<<TREE
            Query.Get
              RunQuery
            TREE, $this->tree());
        $query = $this->span('Query.Get')->getAttributes();
        self::assertSame(2, $query->get('gcp.firestore.doc_count'));
        self::assertSame('cities', $query->get('db.collection.name'));
        self::assertSame(2, $this->span('RunQuery')->getAttributes()->get('gcp.firestore.response_count'));
    }

    public function test_a_collection_is_a_query(): void
    {
        $this->client()->collection('cities')->documents();

        self::assertSame(['RunQuery', 'Query.Get'], $this->names());
    }

    public function test_count_is_an_aggregation_query(): void
    {
        self::assertSame(2, $this->client()->collection('cities')->count());

        self::assertSame(<<<TREE
            AggregationQuery.Get
              RunAggregationQuery
            TREE, $this->tree());
        self::assertSame('cities', $this->span('AggregationQuery.Get')->getAttributes()->get('db.collection.name'));
    }

    public function test_a_failed_stream_marks_the_rpc_and_the_query(): void
    {
        $this->transport->on('RunQuery', static fn () => FakeTransport::error(Code::PERMISSION_DENIED, 'denied'));

        try {
            $this->client()->collection('cities')->documents(['maxRetries' => 0]);
            self::fail('expected an exception');
        } catch (\Exception) {
        }

        self::assertSame(StatusCode::STATUS_ERROR, $this->span('RunQuery')->getStatus()->getCode());
        self::assertSame(StatusCode::STATUS_ERROR, $this->span('Query.Get')->getStatus()->getCode());
    }
}
