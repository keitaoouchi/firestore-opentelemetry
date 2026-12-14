# Expected span trees

This is the expected operations table that [I5](invariants.md#i5-the-span-tree-of-each-operation-is-fixed)
refers to. For each scenario step, it lists the instrumentation spans the step must produce, and
`check.py` compares each step against it. Like `invariants.md`, this file is a specification:
it says what the packages promise, and a change here needs review.

## How to read a tree

- Each line is one span: its name and its kind (`internal` for operation spans,
  `client` for RPC spans). Indentation shows parent and child; siblings are in start order.
- A tree holds the spans that started during the step. A span whose parent is not in the tree
  (an application span, or nothing) is a root; where a root's parent must be is I2's business.
- `(none)` means the step produces no instrumentation span.
- A line ending in ` +` matches one or more spans in a row with that name and subtree, and a line
  ending in ` ?` matches zero or one.
- A line `{step}` stands for the tree of each nested step of that kind, in order, indented to
  that line. The transaction tree uses it for the reads in its body.
- An RPC line also matches failed attempts before it: several spans with that name in a row,
  where every span but the last has status `ERROR`. PHP records one RPC span per attempt, and
  its client libraries retry some calls on their own.
- An entry is named after a step, optionally followed by qualifiers that say when it applies:
  - `first`: the first `read` of its lazy query, or the first `tx.get` of its transaction body.
    A `read` right after a `read` that raised is also first, since a restartable iterator may
    start the query again;
  - `raises`: the step raises;
  - `no reads` / `no writes`: the transaction body has no `tx.get` / no `tx.set` before the
    step that raises, if one does.

  A step uses the entry with the most of its qualifiers that has a tree for the language, and
  the plain `step` entry when none does.
- A step that raises may stop early, so some spans may be missing:
  - it may produce no spans at all, when the client rejects the call before it starts an
    operation (PHP's BulkWriter rejects a second write to the same document this way);
  - a span with status `ERROR` and no children matches a line whatever the line's children are,
    since the client rejected that call before sending anything (Python's transactions reject a
    read after a write this way);
  - a span with status `ERROR` may be the last of its siblings, even where the tree lists more
    after it, since the client may stop at that failure (PHP does not roll back a transaction
    whose `BeginTransaction` failed);
  - in a body that raises, `{step}` may stand for fewer nested steps than the body lists, since
    the observation does not say which step raised.
- A block headed `python`, `ruby` or `php` replaces the shared tree for that language. Each says
  why: the client libraries are built differently, and the instrumentation follows what they
  actually send.
- `app_span` and `fail_next` steps are not compared; the steps nested in `app_span` are.
- Every other step needs an entry; a step the table does not list is reported.

The names follow the Supported operations table in the top-level README.

## Documents

### doc.get

```tree
DocumentReference.Get (internal)
  BatchGetDocuments (client)
```

### doc.create

```tree
DocumentReference.Create (internal)
  Batch.Commit (internal)
    Commit (client)
```

### doc.set

```tree
DocumentReference.Set (internal)
  Batch.Commit (internal)
    Commit (client)
```

### doc.update

```tree
DocumentReference.Update (internal)
  Batch.Commit (internal)
    Commit (client)
```

### doc.delete

```tree
DocumentReference.Delete (internal)
  Batch.Commit (internal)
    Commit (client)
```

The Python client sends the `Commit` RPC from `DocumentReference.delete` itself, without a write
batch:

```tree python
DocumentReference.Delete (internal)
  Commit (client)
```

### col.add

```tree
CollectionReference.Add (internal)
  DocumentReference.Create (internal)
    Batch.Commit (internal)
      Commit (client)
```

## Queries

### query.get

```tree
Query.Get (internal)
  RunQuery (client)
```

### query.each

```tree
Query.Get (internal)
  RunQuery (client)
```

### aggregate.get

```tree
AggregationQuery.Get (internal)
  RunAggregationQuery (client)
```

### Lazy queries

A lazy operation starts at its first read (I2), so its spans belong to the first `read` step of
its handle.

#### query.open

```tree
(none)
```

#### read, first

```tree
Query.Get (internal)
  RunQuery (client)
```

#### read

```tree
(none)
```

#### close

Explicitly closing a started lazy iterator ends its open spans without starting new ones:

```tree
(none)
```

#### drop

Dropping an unread lazy iterator sends no RPC and starts no span:

```tree
(none)
```

## Writes

### batch.commit

```tree
Batch.Commit (internal)
  Commit (client)
```

### bulk

`BulkWriter` emits `BatchWrite` RPC spans only (no `BulkWriter.Commit` operation span):

```tree
BatchWrite (client) +
```

## Transactions

### transaction

`{tx.get}` stands for each read in the body. Writes in the body (`tx.set`) are buffered and sent
with `Commit`, so they have no spans of their own.

```tree
Transaction.Run (internal)
  BeginTransaction (client)
  {tx.get}
  Transaction.Commit (internal)
    Commit (client)
```

The Ruby client begins the transaction at its first read (see `tx.get, first`):

```tree ruby
Transaction.Run (internal)
  {tx.get}
  Transaction.Commit (internal)
    Commit (client)
```

### transaction, raises

When the body raises, the transaction is rolled back instead of committed. When `Commit` fails,
the transaction is rolled back after it:

```tree
Transaction.Run (internal)
  BeginTransaction (client)
  {tx.get}
  Transaction.Commit (internal) ?
    Commit (client)
  Transaction.Rollback (internal)
    Rollback (client)
```

A Ruby transaction that has not begun (its body raised before the first read, or the first
read's `BeginTransaction` failed) sends nothing when it rolls back:

```tree ruby
Transaction.Run (internal)
  {tx.get}
  Transaction.Commit (internal) ?
    Commit (client)
  Transaction.Rollback (internal)
    Rollback (client) ?
```

### transaction, no writes

The PHP client rolls back a transaction that has nothing to write, instead of committing it:

```tree php
Transaction.Run (internal)
  BeginTransaction (client)
  {tx.get}
  Transaction.Rollback (internal)
    Rollback (client)
```

### transaction, raises, no writes

A PHP transaction with nothing to write ends with a rollback, and when that rollback fails, the
client rolls back once more before it raises:

```tree php
Transaction.Run (internal)
  BeginTransaction (client)
  {tx.get}
  Transaction.Rollback (internal) ?
    Rollback (client)
  Transaction.Rollback (internal)
    Rollback (client)
```

### transaction, no reads

A Ruby transaction that reads nothing begins when it commits:

```tree ruby
Transaction.Run (internal)
  Transaction.Commit (internal)
    BeginTransaction (client)
    Commit (client)
```

### transaction, raises, no reads

```tree ruby
Transaction.Run (internal)
  Transaction.Commit (internal) ?
    BeginTransaction (client)
    Commit (client)
  Transaction.Rollback (internal)
    Rollback (client) ?
```

#### tx.get

```tree
Transaction.Get.Document (internal)
  BatchGetDocuments (client)
```

#### tx.get, first

In Ruby, the first read of a transaction sends `BeginTransaction` before reading:

```tree ruby
Transaction.Get.Document (internal)
  BeginTransaction (client)
  BatchGetDocuments (client)
```
