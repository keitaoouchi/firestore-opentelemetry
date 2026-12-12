<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\RpcSpans;
use OpenTelemetry\SDK\Trace\EventInterface;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class OptionsTest extends TestCase
{
    public function test_rpc_spans_event_records_rpcs_on_the_operation_span(): void
    {
        $this->instrument(new FirestoreConfiguration(rpcSpans: RpcSpans::Event));

        $this->client()->collection('cities')->documents();

        self::assertSame(['Query.Get'], $this->names());
        $events = $this->span('Query.Get')->getEvents();
        self::assertSame(
            ['Firestore.RunQuery: Start', 'Firestore.RunQuery: First response received', 'Firestore.RunQuery: Completed'],
            array_map(static fn (EventInterface $e) => $e->getName(), $events),
        );
        self::assertSame(2, $events[2]->getAttributes()->get('gcp.firestore.response_count'));
    }

    public function test_rpc_spans_event_for_a_unary_rpc(): void
    {
        $this->instrument(new FirestoreConfiguration(rpcSpans: RpcSpans::Event));

        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame(['Batch.Commit', 'DocumentReference.Set'], $this->names());
        self::assertSame(
            ['Firestore.Commit: Start', 'Firestore.Commit: Completed'],
            array_map(static fn (EventInterface $e) => $e->getName(), $this->span('Batch.Commit')->getEvents()),
        );
    }

    public function test_document_paths_are_recorded_only_when_asked(): void
    {
        $this->client()->document('users/alice')->snapshot();
        self::assertNull($this->span('DocumentReference.Get')->getAttributes()->get('gcp.firestore.document_path'));

        $this->instrument(new FirestoreConfiguration(recordDocumentPaths: true));
        $this->client()->document('users/alice')->snapshot();
        self::assertSame('users/alice', $this->span('DocumentReference.Get')->getAttributes()->get('gcp.firestore.document_path'));
    }

    public function test_peer_service(): void
    {
        $this->instrument(new FirestoreConfiguration(peerService: 'firestore-main'));

        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        foreach ($this->spans() as $span) {
            self::assertSame('firestore-main', $span->getAttributes()->get('peer.service'), $span->getName());
        }
    }

    public function test_disabled_records_nothing(): void
    {
        $this->instrument(new FirestoreConfiguration(enabled: false));

        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame([], $this->names());
    }

    public function test_registering_again_replaces_rather_than_doubles(): void
    {
        $this->instrument(new FirestoreConfiguration());
        $this->instrument(new FirestoreConfiguration());

        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame(['Commit', 'Batch.Commit', 'DocumentReference.Set'], $this->names());
        self::assertSame(SpanKind::KIND_CLIENT, $this->span('Commit')->getKind());
    }
}
