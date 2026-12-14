<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\ApiCore\InsecureCredentialsWrapper;
use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\V1\Client\FirestoreClient as GapicClient;
use InvalidArgumentException;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Context\Context;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreAttributes;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Target;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\FakeTransport;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class OptionsTest extends TestCase
{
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

    public function test_disabled_records_nothing_and_leaves_context_untouched(): void
    {
        $this->instrument(new FirestoreConfiguration(enabled: false));
        $before = Context::storage()->scope();

        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame([], $this->names());
        self::assertSame($before, Context::storage()->scope());
    }

    public function test_empty_attribute_name_is_rejected(): void
    {
        $this->expectException(InvalidArgumentException::class);
        /** @phpstan-ignore argument.type */
        FirestoreAttributes::getEmpty()->withAttribute('', 'value');
    }

    public function test_registering_again_replaces_rather_than_doubles(): void
    {
        $this->instrument(new FirestoreConfiguration());
        $this->instrument(new FirestoreConfiguration());

        $this->client()->document('cities/tokyo')->set(['n' => 1]);

        self::assertSame(['Commit', 'Batch.Commit', 'DocumentReference.Set'], $this->names());
        self::assertSame(SpanKind::KIND_CLIENT, $this->span('Commit')->getKind());
    }

    public function test_lazy_listing_methods_emit_rpc_spans_only(): void
    {
        $db = $this->client();
        iterator_to_array($db->collection('cities')->listDocuments());
        iterator_to_array($db->document('cities/tokyo')->collections());

        self::assertSame(['ListDocuments', 'ListCollectionIds'], $this->names());
        foreach ($this->spans() as $span) {
            self::assertSame(SpanKind::KIND_CLIENT, $span->getKind());
        }
    }

    public function test_custom_api_endpoint_normalizes_port_ipv6_schemes_and_userinfo(): void
    {
        self::assertSame('firestore.googleapis.com:443', Target::normalizeHost('firestore.googleapis.com'));
        self::assertSame('firestore.googleapis.com:443', Target::normalizeHost('https://firestore.googleapis.com/'));
        self::assertSame('localhost:8080', Target::normalizeHost('http://localhost:8080/'));
        self::assertSame('firestore.googleapis.com:443', Target::normalizeHost('dns:///firestore.googleapis.com:443'));
        self::assertSame('firestore.example.com:443', Target::normalizeHost('https://user:secret@firestore.example.com/v1?x=1'));
        self::assertSame('unix:///tmp/firestore.sock', Target::normalizeHost('unix:///tmp/firestore.sock'));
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
        $transport = new FakeTransport();
        $transport->hostname = '::1';
        (new \ReflectionProperty($gapic, 'transport'))->setValue($gapic, $transport);

        self::assertSame('[::1]:443', Target::hostOf($gapic));
    }
}
