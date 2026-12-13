---------------------------- MODULE BulkWriter ----------------------------
(***************************************************************************)
(* The batch spans of a BulkWriter (I8).                                   *)
(*                                                                         *)
(* The caller enqueues writes, each from whatever span is current at the   *)
(* time, opening and closing application spans in between. The writer     *)
(* takes the writes in order and groups them into batches of at most       *)
(* MaxBatch, never two writes to one document in a batch (BatchWrite does  *)
(* not allow it). When a batch is cut is left open: Ruby's scheduler takes *)
(* whatever is buffered every millisecond, Python cuts a batch when it is  *)
(* full or a document repeats, PHP cuts them when the writer is closed.    *)
(*                                                                         *)
(* In Ruby and Python ("background"), batches are committed on worker     *)
(* threads, at any moment and possibly two at a time. Batches are cut in   *)
(* order, but a later batch may start before an earlier one: Python's      *)
(* default SendMode.parallel hands each batch to an executor. A batch span *)
(* cannot have every write's span as parent, so it takes the span current  *)
(* at the batch's first write and links the others. In PHP ("caller"),     *)
(* the caller commits the batches itself synchronously when it closes the  *)
(* writer or when an enqueue hits MaxBatch, so the batch span is an        *)
(* ordinary child of the caller's current span at that triggering call.    *)
(*                                                                         *)
(* Span ids are positions in `spans`, in start order; 0 means "no span".   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Docs,           \* the documents the caller may write
    MaxWrites,      \* how many writes the caller may enqueue
    MaxBatch,       \* how many writes fit in one batch
    MaxApp,         \* how many application spans the caller may open
    Workers,        \* how many batches may be committed at once
    Mode,           \* "background" (Ruby, Python) or "caller" (PHP)
    RejectRepeats   \* a second write to a document raises (Ruby, PHP)

VARIABLES
    spans,      \* Seq of [name, parent, links, ends]
    ctx,        \* the caller's context: a stack of application span ids
    written,    \* Seq of [doc, ctx]: every write enqueued, in order
    buffered,   \* Seq of [doc, ctx]: the writes not yet in a batch
    queued,     \* Seq of batches cut but not yet being committed
    commits,    \* the commits in progress: a set of [batch, rpc, phase]
    closing,    \* "open", "closing" (inside close()), "closed"
    finished

vars == <<spans, ctx, written, buffered, queued, commits, closing, finished>>

Top == IF ctx = <<>> THEN 0 ELSE ctx[Len(ctx)]
NewId == Len(spans) + 1
Start(name, parent, links) ==
    spans' = Append(spans, [name |-> name, parent |-> parent, links |-> links, ends |-> 0])
End(id) == spans' = [spans EXCEPT ![id].ends = @ + 1]
DocsIn(batch) == {batch[k].doc : k \in DOMAIN batch}
AppCount == Cardinality({i \in DOMAIN spans : spans[i].name = "app"})

\* The caller is inside close() or a synchronous caller-thread commit.
CallerBusy == closing = "closing" \/ (Mode = "caller" /\ commits # {})

---------------------------------------------------------------------------
\* The caller's own spans.

AppStart ==
    /\ ~CallerBusy /\ ~finished /\ AppCount < MaxApp
    /\ Start("app", Top, {})
    /\ ctx' = Append(ctx, NewId)
    /\ UNCHANGED <<written, buffered, queued, commits, closing, finished>>

AppEnd ==
    /\ ~CallerBusy /\ ~finished /\ ctx # <<>>
    /\ End(Top)
    /\ ctx' = SubSeq(ctx, 1, Len(ctx) - 1)
    /\ UNCHANGED <<written, buffered, queued, commits, closing, finished>>

---------------------------------------------------------------------------
\* Enqueueing. Where repeats are rejected, a second write to a document
\* raises and nothing is enqueued.

Enqueue(d) ==
    /\ ~CallerBusy /\ closing = "open" /\ ~finished /\ Len(written) < MaxWrites
    /\ RejectRepeats => d \notin DocsIn(written)
    /\ written' = Append(written, [doc |-> d, ctx |-> Top])
    /\ buffered' = Append(buffered, [doc |-> d, ctx |-> Top])
    /\ UNCHANGED <<spans, ctx, queued, commits, closing, finished>>

Close ==
    /\ ~CallerBusy /\ closing = "open" /\ ~finished
    /\ closing' = "closing"
    /\ UNCHANGED <<spans, ctx, written, buffered, queued, commits, finished>>

\* close() returns once every write has been committed.
Closed ==
    /\ closing = "closing" /\ buffered = <<>> /\ queued = <<>> /\ commits = {}
    /\ closing' = "closed"
    /\ UNCHANGED <<spans, ctx, written, buffered, queued, commits, finished>>

---------------------------------------------------------------------------
\* Committing a batch: its span, then its BatchWrite RPC under it.

ParentOf(batch) == IF Mode = "caller" THEN Top ELSE batch[1].ctx
LinksOf(batch) ==
    IF Mode = "caller" THEN {}
    ELSE {batch[k].ctx : k \in 2..Len(batch)} \ {0, batch[1].ctx}

\* The batches the writer may cut next: the first n buffered writes, with no
\* document twice.
Cuts == {n \in 1..MaxBatch :
            n <= Len(buffered) /\ Cardinality(DocsIn(SubSeq(buffered, 1, n))) = n}

\* Cutting a batch is not observable; committing it is.
Cut ==
    /\ ~finished
    /\ \E n \in Cuts :
        /\ queued' = Append(queued, SubSeq(buffered, 1, n))
        /\ buffered' = SubSeq(buffered, n + 1, Len(buffered))
    /\ UNCHANGED <<spans, ctx, written, commits, closing, finished>>

Without(seq, k) == SubSeq(seq, 1, k - 1) \o SubSeq(seq, k + 1, Len(seq))

CommitStart ==
    /\ ~finished /\ Cardinality(commits) < Workers
    \* In caller mode, batches are committed synchronously one at a time, in order,
    \* either during close() or when a batch reaches MaxBatch.
    /\ Mode = "caller" => commits = {}
    /\ \E k \in DOMAIN queued :
        /\ Mode = "caller" => k = 1 /\ (closing = "closing" \/ Len(queued[k]) = MaxBatch)
        /\ Start("BulkWriter.Commit", ParentOf(queued[k]), LinksOf(queued[k]))
        /\ queued' = Without(queued, k)
    /\ commits' = commits \cup {[batch |-> NewId, rpc |-> 0, phase |-> "started"]}
    /\ UNCHANGED <<ctx, written, buffered, closing, finished>>

CommitRpcStart(c) ==
    /\ c.phase = "started"
    /\ Start("BatchWrite", c.batch, {})
    /\ commits' = (commits \ {c}) \cup {[c EXCEPT !.rpc = NewId, !.phase = "sending"]}
    /\ UNCHANGED <<ctx, written, buffered, queued, closing, finished>>

CommitRpcEnd(c) ==
    /\ c.phase = "sending"
    /\ End(c.rpc)
    /\ commits' = (commits \ {c}) \cup {[c EXCEPT !.phase = "sent"]}
    /\ UNCHANGED <<ctx, written, buffered, queued, closing, finished>>

CommitEnd(c) ==
    /\ c.phase = "sent"
    /\ End(c.batch)
    /\ commits' = commits \ {c}
    /\ UNCHANGED <<ctx, written, buffered, queued, closing, finished>>

---------------------------------------------------------------------------

\* The end of the scenario: no commit is in progress and the caller is back
\* where it started. Worker threads send every buffered write in the end;
\* in caller mode, writes stay unsent when the caller never closed the
\* writer (it raised before getting there).
Finish ==
    /\ ~finished /\ closing \in {"open", "closed"} /\ ctx = <<>> /\ commits = {}
    /\ Mode = "background" => buffered = <<>> /\ queued = <<>>
    /\ finished' = TRUE
    /\ UNCHANGED <<spans, ctx, written, buffered, queued, commits, closing>>

Init ==
    /\ spans = <<>> /\ ctx = <<>> /\ written = <<>> /\ buffered = <<>> /\ queued = <<>>
    /\ commits = {} /\ closing = "open" /\ finished = FALSE

Next ==
    \/ AppStart \/ AppEnd
    \/ \E d \in Docs : Enqueue(d)
    \/ Close \/ Closed
    \/ Cut \/ CommitStart
    \/ \E c \in commits : CommitRpcStart(c) \/ CommitRpcEnd(c) \/ CommitEnd(c)
    \/ Finish

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------
\* What invariants.md promises, stated over the spans and the writes.

IsBatch(i) == spans[i].name = "BulkWriter.Commit"
Ended(i) == spans[i].ends > 0
Referenced(i) == {spans[i].parent} \cup spans[i].links

\* I1.
EndsAtMostOnce == \A i \in DOMAIN spans : spans[i].ends <= 1
NothingLeftOpen == finished => \A i \in DOMAIN spans : Ended(i)

\* I8: a batch span neither links its own parent nor links "no span".
LinksAreOthers ==
    \A i \in DOMAIN spans : IsBatch(i) => spans[i].parent \notin spans[i].links /\ 0 \notin spans[i].links

\* I8 (background): every span current at a write is the parent of, or
\* linked from, some batch span, once the writer has been closed.
EveryWriteIsReferenced ==
    (Mode = "background" /\ closing = "closed") =>
        \A k \in DOMAIN written :
            written[k].ctx # 0 => \E i \in DOMAIN spans : IsBatch(i) /\ written[k].ctx \in Referenced(i)

\* I8 (background): and nothing else is.
OnlyWritesAreReferenced ==
    Mode = "background" =>
        \A i \in DOMAIN spans : IsBatch(i) =>
            Referenced(i) \subseteq {written[k].ctx : k \in DOMAIN written} \cup {0}

\* I6: the RPC falls within its batch span.
RpcWithinBatch ==
    \A i \in DOMAIN spans : spans[i].name = "BatchWrite" /\ Ended(spans[i].parent) => Ended(i)

\* I2/I8: close() returns only once every batch span, and its RPC, has ended.
CloseWaitsForCommits ==
    closing = "closed" => \A i \in DOMAIN spans : spans[i].name \in {"BulkWriter.Commit", "BatchWrite"} => Ended(i)

\* I3: committing never changes the caller's context.
ContextHoldsOnlyApplicationSpans == \A k \in DOMAIN ctx : spans[ctx[k]].name = "app"

\* Not promised, and not true: a batch span may start after its parent ended
\* (a write inside a request span, then close() after the request). Checking
\* it as an invariant shows how that happens.
ParentStillOpenAtStart ==
    \A i \in DOMAIN spans : IsBatch(i) /\ spans[i].parent > 0 =>
        ~(Ended(spans[i].parent) /\ ~Ended(i) /\ i = Len(spans))

=============================================================================
