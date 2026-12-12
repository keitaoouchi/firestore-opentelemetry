<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\Cloud\Firestore\AggregateQuery;
use Google\Cloud\Firestore\CollectionReference;
use Google\Cloud\Firestore\DocumentReference;
use Google\Cloud\Firestore\DocumentSnapshot;
use Google\Cloud\Firestore\Query;
use Google\Cloud\Firestore\QuerySnapshot;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\API\Trace\TracerInterface;
use OpenTelemetry\Context\ContextInterface;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreAttributes;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\RpcSpans;
use OpenTelemetry\SemConv\Attributes\DbAttributes;
use OpenTelemetry\SemConv\Attributes\ErrorAttributes;
use Throwable;

/**
 * Starts spans and builds their attributes, for operation and RPC spans.
 *
 * @internal
 */
final class Recorder
{
    /**
     * The database semantic conventions do not list Firestore yet. This
     * follows the values they do list for cloud databases: gcp.spanner,
     * aws.dynamodb, azure.cosmosdb.
     */
    public const DB_SYSTEM_NAME = 'gcp.firestore';

    public function __construct(
        public readonly TracerInterface $tracer,
        public readonly FirestoreConfiguration $config,
    ) {
    }

    public function rpcsAsEvents(): bool
    {
        return $this->config->rpcSpans === RpcSpans::Event;
    }

    /**
     * Common attributes, then $extra, then the user's, which win.
     *
     * @param array<string, mixed> $extra
     * @return array<string, mixed>
     */
    public function attributes(string $name, Target $target, array $extra = []): array
    {
        $attributes = [
            DbAttributes::DB_SYSTEM_NAME => self::DB_SYSTEM_NAME,
            DbAttributes::DB_OPERATION_NAME => $name,
        ];
        if ($target->project !== null && $target->database !== null) {
            $attributes['gcp.resource.name'] = sprintf(
                '//firestore.googleapis.com/projects/%s/databases/%s',
                $target->project,
                $target->database,
            );
            $attributes['gcp.firestore.settings.project_id'] = $target->project;
            $attributes['gcp.firestore.settings.database_id'] = $target->database;
        }
        if ($target->host !== null) {
            $attributes['gcp.firestore.settings.host'] = $target->host;
        }
        if ($this->config->peerService !== null) {
            $attributes['peer.service'] = $this->config->peerService;
        }

        return FirestoreAttributes::getCurrent()->getAttributes() + $extra + $attributes;
    }

    /**
     * Attributes that depend on what the operation acts on.
     *
     * @return array<string, mixed>
     */
    public function subjectAttributes(object $subject): array
    {
        $extra = [];
        $collection = self::collectionName($subject);
        if ($collection !== null) {
            $extra[DbAttributes::DB_COLLECTION_NAME] = $collection;
        }
        if ($this->config->recordDocumentPaths && $subject instanceof DocumentReference) {
            $extra['gcp.firestore.document_path'] = $subject->path();
        }

        return $extra;
    }

    /**
     * Starts a span without making it current.
     *
     * @param SpanKind::KIND_* $kind
     * @param array<string, mixed> $attributes
     */
    public function startSpan(string $name, int $kind, array $attributes, ?ContextInterface $parent = null): SpanInterface
    {
        $builder = $this->tracer->spanBuilder($name)
            ->setSpanKind($kind)
            ->setAttributes($attributes);
        if ($parent !== null) {
            $builder->setParent($parent);
        }

        return $builder->startSpan();
    }

    /**
     * @param array<string, mixed> $attributes
     */
    public function startOperation(string $name, array $attributes): SpanInterface
    {
        return $this->startSpan($name, SpanKind::KIND_INTERNAL, $attributes);
    }

    public static function recordError(SpanInterface $span, Throwable $exception): void
    {
        $span->recordException($exception);
        $span->setStatus(StatusCode::STATUS_ERROR, $exception->getMessage());
        $span->setAttribute(ErrorAttributes::ERROR_TYPE, $exception::class);
    }

    /** Documents returned by a read, or null when the result is not a read. */
    public static function documentCount(mixed $result): ?int
    {
        return match (true) {
            $result instanceof QuerySnapshot => $result->size(),
            $result instanceof DocumentSnapshot => 1,
            is_countable($result) => count($result),
            default => null,
        };
    }

    /**
     * The collection ID, not its path. Paths contain document IDs, which are
     * high-cardinality and may be personal data.
     */
    private static function collectionName(object $subject): ?string
    {
        if ($subject instanceof DocumentReference) {
            return $subject->parent()->id();
        }
        if ($subject instanceof CollectionReference) {
            return $subject->id();
        }
        if ($subject instanceof Query || $subject instanceof AggregateQuery) {
            // An AggregateQuery holds its Query's structured query under 'query'.
            $query = Peek::property($subject, 'query');
            if ($subject instanceof AggregateQuery && is_array($query)) {
                $query = $query['query'] ?? null;
            }
            $from = is_array($query) ? ($query['from'][0]['collectionId'] ?? null) : null;

            return is_string($from) ? $from : null;
        }

        return null;
    }
}
