"""Tests for the checker: each invariant must catch a deliberately broken observation.

A checker that reports nothing is indistinguishable from a library that has no
bugs, so every rule is shown to fire at least once.

    python -m unittest conformance/test_check.py
"""

from __future__ import annotations

import copy
import sys
import unittest
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check import check, load_table


def span(span_id: str, name: str, kind: str, parent: str | None, start: int, end: int, **extra: Any) -> dict[str, Any]:
    return {
        "id": span_id, "name": name, "kind": kind, "parent": parent, "foreign": extra.pop("foreign", False),
        "links": [], "status": "unset", "events": [], "attributes": {}, "start": start, "end": end, "end_calls": 1,
        **extra,
    }


def step(step_id: str, do: str, start: int, end: int, before: str | None, **extra: Any) -> dict[str, Any]:
    return {"id": step_id, "do": do, "start": start, "end": end, "before": before, "after": before,
            "error": None, "result": None, **extra}


def valid() -> dict[str, Any]:
    """request > doc.get (DocumentReference.Get > BatchGetDocuments), then a bulk write."""
    return {
        "spans": [
            span("app", "request", "internal", None, 1, 20, foreign=True),
            span("op", "DocumentReference.Get", "internal", "app", 4, 7),
            span("rpc", "BatchGetDocuments", "client", "op", 5, 6),
            span("w1", "first", "internal", None, 10, 12, foreign=True),
            span("w2", "second", "internal", None, 13, 15, foreign=True),
            span("bulk", "BulkWriter.Commit", "internal", "w1", 16, 18, links=["w2"]),
            span("bw", "BatchWrite", "client", "bulk", 17, 17),
        ],
        "steps": [
            step("0", "app_span", 2, 21, None),
            step("0.0", "doc.get", 3, 8, "app", result={"exists": True}),
            step("1", "bulk", 9, 19, None, writes=[{"current": "w1"}, {"current": "w2"}]),
        ],
        "rpcs": ["BatchGetDocuments", "BatchWrite"],
    }


SCENARIO = {"steps": [
    {"do": "app_span", "name": "request", "steps": [{"do": "doc.get", "path": "cities/tokyo"}]},
    {"do": "bulk", "writes": [{"path": "cities/a", "app_span": "first"}, {"path": "cities/b", "app_span": "second"}]},
]}


def find(obs: dict[str, Any], span_id: str) -> dict[str, Any]:
    return next(s for s in obs["spans"] if s["id"] == span_id)


def invariants(obs: dict[str, Any], **kwargs: Any) -> set[str]:
    return {v.invariant for v in check(obs, **kwargs)}


class CheckerTest(unittest.TestCase):
    def test_a_valid_observation_passes(self) -> None:
        self.assertEqual(check(valid(), uninstrumented=valid(), double=valid()), [])

    def test_a_parent_the_runner_did_not_report(self) -> None:
        obs = valid()
        find(obs, "rpc")["parent"] = "missing"
        self.assertIn("runner", invariants(obs))

    def test_i1_a_span_that_never_ends(self) -> None:
        obs = valid()
        find(obs, "rpc")["end_calls"] = 0
        self.assertIn("I1", invariants(obs))

    def test_i1_a_span_ended_twice(self) -> None:
        obs = valid()
        find(obs, "op")["end_calls"] = 2
        self.assertIn("I1", invariants(obs))

    def test_i2_an_operation_with_the_wrong_parent(self) -> None:
        obs = valid()
        find(obs, "op")["parent"] = None
        self.assertIn("I2", invariants(obs))

    def test_i2_an_rpc_under_an_rpc(self) -> None:
        obs = valid()
        obs["spans"].append(span("rpc2", "Commit", "client", "rpc", 5, 6))
        self.assertIn("I2", invariants(obs))

    def test_i3_a_step_that_leaves_a_span_current(self) -> None:
        obs = valid()
        obs["steps"][1]["after"] = "op"
        self.assertIn("I3", invariants(obs))

    def test_i4_user_code_inside_an_rpc_span(self) -> None:
        obs = valid()
        obs["steps"][1]["user_code"] = [{"form": "block", "current": "rpc"}]
        self.assertIn("I4", invariants(obs))

    def test_i4_a_loop_body_inside_the_operation(self) -> None:
        obs = valid()
        obs["steps"][1]["user_code"] = [{"form": "iteration", "current": "op"}]
        self.assertIn("I4", invariants(obs))

    def test_i4_a_block_outside_the_operation(self) -> None:
        obs = valid()
        obs["steps"][1]["user_code"] = [{"form": "block", "current": "app"}]
        self.assertIn("I4", invariants(obs))

    def test_i5_an_operation_nested_in_itself(self) -> None:
        obs = valid()
        obs["spans"].append(span("op2", "DocumentReference.Get", "internal", "op", 5, 6))
        self.assertIn("I5", invariants(obs))

    def test_i5_partition_query_allows_same_name_client_child(self) -> None:
        obs = {
            "spans": [
                span("op", "PartitionQuery", "internal", None, 1, 4),
                span("rpc", "PartitionQuery", "client", "op", 2, 3),
            ],
            "steps": [step("0", "partition", 0, 5, None)],
            "rpcs": ["PartitionQuery"],
        }
        self.assertNotIn("I5", invariants(obs))

    def test_i5_installing_twice_adds_spans(self) -> None:
        twice = valid()
        twice["spans"].append(span("op2", "DocumentReference.Get", "internal", "app", 5, 6))
        self.assertIn("I5", invariants(valid(), double=twice))

    def test_i5_installing_twice_checks_i1_and_i3(self) -> None:
        twice = copy.deepcopy(valid())
        find(twice, "op")["end_calls"] = 2
        self.assertIn("I1", invariants(valid(), double=twice))
        twice2 = copy.deepcopy(valid())
        twice2["steps"][1]["after"] = "op"
        self.assertIn("I3", invariants(valid(), double=twice2))

    def test_i2_an_operation_parented_to_prior_step_rpc(self) -> None:
        obs = copy.deepcopy(valid())
        obs["spans"].append(span("op2", "DocumentReference.Get", "internal", "rpc", 12, 14))
        obs["steps"].append(step("2", "doc.get", 11, 15, None))
        self.assertIn("I2", invariants(obs))

    def test_i2_an_rpc_only_call_with_wrong_parent(self) -> None:
        obs = {
            "spans": [
                span("app", "req", "internal", None, 1, 6, foreign=True),
                span("rpc", "ExecutePipeline", "client", None, 3, 4),
            ],
            "steps": [step("0", "pipeline", 2, 5, "app")],
            "rpcs": ["ExecutePipeline"],
        }
        self.assertIn("I2", invariants(obs))

    def test_i5_error_step_with_sent_rpc_and_no_spans(self) -> None:
        obs = {
            "spans": [],
            "steps": [step("0", "doc.get", 0, 5, None, error={"type": "errors.Boom"})],
            "rpcs": ["BatchGetDocuments"],
            "rpc_attempts": [{"rpc": "BatchGetDocuments", "at": 2, "failed": True}],
        }
        scenario = {"steps": [{"do": "doc.get", "path": "cities/tokyo"}]}
        self.assertIn("I5", invariants(obs, scenario=scenario))

    def test_i5_error_leaf_hiding_dispatched_rpc(self) -> None:
        obs = {
            "spans": [span("op", "DocumentReference.Get", "internal", None, 1, 4, status="error",
                           attributes={"error.type": "errors.Boom"},
                           events=[{"name": "exception", "attributes": {"exception.type": "errors.Boom"}}])],
            "steps": [step("0", "doc.get", 0, 5, None, error={"type": "errors.Boom"})],
            "rpcs": ["BatchGetDocuments"],
            "rpc_attempts": [{"rpc": "BatchGetDocuments", "at": 2, "failed": True}],
        }
        scenario = {"steps": [{"do": "doc.get", "path": "cities/tokyo"}]}
        self.assertIn("I5", invariants(obs, scenario=scenario))

    def test_i5_a_valid_observation_matches_the_table(self) -> None:
        self.assertEqual(check(valid(), scenario=SCENARIO), [])

    def test_i5_an_rpc_span_of_the_wrong_kind(self) -> None:
        obs = valid()
        find(obs, "rpc")["kind"] = "internal"
        self.assertIn("I5", invariants(obs, scenario=SCENARIO))

    def test_i5_a_missing_rpc_span(self) -> None:
        obs = valid()
        obs["spans"] = [s for s in obs["spans"] if s["id"] != "rpc"]
        self.assertIn("I5", invariants(obs, scenario=SCENARIO))

    def test_i5_failed_attempts_may_come_before_the_rpc(self) -> None:
        obs = valid()
        obs["spans"].append(span("try", "BatchGetDocuments", "client", "op", 4, 5, status="error"))
        self.assertNotIn("I5", invariants(obs, scenario=SCENARIO))

    def test_i5_an_rpc_span_repeated_after_it_succeeded(self) -> None:
        obs = valid()
        obs["spans"].append(span("again", "BatchGetDocuments", "client", "op", 6, 6))
        self.assertIn("I5", invariants(obs, scenario=SCENARIO))

    def test_i5_a_step_the_table_does_not_list(self) -> None:
        obs = valid()
        obs["steps"][1]["do"] = "doc.frobnicate"
        self.assertIn("I5", invariants(obs, scenario=SCENARIO))

    def test_i5_a_language_tree_replaces_the_shared_one(self) -> None:
        obs = valid()
        obs["language"] = "python"
        obs["steps"][1]["do"] = "doc.delete"
        find(obs, "op")["name"] = "DocumentReference.Delete"
        find(obs, "rpc")["name"] = "Commit"
        self.assertNotIn("I5", invariants(obs, scenario=SCENARIO))
        obs["language"] = "ruby"
        self.assertIn("I5", invariants(obs, scenario=SCENARIO))

    def test_i5_a_transaction_has_no_reads_after_its_body_raises(self) -> None:
        scenario = {"steps": [{"do": "transaction", "steps": [
            {"do": "tx.get", "path": "a/1"}, {"do": "tx.fail"}, {"do": "tx.get", "path": "a/2"}]}]}
        obs = {
            "language": "php",
            "spans": [
                span("run", "Transaction.Run", "internal", None, 2, 11),
                span("begin", "BeginTransaction", "client", "run", 3, 3),
                span("get", "Transaction.Get.Document", "internal", "run", 4, 6),
                span("bgd", "BatchGetDocuments", "client", "get", 5, 5),
                span("rb", "Transaction.Rollback", "internal", "run", 7, 9),
                span("rbr", "Rollback", "client", "rb", 8, 8),
            ],
            "steps": [step("0", "transaction", 1, 12, None, error={"type": "ValueError"})],
            "rpcs": ["BeginTransaction", "BatchGetDocuments", "Rollback"],
        }
        self.assertNotIn("I5", invariants(obs, scenario=scenario))
        # The read after tx.fail cannot have run.
        obs["spans"] += [span("get2", "Transaction.Get.Document", "internal", "run", 6, 6),
                         span("bgd2", "BatchGetDocuments", "client", "get2", 6, 6)]
        self.assertIn("I5", invariants(obs, scenario=scenario))

    def test_the_table_parses(self) -> None:
        table = load_table()
        self.assertIn("doc.get", table)
        self.assertEqual(table["doc.get"][""][0].children[0].kind, "client")

    def test_i6_an_rpc_that_outlives_its_operation(self) -> None:
        obs = valid()
        find(obs, "rpc")["end"] = 9
        self.assertIn("I6", invariants(obs))

    def test_i7_an_error_without_error_type(self) -> None:
        obs = valid()
        op = find(obs, "op")
        op["status"] = "error"
        op["events"] = [{"name": "exception", "attributes": {"exception.type": "Boom"}}]
        obs["steps"][1]["error"] = {"type": "Boom"}
        self.assertIn("I7", invariants(obs))

    def test_i7_an_error_recorded_twice(self) -> None:
        obs = valid()
        op = find(obs, "op")
        op["status"] = "error"
        op["attributes"] = {"error.type": "Boom"}
        op["events"] = [{"name": "exception", "attributes": {"exception.type": "Boom"}}] * 2
        self.assertIn("I7", invariants(obs))

    def test_i7_an_error_the_operation_did_not_record(self) -> None:
        obs = valid()
        obs["steps"][1]["error"] = {"type": "Boom"}
        self.assertIn("I7", invariants(obs))

    def test_i7_an_error_type_without_its_module(self) -> None:
        obs = valid()
        op = find(obs, "op")
        op["status"] = "error"
        op["attributes"] = {"error.type": "Boom"}
        op["events"] = [{"name": "exception", "attributes": {"exception.type": "Boom"}}]
        obs["steps"][1]["error"] = {"type": "errors.Boom"}
        self.assertIn("I7", invariants(obs))

    def test_i7_inner_span_missing_error_on_failed_rpc_attempt(self) -> None:
        obs = {
            "spans": [
                span("op", "DocumentReference.Set", "internal", None, 1, 6, status="error",
                     attributes={"error.type": "errors.Boom"},
                     events=[{"name": "exception", "attributes": {"exception.type": "errors.Boom"}}]),
                span("batch", "Batch.Commit", "internal", "op", 2, 5),
                span("rpc", "Commit", "client", "batch", 3, 4),
            ],
            "steps": [step("0", "doc.set", 0, 7, None, error={"type": "errors.Boom"})],
            "rpcs": ["Commit"],
            "rpc_attempts": [{"rpc": "Commit", "at": 3, "failed": True}],
        }
        self.assertIn("I7", invariants(obs))

    def test_i7_prior_lazy_span_missing_error_on_later_read(self) -> None:
        obs = {
            "spans": [
                span("q", "Query.Get", "internal", None, 1, 10),
                span("rpc", "RunQuery", "client", "q", 2, 9),
            ],
            "steps": [
                step("0", "read", 0, 5, None, result=["a"]),
                step("1", "read", 6, 11, None, error={"type": "errors.Boom"}),
            ],
            "rpcs": ["RunQuery"],
        }
        self.assertIn("I7", invariants(obs))

    def test_i8_a_batch_parented_to_the_wrong_write(self) -> None:
        obs = valid()
        bulk = find(obs, "bulk")
        bulk["parent"], bulk["links"] = "w2", ["w1"]
        self.assertIn("I8", invariants(obs))

    def test_i8_a_missing_link(self) -> None:
        obs = valid()
        find(obs, "bulk")["links"] = []
        self.assertIn("I8", invariants(obs))

    def test_i8_a_batch_committed_by_the_caller_is_parented_to_the_caller(self) -> None:
        obs = valid()
        obs["steps"][2]["batch_thread"] = "caller"
        self.assertIn("I8", invariants(obs))
        find(obs, "bulk")["parent"] = None
        find(obs, "bulk")["links"] = []
        self.assertNotIn("I8", invariants(obs))

    def test_i8_a_caller_batch_with_links_fails(self) -> None:
        obs = valid()
        obs["steps"][2]["batch_thread"] = "caller"
        find(obs, "bulk")["parent"] = None
        self.assertIn("I8", invariants(obs))

    def test_i8_a_caller_threshold_flush_uses_triggering_write_span(self) -> None:
        obs = {
            "spans": [
                span("w1", "first", "internal", None, 2, 4, foreign=True),
                span("w2", "second", "internal", None, 6, 12, foreign=True),
                span("bulk", "BulkWriter.Commit", "internal", "w2", 8, 10),
                span("bw", "BatchWrite", "client", "bulk", 9, 9),
            ],
            "steps": [
                step("0", "bulk", 1, 15, None, batch_thread="caller",
                     writes=[{"current": "w1", "start": 3, "end": 3}, {"current": "w2", "start": 7, "end": 11}]),
            ],
            "rpcs": ["BatchWrite"],
        }
        self.assertNotIn("I8", invariants(obs))

    def test_i9_different_exhausted_flag(self) -> None:
        plain = copy.deepcopy(valid())
        plain["steps"][1]["exhausted"] = True
        self.assertIn("I9", invariants(valid(), uninstrumented=plain))

    def test_i9_an_extra_rpc(self) -> None:
        plain = copy.deepcopy(valid())
        plain["rpcs"] = ["BatchWrite"]
        self.assertIn("I9", invariants(valid(), uninstrumented=plain))

    def test_i9_a_different_result(self) -> None:
        plain = valid()
        plain["steps"][1]["result"] = {"exists": False}
        self.assertIn("I9", invariants(valid(), uninstrumented=plain))


if __name__ == "__main__":
    unittest.main()
