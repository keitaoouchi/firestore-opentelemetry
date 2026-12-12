----------------------------- MODULE LazyRead -----------------------------
(***************************************************************************)
(* The spans of lazy queries, as seen from the caller.                     *)
(*                                                                         *)
(* A lazy query (Ruby's Query#get without a block, Python's Query.stream)  *)
(* returns at once and sends nothing. Its operation span starts at the     *)
(* first read, with the caller's span at that moment as parent (I2), and   *)
(* its RPC span starts under it. The caller may read until the results run *)
(* out, or drop the query part-way; a dropped query's spans are ended when *)
(* the garbage collector reclaims it, which may happen at any later moment *)
(* (in Ruby, a finalizer can run between any two steps of other work).     *)
(*                                                                         *)
(* Around the queries, the caller opens and closes application spans and   *)
(* runs other, eager operations (a document get), so that every order of   *)
(* these events is explored.                                               *)
(*                                                                         *)
(* Span ids are positions in `spans`, in start order; 0 means "no span".   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Queries,        \* the lazy queries the caller may open
    MaxApp,         \* how many application spans the caller may open
    MaxOther,       \* how many eager operations the caller may run
    GcEndsSpans     \* FALSE models the Ruby bug fixed in #10: GC ends nothing

VARIABLES
    spans,      \* Seq of [name, parent, ends]: every span started so far
    ctx,        \* the caller's context: a stack of application span ids
    q,          \* the state of each lazy query
    op,         \* the operation span of each query (0 before the first read)
    rpc,        \* the RPC span of each query (0 before the first read)
    other,      \* the eager operation in progress: "idle", "op", "rpc", "rpcEnded"
    otherOp,    \* its operation span
    otherRpc,   \* its RPC span
    finished    \* the end of the scenario has been reached

vars == <<spans, ctx, q, op, rpc, other, otherOp, otherRpc, finished>>

\* Lazy query states. "starting" and "ending" are inside one call by the
\* caller (the first read, the read that finds no more results); "dropped"
\* means the caller let go of the query and the collector has yet to run.
QueryStates == {"closed", "opened", "starting", "reading", "ending", "dropped", "done"}

OpNames  == {"Query.Get", "DocumentReference.Get"}
RpcNames == {"RunQuery", "BatchGetDocuments"}

Top == IF ctx = <<>> THEN 0 ELSE ctx[Len(ctx)]

\* The caller is inside a call to the client library.
Busy == other # "idle" \/ \E x \in Queries : q[x] \in {"starting", "ending"}

AppCount == Cardinality({i \in DOMAIN spans : spans[i].name = "app"})

Start(name, parent) == spans' = Append(spans, [name |-> name, parent |-> parent, ends |-> 0])
NewId == Len(spans) + 1
End(id) == spans' = [spans EXCEPT ![id].ends = @ + 1]

---------------------------------------------------------------------------
\* The caller's own spans.

AppStart ==
    /\ ~Busy /\ ~finished /\ AppCount < MaxApp
    /\ Start("app", Top)
    /\ ctx' = Append(ctx, NewId)
    /\ UNCHANGED <<q, op, rpc, other, otherOp, otherRpc, finished>>

AppEnd ==
    /\ ~Busy /\ ~finished /\ ctx # <<>>
    /\ End(Top)
    /\ ctx' = SubSeq(ctx, 1, Len(ctx) - 1)
    /\ UNCHANGED <<q, op, rpc, other, otherOp, otherRpc, finished>>

---------------------------------------------------------------------------
\* Lazy queries.

Open(x) ==
    /\ ~Busy /\ ~finished /\ q[x] = "closed"
    /\ q' = [q EXCEPT ![x] = "opened"]
    /\ UNCHANGED <<spans, ctx, op, rpc, other, otherOp, otherRpc, finished>>

FirstRead(x) ==
    /\ ~Busy /\ q[x] = "opened"
    /\ Start("Query.Get", Top)
    /\ op' = [op EXCEPT ![x] = NewId]
    /\ q' = [q EXCEPT ![x] = "starting"]
    /\ UNCHANGED <<ctx, rpc, other, otherOp, otherRpc, finished>>

RpcStart(x) ==
    /\ q[x] = "starting"
    /\ Start("RunQuery", op[x])
    /\ rpc' = [rpc EXCEPT ![x] = NewId]
    /\ q' = [q EXCEPT ![x] = "reading"]
    /\ UNCHANGED <<ctx, op, other, otherOp, otherRpc, finished>>

\* The read that finds no more results ends the RPC, then the operation.
Exhaust(x) ==
    /\ ~Busy /\ q[x] = "reading"
    /\ End(rpc[x])
    /\ q' = [q EXCEPT ![x] = "ending"]
    /\ UNCHANGED <<ctx, op, rpc, other, otherOp, otherRpc, finished>>

ExhaustEnd(x) ==
    /\ q[x] = "ending"
    /\ End(op[x])
    /\ q' = [q EXCEPT ![x] = "done"]
    /\ UNCHANGED <<ctx, op, rpc, other, otherOp, otherRpc, finished>>

\* The caller lets go of the query: nothing is observed until the collector runs.
Drop(x) ==
    /\ ~Busy /\ q[x] \in {"opened", "reading"}
    /\ q' = [q EXCEPT ![x] = IF q[x] = "opened" THEN "done" ELSE "dropped"]
    /\ UNCHANGED <<spans, ctx, op, rpc, other, otherOp, otherRpc, finished>>

\* The collector ends the spans of a dropped query, innermost first. It runs
\* on no particular schedule, so these steps may come between any others.
GcRpc(x) ==
    /\ GcEndsSpans /\ q[x] = "dropped" /\ spans[rpc[x]].ends = 0
    /\ End(rpc[x])
    /\ UNCHANGED <<ctx, q, op, rpc, other, otherOp, otherRpc, finished>>

GcOp(x) ==
    /\ GcEndsSpans /\ q[x] = "dropped" /\ spans[rpc[x]].ends > 0
    /\ End(op[x])
    /\ q' = [q EXCEPT ![x] = "done"]
    /\ UNCHANGED <<ctx, op, rpc, other, otherOp, otherRpc, finished>>

---------------------------------------------------------------------------
\* An eager operation: its spans start and end within one call.

OtherStart ==
    /\ ~Busy /\ ~finished /\ other = "idle"
    /\ Cardinality({i \in DOMAIN spans : spans[i].name = "DocumentReference.Get"}) < MaxOther
    /\ Start("DocumentReference.Get", Top)
    /\ otherOp' = NewId /\ other' = "op"
    /\ UNCHANGED <<ctx, q, op, rpc, otherRpc, finished>>

OtherRpcStart ==
    /\ other = "op"
    /\ Start("BatchGetDocuments", otherOp)
    /\ otherRpc' = NewId /\ other' = "rpc"
    /\ UNCHANGED <<ctx, q, op, rpc, otherOp, finished>>

OtherRpcEnd ==
    /\ other = "rpc"
    /\ End(otherRpc) /\ other' = "rpcEnded"
    /\ UNCHANGED <<ctx, q, op, rpc, otherOp, otherRpc, finished>>

OtherEnd ==
    /\ other = "rpcEnded"
    /\ End(otherOp) /\ other' = "idle"
    /\ UNCHANGED <<ctx, q, op, rpc, otherOp, otherRpc, finished>>

---------------------------------------------------------------------------
\* The end of the scenario (invariants.md, Terms): every query has been
\* released and collected, and the caller is back where it started.
Finish ==
    /\ ~finished /\ ~Busy /\ ctx = <<>>
    /\ \A x \in Queries : q[x] \in {"closed", "done"}
    /\ finished' = TRUE
    /\ UNCHANGED <<spans, ctx, q, op, rpc, other, otherOp, otherRpc>>

Init ==
    /\ spans = <<>> /\ ctx = <<>>
    /\ q = [x \in Queries |-> "closed"]
    /\ op = [x \in Queries |-> 0] /\ rpc = [x \in Queries |-> 0]
    /\ other = "idle" /\ otherOp = 0 /\ otherRpc = 0
    /\ finished = FALSE

Next ==
    \/ AppStart \/ AppEnd
    \/ \E x \in Queries :
        Open(x) \/ FirstRead(x) \/ RpcStart(x) \/ Exhaust(x) \/ ExhaustEnd(x)
        \/ Drop(x) \/ GcRpc(x) \/ GcOp(x)
    \/ OtherStart \/ OtherRpcStart \/ OtherRpcEnd \/ OtherEnd
    \/ Finish

Spec == Init /\ [][Next]_vars /\ \A x \in Queries : WF_vars(GcRpc(x)) /\ WF_vars(GcOp(x))

---------------------------------------------------------------------------
\* What invariants.md promises, stated over the spans alone.

IsOp(i)  == spans[i].name \in OpNames
IsRpc(i) == spans[i].name \in RpcNames
Ended(i) == spans[i].ends > 0

\* I1: no span ends twice.
EndsAtMostOnce == \A i \in DOMAIN spans : spans[i].ends <= 1

\* I1: at the end of the scenario, every span has ended.
NothingLeftOpen == finished => \A i \in DOMAIN spans : Ended(i)

\* I2: an RPC span's parent is an operation span; an operation span's parent
\* is never an RPC span (I4: the caller's code never runs inside one).
Parents ==
    \A i \in DOMAIN spans :
        /\ spans[i].parent < i
        /\ IsRpc(i) => spans[i].parent > 0 /\ IsOp(spans[i].parent)
        /\ IsOp(i) => spans[i].parent = 0 \/ ~IsRpc(spans[i].parent)

\* I6: an RPC span does not outlive its operation.
RpcWithinOperation ==
    \A i \in DOMAIN spans : IsRpc(i) /\ Ended(spans[i].parent) => Ended(i)

\* I3: the instrumentation never leaves its spans in the caller's context.
ContextHoldsOnlyApplicationSpans ==
    \A k \in DOMAIN ctx : spans[ctx[k]].name = "app"

\* I1, over time: a dropped query's spans are eventually ended.
DroppedQueriesEnd == \A x \in Queries : (q[x] = "dropped") ~> (q[x] = "done")

=============================================================================
