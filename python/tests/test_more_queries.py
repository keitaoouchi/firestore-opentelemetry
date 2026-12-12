"""Vector queries, partition queries, and pipelines."""

from __future__ import annotations

import pytest
from google.cloud import firestore
from google.cloud.firestore_v1.base_vector_query import DistanceMeasure
from google.cloud.firestore_v1.vector import Vector
from opentelemetry.trace import SpanKind

from opentelemetry.instrumentation.firestore._patches import _firestore_version

from .test_usage import InstrumentedTestCase


class TestVectorQueries(InstrumentedTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.fake.seed("users/bob", {"name": "Bob"})
        self.nearest = self.db.collection("users").find_nearest(
            "embedding", Vector([1.0, 2.0]), distance_measure=DistanceMeasure.EUCLIDEAN, limit=5
        )

    def test_get_nests_run_query_under_the_operation(self) -> None:
        results = self.nearest.get()

        self.assertEqual(len(results), 2)
        get, rpc = self.span("VectorQuery.Get"), self.span("RunQuery")
        self.assertEqual(rpc.parent.span_id, get.context.span_id)
        self.assertEqual(get.attributes["gcp.firestore.doc_count"], 2)
        self.assertEqual(get.attributes["db.collection.name"], "users")
        self.assertNotIn("Query.Get", {s.name for s in self.get_finished_spans()})

    def test_stream_opens_the_span_when_iteration_starts(self) -> None:
        stream = self.nearest.stream()
        self.assertFalse(self.get_finished_spans())

        next(stream)
        stream.close()

        self.assertEqual(self.span("VectorQuery.Get").attributes["gcp.firestore.doc_count"], 1)

    def test_inside_a_transaction_it_is_a_transactional_query(self) -> None:
        @firestore.transactional
        def run(transaction):
            self.nearest.get(transaction=transaction)

        run(self.db.transaction())

        run_span = self.span("Transaction.Run")
        self.assertEqual(self.span("Transaction.Get.Query").parent.span_id, run_span.context.span_id)
        self.assertNotIn("VectorQuery.Get", {s.name for s in self.get_finished_spans()})


class TestPartitionQueries(InstrumentedTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.fake.seed("users/bob", {"name": "Bob"})
        self.fake.seed("users/carol", {"name": "Carol"})

    def test_the_operation_wraps_the_rpc_of_the_same_name(self) -> None:
        partitions = list(self.db.collection_group("users").get_partitions(3))

        self.assertEqual(len(partitions), 3)
        operation, rpc = sorted(
            (s for s in self.get_finished_spans() if s.name == "PartitionQuery"),
            key=lambda s: s.kind != SpanKind.INTERNAL,
        )
        self.assertEqual(operation.kind, SpanKind.INTERNAL)
        self.assertEqual(rpc.kind, SpanKind.CLIENT)
        self.assertEqual(rpc.parent.span_id, operation.context.span_id)
        self.assertEqual(operation.attributes["db.collection.name"], "users")


@pytest.mark.skipif(_firestore_version().release < (2, 23), reason="pipelines arrived in google-cloud-firestore 2.23.0")
class TestPipelines(InstrumentedTestCase):
    def test_execute_nests_execute_pipeline_under_the_operation(self) -> None:
        results = self.db.pipeline().collection("users").execute()

        self.assertEqual(len(results), 1)
        operation, rpc = self.span("Pipeline.Execute"), self.span("ExecutePipeline")
        self.assertEqual(operation.kind, SpanKind.INTERNAL)
        self.assertEqual(rpc.parent.span_id, operation.context.span_id)
        self.assertEqual(operation.attributes["db.operation.name"], "Pipeline.Execute")

    def test_stream_opens_the_span_when_iteration_starts(self) -> None:
        stream = self.db.pipeline().collection("users").stream()
        self.assertFalse(self.get_finished_spans())

        self.assertEqual(len(list(stream)), 1)

        self.assertEqual(self.span("ExecutePipeline").parent.span_id, self.span("Pipeline.Execute").context.span_id)
