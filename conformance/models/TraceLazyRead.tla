-------------------------- MODULE TraceLazyRead ----------------------------
(***************************************************************************)
(* Trace validation for LazyRead: is a trace recorded from a real package  *)
(* one of the behaviours LazyRead allows?                                  *)
(*                                                                         *)
(* TraceData defines `Trace`, the observed events in order. Every step of  *)
(* the model that changes what can be observed (a span starts or ends, the *)
(* scenario ends) must match the next event; steps that change nothing     *)
(* observable (opening a query, dropping it) are free. The trace is        *)
(* accepted when some behaviour consumes all of it, which TLC reports as a *)
(* violation of NotAccepted.                                               *)
(***************************************************************************)
EXTENDS LazyRead, TraceData, TLC

VARIABLE i

traceVars == <<vars, i>>

Ev == Trace[i + 1]

StartMatches ==
    /\ Len(spans') = Len(spans) + 1
    /\ Ev.kind = "start"
    /\ Ev.name = spans'[Len(spans')].name
    /\ Ev.parent = spans'[Len(spans')].parent

EndMatches ==
    /\ Len(spans') = Len(spans)
    /\ Ev.kind = "end"
    /\ Ev.span \in DOMAIN spans
    /\ spans'[Ev.span].ends = spans[Ev.span].ends + 1

FinishMatches == Ev.kind = "finish" /\ finished' /\ ~finished

Observable == spans' # spans \/ finished' # finished

TraceInit == Init /\ i = 0

TraceNext ==
    /\ Next
    /\ IF Observable
       THEN /\ i < Len(Trace)
            /\ StartMatches \/ EndMatches \/ FinishMatches
            /\ i' = i + 1
       ELSE i' = i

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

ASSUME TLCSet(1, 0)

\* Always true; remembers the longest prefix of the trace that was matched.
LongestPrefix == TLCSet(1, IF i > TLCGet(1) THEN i ELSE TLCGet(1))

NotAccepted == i < Len(Trace)

Report == PrintT(<<"matched", TLCGet(1), "of", Len(Trace)>>)

=============================================================================
