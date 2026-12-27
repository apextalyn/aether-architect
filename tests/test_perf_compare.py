"""Checks for comparing queued performance receipts, with no game dependency."""
import copy
import importlib.util
import pathlib
import unittest


_spec = importlib.util.spec_from_file_location(
    "perf_compare", pathlib.Path(__file__).resolve().parents[1] / "tools/perf_compare.py")
perf_compare = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(perf_compare)


def fixture():
    stage = {"slices": 2, "total_ms": 8, "p95_ms": 5, "maximum_ms": 5}
    return {
        "engine": "2.1.25", "active_mods": {"base": "2.1.25"}, "mod": "aether-architect",
        "version": "0.6.4", "execution": "queued", "space_age": False, "status": "passed",
        "source_matches_tested_lua": True,
        "scenarios": [{
            "name": "circuits-classic", "mode": "classic", "target": "advanced-circuit",
            "requested": 60, "warmup_ticks": 72000, "measurement_ticks": 36000,
            "prefs": {"unit": "min"}, "ok": True, "blueprint_sha256": "a",
            "routing_work": {"expansions": 1400}, "produced_per_minute": 60.1,
            "delivered_per_minute": 60.1,
            "timing": {**stage, "wait_ms": 10, "stages": {"route": stage.copy()}},
        }],
    }


class CompareQueuedPerformance(unittest.TestCase):
    def test_matched_timing_and_changed_fingerprint(self):
        before = fixture()
        after = copy.deepcopy(before)
        row = after["scenarios"][0]
        row["timing"]["total_ms"] = 6
        row["timing"]["stages"]["route"]["total_ms"] = 6
        row["blueprint_sha256"] = "b"
        row["routing_work"]["expansions"] = 1399
        out = perf_compare.compare(before, after)["scenarios"]["circuits-classic"]
        self.assertEqual(out["timing"]["total_ms"],
                         {"before": 8, "after": 6, "delta": -2, "delta_percent": -25})
        self.assertEqual(out["stages"]["route"]["slices"]["delta"], 0)
        self.assertEqual(out["outcome_changes"]["blueprint_sha256"], {"before": "a", "after": "b"})
        self.assertEqual(out["outcome_changes"]["routing_work"]["after"]["expansions"], 1399)

    def test_strict_outcome_rejects_changes_and_missing_proof(self):
        before, after = fixture(), fixture()
        perf_compare.compare(before, after, require_same_outcome=True)
        row = after["scenarios"][0]
        row["delivered_per_minute"] = 59.9
        with self.assertRaisesRegex(ValueError, "different outcome.*delivered_per_minute"):
            perf_compare.compare(before, after, require_same_outcome=True)
        del before["scenarios"][0]["blueprint_sha256"]
        del row["blueprint_sha256"]
        with self.assertRaisesRegex(ValueError, "outcome proof is missing"):
            perf_compare.compare(before, after, require_same_outcome=True)

    def test_median_and_legacy_receipts(self):
        before, after = fixture(), fixture()
        old, new = (entry["scenarios"][0]["timing"] for entry in (before, after))
        new["p50_ms"] = 3
        result = perf_compare.compare(before, after)["scenarios"]["circuits-classic"]
        self.assertNotIn("p50_ms", result["timing"])
        old["p50_ms"] = 4
        old["stages"]["route"]["p50_ms"], new["stages"]["route"]["p50_ms"] = 4, 3
        result = perf_compare.compare(before, after)["scenarios"]["circuits-classic"]
        self.assertEqual(result["timing"]["p50_ms"]["delta_percent"], -25)
        self.assertEqual(result["stages"]["route"]["p50_ms"]["delta"], -1)

    def test_coproduct_target_and_measured_delivery(self):
        before = fixture()
        before["scenarios"][0].update(
            coproduct={"kind": "item", "name": "electronic-circuit", "rate": 30},
            coproduct_per_minute=30)
        after = copy.deepcopy(before)
        perf_compare.compare(before, after, require_same_outcome=True)
        row = after["scenarios"][0]
        row["coproduct_per_minute"] = 29.9
        out = perf_compare.compare(before, after)["scenarios"]["circuits-classic"]
        self.assertEqual(out["outcome_changes"]["coproduct_per_minute"], {"before": 30, "after": 29.9})
        with self.assertRaisesRegex(ValueError, "different outcome.*coproduct_per_minute"):
            perf_compare.compare(before, after, require_same_outcome=True)
        del row["coproduct_per_minute"]
        with self.assertRaisesRegex(ValueError, "outcome proof is missing"):
            perf_compare.compare(before, after, require_same_outcome=True)
        row["coproduct"]["rate"] = 31
        with self.assertRaisesRegex(ValueError, "different coproduct"):
            perf_compare.compare(before, after)

    def test_rejects_mismatched_runtime_and_scenario(self):
        before = fixture()
        for key, value in (("engine", "2.1.24"), ("space_age", True), ("map_gen_seed", 74028)):
            with self.subTest(key=key):
                after = copy.deepcopy(before)
                after[key] = value
                with self.assertRaisesRegex(ValueError, key):
                    perf_compare.compare(before, after)
        for key, value in (("measurement_ticks", 36001), ("target_type", "fluid"),
                           ("surface_effect", {"productivity": 0.25}), ("segments", 2), ("total_goal", 120)):
            with self.subTest(key=key):
                after = copy.deepcopy(before)
                after["scenarios"][0][key] = value
                with self.assertRaisesRegex(ValueError, key):
                    perf_compare.compare(before, after)

    def test_rejects_duplicate_and_unverified_inputs(self):
        before = fixture()
        after = copy.deepcopy(before)
        after["scenarios"].append(after["scenarios"][0])
        with self.assertRaisesRegex(ValueError, "duplicate scenario"):
            perf_compare.compare(before, after)
        after = copy.deepcopy(before)
        after["source_matches_tested_lua"] = False
        with self.assertRaisesRegex(ValueError, "input identity"):
            perf_compare.compare(before, after)

    def test_rejects_different_planets_and_surfaces(self):
        before, after = fixture(), fixture()
        after["planet"] = {"name": "nauvis", "surface": "nauvis", "properties": {}}
        after["scenarios"][0]["surface"] = "nauvis"
        with self.assertRaisesRegex(ValueError, "different planet"):
            perf_compare.compare(before, after)
        before = copy.deepcopy(after)
        after["scenarios"][0]["surface"] = "another-surface"
        with self.assertRaisesRegex(ValueError, "different surface"):
            perf_compare.compare(before, after)
        del after["scenarios"][0]["surface"]
        with self.assertRaisesRegex(ValueError, "missing surface"):
            perf_compare.compare(before, after)

    def test_rejects_failed_reports_and_unfinished_scenarios(self):
        before = fixture()
        for status in ("error", "failed", "running", None):
            with self.subTest(status=status):
                after = copy.deepcopy(before)
                after["status"] = status
                with self.assertRaisesRegex(ValueError, "expected a passed receipt"):
                    perf_compare.compare(before, after)
        for ok in (False, None):
            with self.subTest(ok=ok):
                after = copy.deepcopy(before)
                after["scenarios"][0]["ok"] = ok
                with self.assertRaisesRegex(ValueError, "scenario circuits-classic has not passed"):
                    perf_compare.compare(before, after)

    def test_stage_changes_and_zero_reference_are_visible(self):
        before, after = fixture(), fixture()
        old = before["scenarios"][0]["timing"]
        new = after["scenarios"][0]["timing"]
        old["wait_ms"] = 0
        new["stages"]["route_begin"] = new["stages"].pop("route")
        out = perf_compare.compare(before, after)["scenarios"]["circuits-classic"]
        self.assertEqual(out["timing"]["wait_ms"]["delta"], 10)
        self.assertIsNone(out["timing"]["wait_ms"]["delta_percent"])
        self.assertEqual(out["added_stages"], ["route_begin"])
        self.assertEqual(out["removed_stages"], ["route"])


if __name__ == "__main__":
    unittest.main()
