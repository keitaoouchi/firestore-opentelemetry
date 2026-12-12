<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore;

use ArrayObject;
use Google\ApiCore\InsecureCredentialsWrapper;
use Google\Cloud\Firestore\FirestoreClient;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ConfigurationRegistry;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Context as InstrumentationContext;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ExtensionHookManager;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Hooks;
use OpenTelemetry\SDK\Trace\ImmutableSpan;
use OpenTelemetry\SDK\Trace\SpanExporter\InMemoryExporter;
use OpenTelemetry\SDK\Trace\SpanProcessor\SimpleSpanProcessor;
use OpenTelemetry\SDK\Trace\TracerProvider;
use PHPUnit\Framework\TestCase as PHPUnitTestCase;

/**
 * Registers the instrumentation with an in-memory exporter, and builds a
 * real FirestoreClient on a fake transport.
 */
abstract class TestCase extends PHPUnitTestCase
{
    /** @var ArrayObject<int, ImmutableSpan> */
    protected ArrayObject $spans;
    protected TracerProvider $tracerProvider;
    protected FakeTransport $transport;

    protected function setUp(): void
    {
        $this->instrument(new FirestoreConfiguration());
        $this->transport = new FakeTransport();
    }

    protected function tearDown(): void
    {
        Hooks::uninstall();
    }

    protected function instrument(FirestoreConfiguration $config): void
    {
        $this->spans = new ArrayObject();
        $this->tracerProvider = new TracerProvider(new SimpleSpanProcessor(new InMemoryExporter($this->spans)));
        $registry = new ConfigurationRegistry();
        $registry->add($config);
        (new FirestoreInstrumentation())->register(
            new ExtensionHookManager(),
            $registry,
            new InstrumentationContext(tracerProvider: $this->tracerProvider),
        );
    }

    protected function client(): FirestoreClient
    {
        return new FirestoreClient([
            'projectId' => 'test-project',
            'transport' => $this->transport,
            'credentials' => new InsecureCredentialsWrapper(),
        ]);
    }

    /** @return list<ImmutableSpan> */
    protected function spans(): array
    {
        return array_values($this->spans->getArrayCopy());
    }

    protected function span(string $name): ImmutableSpan
    {
        $found = array_values(array_filter($this->spans(), static fn(ImmutableSpan $s) => $s->getName() === $name));
        self::assertCount(1, $found, "expected exactly one $name span; got: " . implode(', ', $this->names()));

        return $found[0];
    }

    /** @return list<string> */
    protected function names(): array
    {
        return array_map(static fn(ImmutableSpan $s) => $s->getName(), $this->spans());
    }

    /**
     * The spans as an indented tree, one per line, children in start order:
     *
     *     DocumentReference.Set
     *       Batch.Commit
     *         Commit
     */
    protected function tree(): string
    {
        $spans = $this->spans();
        usort($spans, static fn(ImmutableSpan $a, ImmutableSpan $b) => $a->getStartEpochNanos() <=> $b->getStartEpochNanos());
        $ids = array_map(static fn(ImmutableSpan $s) => $s->getSpanId(), $spans);
        $children = [];
        foreach ($spans as $span) {
            $parent = in_array($span->getParentSpanId(), $ids, true) ? $span->getParentSpanId() : '';
            $children[$parent][] = $span;
        }
        $lines = [];
        $walk = static function (string $id, int $depth) use (&$walk, &$lines, $children): void {
            foreach ($children[$id] ?? [] as $span) {
                $lines[] = str_repeat('  ', $depth) . $span->getName();
                $walk($span->getSpanId(), $depth + 1);
            }
        };
        $walk('', 0);

        return implode("\n", $lines);
    }
}
