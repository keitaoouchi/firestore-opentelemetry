<?php

/**
 * Runs a conformance scenario against the PHP package and prints what it observed.
 * Run from php/ so that Composer's autoloader finds the package and its test fakes:
 *
 *   php ../conformance/runners/php/runner.php normal < scenario.json
 *
 * The observation format is described in conformance/README.md.
 */

declare(strict_types=1);

use Google\ApiCore\InsecureCredentialsWrapper;
use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\Transaction;
use Google\Rpc\Code;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ConfigurationRegistry;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Context as InstrumentationContext;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ExtensionHookManager;
use OpenTelemetry\API\Trace\Span as ApiSpan;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\API\Trace\TracerInterface;
use OpenTelemetry\Context\ContextInterface;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;
use OpenTelemetry\SDK\Common\Future\CancellationInterface;
use OpenTelemetry\SDK\Trace\ReadableSpanInterface;
use OpenTelemetry\SDK\Trace\ReadWriteSpanInterface;
use OpenTelemetry\SDK\Trace\Span;
use OpenTelemetry\SDK\Trace\SpanProcessorInterface;
use OpenTelemetry\SDK\Trace\TracerProvider;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\FakeTransport;

require dirname(__DIR__, 3) . '/php/vendor/autoload.php';

const APP_SCOPE = 'conformance';

final class Unsupported extends RuntimeException {}

/** One counter orders span starts, span ends and step boundaries. */
final class Clock
{
    private int $now = 0;

    public function tick(): int
    {
        return ++$this->now;
    }
}

/** Records every span the SDK starts and ends, and every call of Span::end(). */
final class Recorder implements SpanProcessorInterface
{
    /** @var array<string, array{int, ReadableSpanInterface}> */
    private array $started = [];
    /** @var array<string, int> */
    private array $ended = [];
    /** @var array<string, int> */
    public array $endCalls = [];

    public function __construct(private readonly Clock $clock) {}

    public function onStart(ReadWriteSpanInterface $span, ContextInterface $parentContext): void
    {
        $this->started[$span->getContext()->getSpanId()] = [$this->clock->tick(), $span];
    }

    public function onEnd(ReadableSpanInterface $span): void
    {
        $this->ended[$span->getContext()->getSpanId()] = $this->clock->tick();
    }

    public function countEnd(string $spanId): void
    {
        $this->endCalls[$spanId] = ($this->endCalls[$spanId] ?? 0) + 1;
    }

    public function forceFlush(?CancellationInterface $cancellation = null): bool
    {
        return true;
    }

    public function shutdown(?CancellationInterface $cancellation = null): bool
    {
        return true;
    }

    /** @return list<array<string, mixed>> */
    public function spans(): array
    {
        $kinds = [SpanKind::KIND_INTERNAL => 'internal', SpanKind::KIND_CLIENT => 'client', SpanKind::KIND_SERVER => 'server',
            SpanKind::KIND_PRODUCER => 'producer', SpanKind::KIND_CONSUMER => 'consumer'];
        $out = [];
        foreach ($this->started as $id => [$start, $span]) {
            $data = $span->toSpanData();
            $out[] = [
                // PHP turns an array key of decimal digits into an integer; a span ID can be one.
                'id' => (string) $id,
                'name' => $data->getName(),
                'kind' => $kinds[$data->getKind()],
                'foreign' => $data->getInstrumentationScope()->getName() === APP_SCOPE,
                'parent' => $data->getParentContext()->isValid() ? $data->getParentSpanId() : null,
                'links' => array_map(static fn($l) => $l->getSpanContext()->getSpanId(), $data->getLinks()),
                'status' => match ($data->getStatus()->getCode()) {
                    StatusCode::STATUS_ERROR => 'error',
                    StatusCode::STATUS_OK => 'ok',
                    default => 'unset',
                },
                'events' => array_map(
                    static fn($e) => ['name' => $e->getName(), 'attributes' => (object) $e->getAttributes()->toArray()],
                    $data->getEvents(),
                ),
                'attributes' => (object) $data->getAttributes()->toArray(),
                'start' => $start,
                'end' => $this->ended[$id] ?? null,
                'end_calls' => $this->endCalls[$id] ?? 0,
            ];
        }

        return $out;
    }
}

final class Runner
{
    private Clock $clock;
    private Recorder $recorder;
    private TracerInterface $tracer;
    private FakeTransport $transport;
    private FirestoreClient $db;
    /** @var list<array<string, mixed>> */
    private array $steps = [];
    /** @var list<array{rpc: string, at: int, failed: bool}> */
    private array $rpcAttempts = [];

    /** @param array<string, mixed> $scenario */
    public function __construct(private readonly array $scenario, string $mode)
    {
        $this->clock = new Clock();
        $this->recorder = new Recorder($this->clock);
        $recorder = $this->recorder;
        \OpenTelemetry\Instrumentation\hook(Span::class, 'end', pre: static function (Span $span) use ($recorder): void {
            $recorder->countEnd($span->getContext()->getSpanId());
        });
        $provider = new TracerProvider($this->recorder);
        $this->tracer = $provider->getTracer(APP_SCOPE);
        $registry = new ConfigurationRegistry();
        $registry->add(new FirestoreConfiguration());
        $modes = ['normal' => 1, 'uninstrumented' => 0, 'double' => 2];
        if (!array_key_exists($mode, $modes)) {
            throw new InvalidArgumentException("Unknown mode: $mode");
        }
        $times = $modes[$mode];
        for ($i = 0; $i < $times; $i++) {
            (new FirestoreInstrumentation())->register(
                new ExtensionHookManager(),
                $registry,
                new InstrumentationContext(tracerProvider: $provider),
            );
        }
        $this->transport = new FakeTransport();
        $this->transport->onCall = function (string $rpc, bool $failed): void {
            $this->rpcAttempts[] = ['rpc' => $rpc, 'at' => $this->clock->tick(), 'failed' => $failed];
        };
        $this->db = new FirestoreClient([
            'projectId' => 'test-project',
            'transport' => $this->transport,
            'credentials' => new InsecureCredentialsWrapper(),
        ]);
    }

    /** @return array<string, mixed> */
    public function run(): array
    {
        try {
            $this->runSteps($this->scenario['steps'], '');
        } catch (Unsupported $e) {
            return ['unsupported' => true, 'reason' => $e->getMessage()];
        }
        gc_collect_cycles();

        return ['language' => 'php', 'spans' => $this->recorder->spans(), 'steps' => $this->steps, 'rpcs' => $this->transport->calls, 'rpc_attempts' => $this->rpcAttempts];
    }

    /** @param list<array<string, mixed>> $steps */
    private function runSteps(array $steps, string $prefix): void
    {
        foreach ($steps as $index => $step) {
            $this->runStep($step, $prefix . $index);
        }
    }

    /** @param array<string, mixed> $step */
    private function runStep(array $step, string $id): void
    {
        $index = count($this->steps);
        $this->steps[] = ['id' => $id, 'do' => $step['do'], 'error' => null, 'result' => null];
        $record = &$this->steps[$index];
        $record['start'] = $this->clock->tick();
        $record['before'] = self::current();
        try {
            $record['result'] = $this->perform($step, $id, $record);
        } catch (Unsupported $e) {
            throw $e;
        } catch (Throwable $e) {
            $record['error'] = ['type' => $e::class];
        }
        $record['after'] = self::current();
        $record['end'] = $this->clock->tick();
    }

    private static function current(): ?string
    {
        $context = ApiSpan::getCurrent()->getContext();

        return $context->isValid() ? $context->getSpanId() : null;
    }

    /**
     * @template T
     * @param Closure(): T $body
     * @return T
     */
    private function appSpan(?string $name, Closure $body): mixed
    {
        if ($name === null) {
            return $body();
        }
        $span = $this->tracer->spanBuilder($name)->startSpan();
        $scope = $span->activate();
        try {
            return $body();
        } finally {
            $scope->detach();
            $span->end();
        }
    }

    /**
     * @param array<string, mixed> $step
     * @param array<string, mixed> $record
     */
    private function perform(array $step, string $id, array &$record): mixed
    {
        $db = $this->db;
        $path = $step['path'] ?? '';
        $data = ['n' => 1];

        switch ($step['do']) {
            case 'app_span':
                $this->appSpan($step['name'], fn() => $this->runSteps($step['steps'], "$id."));

                return null;
            case 'fail_next':
                $this->transport->failNext(
                    $step['rpc'],
                    FakeTransport::error(Code::PERMISSION_DENIED, 'injected by the scenario'),
                );

                return null;
            case 'doc.get':
                return ['exists' => $db->document($path)->snapshot()->exists()];
            case 'doc.create':
                $db->document($path)->create($data);

                return null;
            case 'doc.set':
                $db->document($path)->set($data);

                return null;
            case 'doc.update':
                $db->document($path)->update([['path' => 'n', 'value' => 1]]);

                return null;
            case 'doc.delete':
                $db->document($path)->delete();

                return null;
            case 'col.add':
                $db->collection($path)->add($data);

                return null;
            case 'query.get':
                $ids = [];
                foreach ($db->collection($path)->documents() as $doc) {
                    $ids[] = $doc->id();
                }

                return $ids;
            case 'query.each':
                $ids = [];
                foreach ($db->collection($path)->documents() as $doc) {
                    $record['user_code'][] = ['form' => 'iteration', 'current' => self::current()];
                    $this->appSpan($step['user_span'] ?? null, function () use (&$ids, $doc): void {
                        $ids[] = $doc->id();
                    });
                }

                return $ids;
            case 'aggregate.get':
                return $db->collection($path)->count();
            case 'transaction':
                return $this->transaction($step['steps']);
            case 'bulk':
                $this->bulk($step['writes'], $record);

                return null;
            default:
                throw new Unsupported($step['do']);
        }
    }

    /** @param list<array<string, mixed>> $steps */
    private function transaction(array $steps): mixed
    {
        $db = $this->db;

        return $db->runTransaction(static function (Transaction $tx) use ($db, $steps): array {
            $results = [];
            foreach ($steps as $step) {
                switch ($step['do']) {
                    case 'tx.get':
                        $results[] = $tx->snapshot($db->document($step['path']))->exists();
                        break;
                    case 'tx.set':
                        $tx->set($db->document($step['path']), ['n' => 1]);
                        $results[] = null;
                        break;
                    case 'tx.fail':
                        throw new InvalidArgumentException('raised by the scenario');
                    default:
                        throw new Unsupported($step['do']);
                }
            }

            return $results;
        });
    }

    /**
     * @param list<array<string, mixed>> $writes
     * @param array<string, mixed> $record
     */
    private function bulk(array $writes, array &$record): void
    {
        $writer = $this->db->bulkWriter(['isThrottlingEnabled' => false]);
        $record['writes'] = [];
        // PHP has no background threads: batches are committed by the caller's flush() or close().
        $record['batch_thread'] = 'caller';
        foreach ($writes as $write) {
            $this->appSpan($write['app_span'] ?? null, function () use ($writer, $write, &$record): void {
                $before = self::current();
                $at = $this->clock->tick();
                $writer->set($this->db->document($write['path']), ['n' => 1]);
                $record['writes'][] = [
                    'current' => $before,
                    'path' => $write['path'],
                    'at' => $at,
                    'start' => $at,
                    'end' => $this->clock->tick(),
                ];
            });
        }
        $writer->close();
    }
}

$mode = $argv[1] ?? 'normal';
$scenario = json_decode((string) stream_get_contents(STDIN), true, flags: JSON_THROW_ON_ERROR);
echo json_encode((new Runner($scenario, $mode))->run(), JSON_THROW_ON_ERROR);
