<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\ApiCore\InsecureCredentialsWrapper;
use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\V1\Client\FirestoreClient as GapicClient;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Target;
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
            array_map(static fn(EventInterface $e) => $e->getName(), $events),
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
            array_map(static fn(EventInterface $e) => $e->getName(), $this->span('Batch.Commit')->getEvents()),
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

    public function test_custom_api_endpoint_normalizes_port_and_ipv6(): void
    {
        self::assertSame('firestore.googleapis.com:443', Target::normalizeHost('firestore.googleapis.com'));
        self::assertSame('firestore.googleapis.com:443', Target::normalizeHost('https://firestore.googleapis.com/'));
        self::assertSame('localhost:8080', Target::normalizeHost('http://localhost:8080/'));
        self::assertSame('[::1]:443', Target::normalizeHost('[::1]'));
        self::assertSame('[::1]:443', Target::normalizeHost('::1'));
        self::assertSame('[::1]:8080', Target::normalizeHost('[::1]:8080'));
        self::assertNull(Target::normalizeHost(''));
        self::assertNull(Target::normalizeHost('https://'));

        $db = new FirestoreClient([
            'projectId' => 'test-project',
            'apiEndpoint' => 'https://firestore.googleapis.com/',
            'transport' => $this->transport,
            'credentials' => new InsecureCredentialsWrapper(),
        ]);
        $db->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame('firestore.googleapis.com:443', $this->span('DocumentReference.Set')->getAttributes()->get('gcp.firestore.settings.host'));
        self::assertSame('firestore.googleapis.com:443', $this->span('Commit')->getAttributes()->get('gcp.firestore.settings.host'));
    }

    public function test_client_created_after_noop_manager_and_before_register_is_traced(): void
    {
        $script = <<<'PHP'
            require 'vendor/autoload.php';
            use Google\ApiCore\InsecureCredentialsWrapper;
            use Google\Cloud\Firestore\FirestoreClient;
            use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ConfigurationRegistry;
            use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Context as InstrumentationContext;
            use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ExtensionHookManager;
            use OpenTelemetry\API\Instrumentation\AutoInstrumentation\NoopHookManager;
            use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
            use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;
            use OpenTelemetry\SDK\Trace\SpanExporter\InMemoryExporter;
            use OpenTelemetry\SDK\Trace\SpanProcessor\SimpleSpanProcessor;
            use OpenTelemetry\SDK\Trace\TracerProvider;
            use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\FakeTransport;

            $spans = new \ArrayObject();
            $tp = new TracerProvider(new SimpleSpanProcessor(new InMemoryExporter($spans)));
            $reg = new ConfigurationRegistry();
            $reg->add(new FirestoreConfiguration());
            $inst = new FirestoreInstrumentation();
            $ctx = new InstrumentationContext(tracerProvider: $tp);

            // An initial NoopHookManager registration must not permanently disable hook installation.
            $inst->register(new NoopHookManager(), $reg, $ctx);

            // Construct client before the real ExtensionHookManager is registered.
            $db = new FirestoreClient([
                'projectId' => 'test-project',
                'transport' => new FakeTransport(),
                'credentials' => new InsecureCredentialsWrapper(),
            ]);

            $inst->register(new ExtensionHookManager(), $reg, $ctx);
            $db->document('cities/tokyo')->set(['n' => 1]);
            echo json_encode(array_map(static fn($s) => $s->getName(), $spans->getArrayCopy()), JSON_THROW_ON_ERROR);
            PHP;

        $descriptors = [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']];
        $process = proc_open([PHP_BINARY, '-r', $script], $descriptors, $pipes, dirname(__DIR__, 2));
        self::assertIsResource($process);
        fclose($pipes[0]);
        $stdout = stream_get_contents($pipes[1]);
        $stderr = stream_get_contents($pipes[2]);
        fclose($pipes[1]);
        fclose($pipes[2]);
        $exit = proc_close($process);

        self::assertSame(0, $exit, (string) $stderr);
        self::assertSame(
            ['Commit', 'Batch.Commit', 'DocumentReference.Set'],
            json_decode((string) $stdout, true, flags: JSON_THROW_ON_ERROR),
        );
    }

    public function test_unseen_gapic_client_resolves_hostname_from_transport(): void
    {
        $gapic = (new \ReflectionClass(GapicClient::class))->newInstanceWithoutConstructor();
        (new \ReflectionProperty($gapic, 'transport'))->setValue($gapic, new FakeTransportWithHostname('::1'));

        self::assertSame('[::1]:443', Target::hostOf($gapic));
    }
}

final class FakeTransportWithHostname extends \Google\ApiCore\Transport\GrpcTransport
{
    public function __construct(string $hostname)
    {
        $reflection = new \ReflectionProperty(\Grpc\BaseStub::class, 'hostname');
        $reflection->setValue($this, $hostname);
    }
}
