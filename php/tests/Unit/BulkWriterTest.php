<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class BulkWriterTest extends TestCase
{
    public function test_each_batch_emits_a_batch_write_rpc_span_only(): void
    {
        $db = $this->client();
        $writer = $db->bulkWriter(['maxBatchSize' => 2, 'isThrottlingEnabled' => false]);
        foreach (['a', 'b', 'c'] as $id) {
            $writer->set($db->document("cities/$id"), ['n' => 1]);
        }
        $writer->close();

        self::assertSame(<<<TREE
            BatchWrite
            BatchWrite
            TREE, $this->tree());
        foreach ($this->spans() as $span) {
            self::assertSame(SpanKind::KIND_CLIENT, $span->getKind());
        }
    }

    public function test_batches_are_children_of_the_code_that_flushes(): void
    {
        $db = $this->client();
        $tracer = $this->tracerProvider->getTracer('test');
        $job = $tracer->spanBuilder('import')->startSpan();
        $scope = $job->activate();

        try {
            $writer = $db->bulkWriter();
            $writer->set($db->document('cities/a'), ['n' => 1]);
            $writer->flush();
        } finally {
            $scope->detach();
            $job->end();
        }

        self::assertSame(<<<TREE
            import
              BatchWrite
            TREE, $this->tree());
    }
}
