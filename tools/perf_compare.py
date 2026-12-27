"""Compare queued supply timings from two matched runs; never launch Factorio."""
import argparse
import json
import math
from pathlib import Path


RUN_FIELDS = ("engine", "active_mods", "mod", "version", "execution", "space_age",
              "god_module_zip_sha256", "planet")
CASE_FIELDS = ("mode", "target", "requested", "warmup_ticks", "measurement_ticks", "prefs")
OPTIONAL_CASE_FIELDS = ("surface", "surface_effect", "target_type", "coproduct", "segments", "total_goal")
TIMINGS = ("slices", "total_ms", "p95_ms", "maximum_ms", "wait_ms")
OUTCOMES = ("ok", "blueprint_sha256", "routing_work", "produced_per_minute",
            "delivered_per_minute")


def match(a, b, fields, label):
    for key in fields:
        if a.get(key) != b.get(key):
            raise ValueError(f"{label}: different {key}")


def cases(report, label):
    if not isinstance(report, dict):
        raise ValueError(f"{label}: expected a JSON object")
    if report.get("execution") != "queued":
        raise ValueError(f"{label}: expected a queued supply report")
    if report.get("status") != "passed":
        raise ValueError(f"{label}: expected a passed receipt, not failed or partial")
    if report.get("source_matches_tested_lua") is not True:
        raise ValueError(f"{label}: Lua input identity is not verified")
    if any(key not in report for key in RUN_FIELDS
           if key not in ("god_module_zip_sha256", "planet")):
        raise ValueError(f"{label}: incomplete run identity")
    rows = {}
    for case in report.get("scenarios", []):
        name = case["name"]
        if case.get("ok") is not True:
            raise ValueError(f"{label}: scenario {name} has not passed")
        if report.get("planet") is not None and not case.get("surface"):
            raise ValueError(f"{label}: missing surface for planetary scenario {name}")
        if name in rows:
            raise ValueError(f"{label}: duplicate scenario {name}")
        rows[name] = case
    if not rows:
        raise ValueError(f"{label}: no scenarios")
    return rows


def delta(before, after):
    return {"before": before, "after": after, "delta": round(after - before, 6),
            "delta_percent": round(100 * (after / before - 1), 3) if before else None}


def timings(a, b, *, overall, label):
    fields = TIMINGS if overall else TIMINGS[:-1]
    # Old receipts can still be compared without a median.
    if "p50_ms" in a and "p50_ms" in b:
        fields += ("p50_ms",)
    result = {}
    for key in fields:
        before, after = a.get(key), b.get(key)
        if any(type(n) not in (int, float) or not math.isfinite(n) or n < 0
               for n in (before, after)):
            raise ValueError(f"{label}: missing or invalid {key}")
        result[key] = delta(before, after)
    return result


def compare(before, after, *, require_same_outcome=False):
    old_rows, new_rows = cases(before, "before"), cases(after, "after")
    match(before, after, (*RUN_FIELDS, "map_gen_seed"), "run")
    if old_rows.keys() != new_rows.keys():
        raise ValueError("different scenario sets")
    rows = {}
    for name in sorted(old_rows):
        old, new = old_rows[name], new_rows[name]
        if any(key not in r for r in (old, new) for key in CASE_FIELDS):
            raise ValueError(f"{name}: incomplete scenario identity")
        match(old, new, CASE_FIELDS + OPTIONAL_CASE_FIELDS, name)
        outcomes = OUTCOMES
        if old.get("coproduct") is not None:
            outcomes += ("coproduct_per_minute",)
        changes = {key: {"before": old.get(key), "after": new.get(key)}
                   for key in outcomes if old.get(key) != new.get(key)}
        if require_same_outcome:
            if any(row.get(key) is None for row in (old, new) for key in outcomes):
                raise ValueError(f"{name}: outcome proof is missing")
            if changes:
                raise ValueError(f"{name}: different outcome ({', '.join(changes)})")
        a, b = old["timing"], new["timing"]
        sa, sb = a["stages"], b["stages"]
        rows[name] = {
            "timing": timings(a, b, overall=True, label=name),
            "stages": {s: timings(sa[s], sb[s], overall=False, label=f"{name}/{s}")
                       for s in sorted(sa.keys() & sb.keys())},
            "added_stages": sorted(sb.keys() - sa.keys()),
            "removed_stages": sorted(sa.keys() - sb.keys()),
            "outcome_changes": changes,
        }
    return {
        "engine": before["engine"], "active_mods": before["active_mods"],
        "before_status": before.get("status"), "after_status": after.get("status"),
        "before_package_sha256": before.get("package_sha256"),
        "after_package_sha256": after.get("package_sha256"),
        "scenarios": rows,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--require-same-outcome", action="store_true",
                        help="fail if blueprint, routing work or measured rates are missing or differ")
    args = parser.parse_args()
    try:
        reports = [json.loads(p.read_text(encoding="utf-8-sig"))
                   for p in (args.before, args.after)]
        comparison = compare(*reports, require_same_outcome=args.require_same_outcome)
        output = json.dumps(comparison, indent=2, allow_nan=False)
    except (OSError, KeyError, TypeError, ValueError) as error:
        parser.exit(2, f"Cannot compare queued runs: {error}\n")
    print(output)


if __name__ == "__main__":
    main()
