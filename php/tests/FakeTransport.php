<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore;

use Closure;
use Google\ApiCore\ApiException;
use Google\ApiCore\Call;
use Google\ApiCore\ServerStream;
use Google\ApiCore\Transport\TransportInterface;
use Google\Cloud\Firestore\V1\AggregationResult;
use Google\Cloud\Firestore\V1\BatchGetDocumentsRequest;
use Google\Cloud\Firestore\V1\BatchGetDocumentsResponse;
use Google\Cloud\Firestore\V1\BatchWriteRequest;
use Google\Cloud\Firestore\V1\BatchWriteResponse;
use Google\Cloud\Firestore\V1\BeginTransactionResponse;
use Google\Cloud\Firestore\V1\CommitRequest;
use Google\Cloud\Firestore\V1\CommitResponse;
use Google\Cloud\Firestore\V1\Document;
use Google\Cloud\Firestore\V1\ListCollectionIdsResponse;
use Google\Cloud\Firestore\V1\ListDocumentsResponse;
use Google\Cloud\Firestore\V1\RunAggregationQueryResponse;
use Google\Cloud\Firestore\V1\RunQueryResponse;
use Google\Cloud\Firestore\V1\Value;
use Google\Cloud\Firestore\V1\WriteResult;
use Google\Protobuf\GPBEmpty;
use Google\Protobuf\Internal\Message;
use Google\Protobuf\Timestamp;
use Google\Rpc\Code;
use Google\Rpc\Status;
use GuzzleHttp\Promise\Create;
use stdClass;
use Throwable;

/**
 * Stands in for gRPC under a real FirestoreClient.
 *
 * Every RPC answers with a plausible default; on() overrides one RPC.
 * A handler returns a message (a unary response), a list of messages
 * (a stream), or an ApiException.
 */
final class FakeTransport implements TransportInterface
{
    public const DATABASE = 'projects/test-project/databases/(default)';

    /** @var list<string> RPC names, in the order they were called */
    public array $calls = [];

    /** @var ?Closure(string, bool): void */
    public ?Closure $onCall = null;

    public ?string $hostname = null;

    /** @var array<string, Closure(Message): (Message|list<Message>|ApiException)> */
    private array $handlers = [];

    /**
     * @param Closure(Message): (Message|list<Message>|ApiException) $handler
     */
    public function on(string $rpc, Closure $handler): self
    {
        $this->handlers[$rpc] = $handler;

        return $this;
    }

    public function failNext(string $rpc, ApiException $error): self
    {
        $this->handlers[$rpc] = function () use ($rpc, $error): ApiException {
            unset($this->handlers[$rpc]);

            return $error;
        };

        return $this;
    }

    public static function error(int $code, string $message = 'error'): ApiException
    {
        $status = new stdClass();
        $status->code = $code;
        $status->details = $message;
        $status->metadata = [];

        return ApiException::createFromStdClass($status);
    }

    /** @param array<string, int> $fields */
    public static function document(string $path, array $fields = []): Document
    {
        $values = [];
        foreach ($fields as $name => $value) {
            $values[$name] = (new Value())->setIntegerValue($value);
        }

        return (new Document())
            ->setName(self::DATABASE . '/documents/' . $path)
            ->setFields($values)
            ->setCreateTime(new Timestamp())
            ->setUpdateTime(new Timestamp());
    }

    public function startUnaryCall(Call $call, array $options)
    {
        $response = $this->respond($call);

        return $response instanceof ApiException
            ? Create::rejectionFor($response)
            : Create::promiseFor($response);
    }

    public function startServerStreamingCall(Call $call, array $options)
    {
        $response = $this->respond($call);

        return new ServerStream(new FakeStreamingCall($response instanceof ApiException ? $response : (array) $response));
    }

    public function startBidiStreamingCall(Call $call, array $options)
    {
        throw new \LogicException('not used');
    }

    public function startClientStreamingCall(Call $call, array $options)
    {
        throw new \LogicException('not used');
    }

    public function close() {}

    /** @return Message|list<Message>|ApiException */
    private function respond(Call $call): Message|array|ApiException
    {
        $pos = strrpos($call->getMethod(), '/');
        $rpc = $pos === false ? $call->getMethod() : substr($call->getMethod(), $pos + 1);
        $this->calls[] = $rpc;
        $request = $call->getMessage();
        $handler = $this->handlers[$rpc] ?? match ($rpc) {
            'BatchGetDocuments' => $this->defaultBatchGetDocuments(...),
            'BatchWrite' => $this->defaultBatchWrite(...),
            'BeginTransaction' => $this->defaultBeginTransaction(...),
            'Commit' => $this->defaultCommit(...),
            'ListCollectionIds' => $this->defaultListCollectionIds(...),
            'ListDocuments' => $this->defaultListDocuments(...),
            'Rollback' => $this->defaultRollback(...),
            'RunAggregationQuery' => $this->defaultRunAggregationQuery(...),
            'RunQuery' => $this->defaultRunQuery(...),
            default => throw new \LogicException("no fake response for $rpc"),
        };

        try {
            $result = $handler($request);
        } catch (Throwable $e) {
            if ($this->onCall !== null) {
                ($this->onCall)($rpc, true);
            }

            throw $e;
        }
        if ($this->onCall !== null) {
            ($this->onCall)($rpc, $result instanceof ApiException);
        }

        return $result;
    }

    private function defaultCommit(CommitRequest $request): CommitResponse
    {
        $results = array_map(static fn() => (new WriteResult())->setUpdateTime(new Timestamp()), iterator_to_array($request->getWrites()));

        return (new CommitResponse())->setWriteResults($results)->setCommitTime(new Timestamp());
    }

    private function defaultBatchWrite(BatchWriteRequest $request): BatchWriteResponse
    {
        $writes = iterator_to_array($request->getWrites());

        return (new BatchWriteResponse())
            ->setWriteResults(array_map(static fn() => (new WriteResult())->setUpdateTime(new Timestamp()), $writes))
            ->setStatus(array_map(static fn() => (new Status())->setCode(Code::OK), $writes));
    }

    private function defaultBeginTransaction(): BeginTransactionResponse
    {
        return (new BeginTransactionResponse())->setTransaction('tx-1');
    }

    private function defaultRollback(): GPBEmpty
    {
        return new GPBEmpty();
    }

    /** @return list<BatchGetDocumentsResponse> */
    private function defaultBatchGetDocuments(BatchGetDocumentsRequest $request): array
    {
        return array_map(
            static fn(string $name) => (new BatchGetDocumentsResponse())
                ->setFound(self::document(substr($name, strlen(self::DATABASE . '/documents/')), ['n' => 1]))
                ->setReadTime(new Timestamp()),
            iterator_to_array($request->getDocuments()),
        );
    }

    /** @return list<RunQueryResponse> */
    private function defaultRunQuery(): array
    {
        return [
            (new RunQueryResponse())->setDocument(self::document('cities/tokyo', ['n' => 1]))->setReadTime(new Timestamp()),
            (new RunQueryResponse())->setDocument(self::document('cities/osaka', ['n' => 2]))->setReadTime(new Timestamp()),
        ];
    }

    /** @return list<RunAggregationQueryResponse> */
    private function defaultRunAggregationQuery(): array
    {
        $result = (new AggregationResult())->setAggregateFields(['count' => (new Value())->setIntegerValue(2)]);

        return [(new RunAggregationQueryResponse())->setResult($result)->setReadTime(new Timestamp())];
    }

    private function defaultListDocuments(): ListDocumentsResponse
    {
        return (new ListDocumentsResponse())->setDocuments([self::document('cities/tokyo'), self::document('cities/osaka')]);
    }

    private function defaultListCollectionIds(): ListCollectionIdsResponse
    {
        return (new ListCollectionIdsResponse())->setCollectionIds(['notes', 'tags']);
    }
}
