<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\Cloud\Firestore\AggregateQuery;
use Google\Cloud\Firestore\BulkWriter;
use Google\Cloud\Firestore\CollectionReference;
use Google\Cloud\Firestore\DocumentReference;
use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\Query;
use Google\Cloud\Firestore\Transaction;

/**
 * Every method that gets an operation span, declared as data.
 *
 * The single source of truth: Hooks registers a hook for each entry, and the
 * contract tests check that each entry still exists upstream.
 *
 * Only operations that both the Java and Node.js clients trace get a span,
 * under the name they share. See "Supported operations" in the top-level README.
 *
 * @internal
 */
final class Operations
{
    /**
     * @return list<Traced>
     */
    public static function all(): array
    {
        return [
            new Traced(DocumentReference::class, 'snapshot', 'DocumentReference.Get', inTransaction: 'Transaction.Get.Document'),
            new Traced(DocumentReference::class, 'create', 'DocumentReference.Create'),
            new Traced(DocumentReference::class, 'set', 'DocumentReference.Set'),
            new Traced(DocumentReference::class, 'update', 'DocumentReference.Update'),
            new Traced(DocumentReference::class, 'delete', 'DocumentReference.Delete'),
            new Traced(DocumentReference::class, 'collections', 'DocumentReference.ListCollections', Shape::Lazy),
            new Traced(CollectionReference::class, 'add', 'CollectionReference.Add'),
            new Traced(CollectionReference::class, 'listDocuments', 'CollectionReference.ListDocuments', Shape::Lazy),
            // CollectionReference inherits documents() from Query.
            // Transaction::runQuery() calls this with a transaction.
            new Traced(Query::class, 'documents', 'Query.Get', inTransaction: 'Transaction.Get.Query', docCount: true),
            // Query::count(), sum() and avg() call this.
            // Transaction::runAggregateQuery() calls this with a transaction.
            new Traced(AggregateQuery::class, 'getSnapshot', 'AggregationQuery.Get', inTransaction: 'Transaction.Get.AggregationQuery'),
            new Traced(Transaction::class, 'snapshot', 'Transaction.Get.Document', docCount: true),
            new Traced(Transaction::class, 'documents', 'Transaction.Get.Documents', docCount: true),
            new Traced(FirestoreClient::class, 'runTransaction', 'Transaction.Run', Shape::Transaction, options: 1),
            // DocumentReference writes commit through a BulkWriter, and so does a
            // transaction, which passes its ID.
            new Traced(BulkWriter::class, 'commit', 'Batch.Commit', inTransaction: 'Transaction.Commit'),
            new Traced(BulkWriter::class, 'rollback', 'Transaction.Rollback'),
            // flush() and close() send one BatchWrite per batch through this private method.
            new Traced(BulkWriter::class, 'sendBatch', 'BulkWriter.Commit'),
        ];
    }
}
