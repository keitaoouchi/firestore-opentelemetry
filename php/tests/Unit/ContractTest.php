<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Google\Cloud\Firestore\AggregateQuery;
use Google\Cloud\Firestore\BulkWriter;
use Google\Cloud\Firestore\CollectionReference;
use Google\Cloud\Firestore\DocumentReference;
use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\Query;
use Google\Cloud\Firestore\Transaction;
use Google\Cloud\Firestore\V1\Client\FirestoreClient as GapicClient;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Operations;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Shape;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Traced;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;
use ReflectionClass;
use ReflectionMethod;

/**
 * Checks what the instrumentation relies on in google/cloud-firestore, so an
 * upstream rename fails here first, with a clear message.
 */
final class ContractTest extends TestCase
{
    /** @return iterable<string, array{Traced}> */
    public static function operations(): iterable
    {
        foreach (Operations::all() as $operation) {
            yield "{$operation->class}::{$operation->method}" => [$operation];
        }
    }

    #[DataProvider('operations')]
    public function test_traced_method_exists(Traced $operation): void
    {
        self::assertTrue(
            method_exists($operation->class, $operation->method),
            "{$operation->class}::{$operation->method} is gone",
        );
    }

    #[DataProvider('operations')]
    public function test_options_parameter_is_where_the_table_says(Traced $operation): void
    {
        if ($operation->inTransaction === null && $operation->shape !== Shape::Transaction) {
            $this->expectNotToPerformAssertions();

            return;
        }
        $parameters = (new ReflectionMethod($operation->class, $operation->method))->getParameters();
        self::assertSame('options', ($parameters[$operation->options] ?? null)?->getName());
    }

    #[DataProvider('operations')]
    public function test_lazy_methods_return_an_item_iterator(Traced $operation): void
    {
        if ($operation->shape !== Shape::Lazy) {
            $this->expectNotToPerformAssertions();

            return;
        }
        $method = new ReflectionMethod($operation->class, $operation->method);
        $declared = (string) $method->getReturnType();
        self::assertTrue(
            $declared === 'Google\Cloud\Core\Iterator\ItemIterator' || str_contains((string) $method->getDocComment(), '@return ItemIterator'),
            "{$operation->class}::{$operation->method} no longer returns an ItemIterator",
        );
    }

    /** @return iterable<string, array{class-string, string}> */
    public static function properties(): iterable
    {
        $read = [
            [DocumentReference::class, 'name'],
            [CollectionReference::class, 'name'],
            [Query::class, 'parentName'],
            [Query::class, 'query'],
            [AggregateQuery::class, 'parentName'],
            [AggregateQuery::class, 'query'],
            [BulkWriter::class, 'database'],
            [Transaction::class, 'database'],
            [FirestoreClient::class, 'database'],
        ];
        foreach ([DocumentReference::class, CollectionReference::class, Query::class, AggregateQuery::class, BulkWriter::class, Transaction::class, FirestoreClient::class] as $class) {
            $read[] = [$class, 'gapicClient'];
        }
        foreach ($read as [$class, $property]) {
            yield "$class::\$$property" => [$class, $property];
        }
    }

    /**
     * @param class-string $class
     */
    #[DataProvider('properties')]
    public function test_private_property_read_for_attributes_exists(string $class, string $property): void
    {
        self::assertTrue((new ReflectionClass($class))->hasProperty($property), "$class::\$$property is gone");
    }

    public function test_the_project_id_of_the_client_is_readable(): void
    {
        self::assertTrue((new ReflectionClass(FirestoreClient::class))->hasProperty('projectId'));
    }

    public function test_the_generated_client_takes_middleware(): void
    {
        // @phpstan-ignore function.alreadyNarrowedType (true for the installed gax; the test guards future releases)
        self::assertTrue(method_exists(GapicClient::class, 'prependMiddleware'));
        self::assertTrue((new ReflectionClass(GapicClient::class))->hasMethod('createCallStack'));
    }
}
