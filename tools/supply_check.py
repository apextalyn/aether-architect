"""Measure factory output in an isolated Factorio profile.

Requires Factorio 2.1.24 or later in the 2.1 series. Use --base-only without
Space Age. The default is 20 in-game minutes of warm-up and 10 of measurement.
"""
import argparse
import json
import math
from pathlib import Path
import re
import shutil
from statistics import median
import zipfile

from common import INSTALL, MOD, PACKAGE, ROOT, SOURCE, VERSION, check, display, run, sha, sha_bytes
from factorio import (add_factorio_option, add_package_options, add_report_option, fresh_profile,
                      install_mod, read_package, run_harness, write_report)

TEST = ROOT / "tests/game/external_supply.lua"
REPORT = "supply-acceptance.json"
CASES = (
    "military", "production", "circuits", "chemical", "chemical100", "battery250", "accumulator250",
    "rails", "iron", "cable-default", "cable-explicit", "segment", "battery-chain", "chemical-capacity", "superconductor", "casting", "shared-battery",
    "sulfuric-export", "electric-engine", "rocket-fuel", "low-density",
    "agricultural", "bioflux", "blocked-recipe", "blocked-machine", "molten-copper-export", "molten-iron-export-reuse", "metallurgic",
    "metallurgic-lava", "casting-lava-reuse", "electromagnetic", "lithium", "lithium-smelting", "ice-platform",
    "circuits200", "red100", "long500", "silo1", "god-module", "four-input-module", "five-input-armor", "five-input-silo",
    "cable-lane", "cable-express", "split-circuits", "parallel-circuits", "shared-cable", "shared-circuits", "productive-cable", "gas-export",
    "slow-processors", "shared-inputs", "reserve-auto", "reserve-segments", "full-cable", "parallel-cable", "parallel-metals", "smelt-limit",
)


def timing_stats(samples):
    ordered = sorted(samples)
    return {"slices": len(ordered), "total_ms": sum(ordered),
            "p50_ms": median(ordered), "p95_ms": ordered[math.ceil(0.95 * len(ordered)) - 1], "maximum_ms": ordered[-1]}


def actual_output(row):
    """Gate the full window and five chronological delivery bins independently."""
    target, produced, delivered, ticks, quantum = (row.get(key) for key in
        ("requested", "produced_per_minute", "delivered_per_minute",
         "measurement_ticks", "sample_count_tolerance"))
    samples = row.get("delivered_per_minute_samples")
    values = (target, produced, delivered, ticks, quantum)
    if (row.get("blueprint_export_import") is not True or not isinstance(samples, list) or len(samples) != 5
            or any(type(n) not in (int, float) or not math.isfinite(n) or n < 0 for n in (*values, *samples))
            or not (target and ticks and quantum)):
        return {"ok": False, "failures": ["incomplete physical measurements"]}
    minutes = ticks / 3600
    lower, upper = target * 0.95, target * 1.05
    # A batch can cross a bin edge. It cannot excuse a deficient full
    # window or substitute for measuring enough batches.
    batch_fraction = quantum / (target * minutes)
    minimum = max(0, math.floor(lower * minutes / 5) - quantum) * 5 / minutes
    low_bins = [i for i, sample in enumerate(samples, 1) if sample + 1e-9 < minimum]
    failures = []
    if batch_fraction > 0.05 + 1e-9:
        failures.append("measurement too short for 5% batch resolution")
    if produced + 1e-9 < lower:
        failures.append("underproduction")
    if not lower - 1e-9 <= delivered <= upper + 1e-9:
        failures.append("delivery outside target tolerance")
    if not math.isclose(sum(samples) / 5, delivered, rel_tol=1e-9, abs_tol=1e-9):
        failures.append("delivery bins disagree with full measurement")
    if low_bins:
        failures.append("low delivery bins")
    return {"ok": not failures, "failures": failures, "batch_fraction": batch_fraction,
            "minimum_per_bin_per_minute": minimum, "low_bins": low_bins}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    add_factorio_option(parser)
    add_report_option(parser)
    parser.add_argument("--case", action="append", choices=CASES)
    add_package_options(parser)
    parser.add_argument("--mode", choices=["classic", "compact"])
    parser.add_argument("--planet", choices=["nauvis", "vulcanus", "fulgora", "gleba", "aquilo"],
                        help="run the Space Age cases on the actual planet in a new profile")
    execution = parser.add_mutually_exclusive_group()
    execution.add_argument("--staged-classic", action="store_true",
                           help="profile Classic through the same staged build and budgets as the GUI")
    execution.add_argument("--queued", action="store_true",
                           help="profile both modes through the generation queue used by the GUI")
    parser.add_argument("--base-only", action="store_true", help="disable Space Age and its other bundled mods")
    parser.add_argument("--god-module", type=Path, help="God Module mod ZIP for --case god-module")
    parser.add_argument("--quick", action="store_true", help="diagnostic: 5+2 simulated minutes")
    parser.add_argument("--warmup-minutes", type=int, default=20,
                        help="simulated minutes before measuring output (default: 20)")
    parser.add_argument("--measure-minutes", type=int, default=10,
                        help="measurement duration after warm-up")
    parser.add_argument("--require-target", action="store_true", help="exit with an error if any scenario fails")
    parser.add_argument("--accuracy", action="store_true", help="check 5%% delivery tolerance, actual production and five delivery bins")
    args = parser.parse_args()
    if not 1 <= args.warmup_minutes <= 60 or (args.quick and args.warmup_minutes != 20):
        parser.error("--warmup-minutes must be 1–60 and cannot be used with --quick")
    if not 1 <= args.measure_minutes <= 60 or (args.quick and args.measure_minutes != 10):
        parser.error("--measure-minutes must be 1–60 and cannot be used with --quick")
    if args.staged_classic and args.mode != "classic":
        parser.error("--staged-classic requires --mode classic")
    if args.base_only and (args.planet or args.god_module):
        parser.error("--base-only cannot be combined with --planet or --god-module")
    god_case = "god-module" in (args.case or [])
    if god_case != bool(args.god_module) or god_case and args.planet:
        parser.error("--case god-module and --god-module must be used together on the lab surface")
    if args.god_module and (not args.god_module.is_file() or
                            not re.fullmatch(r"god-module_\d+\.\d+\.\d+\.zip", args.god_module.name)):
        parser.error("--god-module needs a God Module install ZIP")

    package = read_package(parser, args)
    duration = "quick" if args.quick else f"{args.measure_minutes}min"
    if args.warmup_minutes != 20:
        duration = f"warmup{args.warmup_minutes}-{duration}"
    suffix = "-".join(filter(None, [args.planet, *(args.case or ["matrix"]), args.mode,
                                    "base" if args.base_only else None,
                                    "queued" if args.queued else None,
                                    "staged" if args.staged_classic else None, duration,
                                    "package" if package is not None else None]))
    work, mods = fresh_profile(f"supply-{args.planet or 'lab'}")
    install_mod(mods, package)
    extra_mods = ()
    if args.god_module:
        shutil.copy2(args.god_module, mods)
        extra_mods = ("god-module",)
    warmup, window = (18000, 7200) if args.quick else (args.warmup_minutes * 3600, args.measure_minutes * 3600)
    substitutions = {
        "__MOD__": f"__{MOD}__",
        "__PLANET__": json.dumps(args.planet) if args.planet else "nil",
        "__MODE__": json.dumps(args.mode) if args.mode else "nil",
        "__CASES__": ",".join(f"[{json.dumps(case)}]=true" for case in args.case or []),
        "__STAGED_CLASSIC__": str(args.staged_classic).lower(),
        "__QUEUED__": str(args.queued).lower(),
        "__ACCURACY__": str(args.accuracy).lower(),
        "__WARMUP__": str(warmup),
        "__MEASUREMENT__": str(window),
    }
    test = TEST.read_text(encoding="utf8")
    for marker, value in substitutions.items():
        test = test.replace(marker, value)

    # The benchmark stops when the report is ready. Leave enough ticks for
    # each requested warm-up and measurement, including long matrix runs.
    runs = len(args.case or CASES) * (1 if args.mode else 2)
    ticks = max(1_500_000, (warmup + window + 10_000) * runs)
    report, engine_log, seconds, save_unchanged = run_harness(
        args.factorio, work, mods,
        harness_name="supply-tests",
        harness_title="Isolated external supply checks",
        harness_dependency=f"{MOD} = {VERSION}",
        test_source=test, report_name=REPORT, ticks=ticks,
        extra_mods=extra_mods, space_age=not args.base_only)
    if args.base_only:
        active = set(report["active_mods"])
        unexpected = active - {"core", "base", MOD, "supply-tests"}
        check(not unexpected, f"unexpected mods in base-only run: {sorted(unexpected)}")
    report["wall_seconds"] = round(seconds, 2)
    report["source_save_unchanged"] = save_unchanged
    report["execution"] = "queued" if args.queued else "staged-classic" if args.staged_classic else "direct"
    if args.god_module:
        report["god_module_zip_sha256"] = sha(mods / args.god_module.name)
    profile_pattern = (r"AETHER-ARCHITECT-TIMING ([\w-]+)#s\d+-([^ ]+) Duration: ([\d.]+)ms"
                       if args.queued else r"NEXT_SLICE ([\w-]+) ([^ ]+) Duration: ([\d.]+)ms")
    logged_slices = re.findall(profile_pattern, engine_log)
    for row in report.get("scenarios", []):
        if args.accuracy and row.get("outcome") != "expected_refusal":
            row["actual_output"] = actual_output(row)
            if not row["actual_output"]["ok"]:
                row["ok"] = False
                if report["status"] == "passed":
                    report["status"] = "failed"
        if row.get("blueprint_export_import"):
            row["blueprint_sha256"] = sha(work / "userdata/script-output" / f"{row['name']}.txt")
        stages = {}
        for scenario, stage, ms in logged_slices:
            if scenario == row["name"]:
                stages.setdefault(stage, []).append(float(ms))
        if stages:
            row["timing"] = timing_stats([ms for samples in stages.values() for ms in samples])
            row["timing"]["stages"] = {stage: timing_stats(samples) for stage, samples in stages.items()}
        wait = re.search(r"NEXT_WAIT " + re.escape(row["name"]) + r" Duration: ([\d.]+)ms", engine_log)
        if wait and stages:
            row["timing"]["wait_ms"] = float(wait[1])
    report["mod"] = MOD
    report["version"] = VERSION
    report["profile"] = display(work)
    if package is not None:
        tested = mods / INSTALL.name
        report["package_sha256"] = sha(tested)
        with zipfile.ZipFile(tested) as archive:
            report["tested_sha256"] = {key.split("/", 1)[1]: sha_bytes(archive.read(key))
                                       for key in archive.namelist() if not key.endswith("/")}
    else:
        tested = mods / PACKAGE
        report["tested_sha256"] = {path.relative_to(tested).as_posix(): sha(path)
                                   for path in tested.rglob("*") if path.is_file()}
    source_lua = {path.relative_to(SOURCE).as_posix(): sha(path) for path in SOURCE.rglob("*.lua")}
    tested_lua = {name: digest for name, digest in report["tested_sha256"].items()
                  if name.endswith(".lua")}
    report["source_matches_tested_lua"] = source_lua == tested_lua

    rows = report.get("scenarios", [])
    passed = sum(bool(row.get("ok")) for row in rows)
    print(f"Supply: {report.get('status')} · {passed}/{len(rows)} · {seconds:.2f} s")
    if report.get("error"):
        print(report["error"])
    for row in rows:
        status = "OK" if row.get("ok") else "FAIL"
        delivered, requested = row.get("delivered_per_minute"), row.get("requested")
        rate = (f" · {delivered:.4g}/{requested:.4g} per min"
                if isinstance(delivered, (int, float)) and isinstance(requested, (int, float))
                else "")
        error = f" · {row['error']}" if row.get("error") else ""
        problems = row.get("actual_output", {}).get("failures", ())
        if not error and problems:
            error = " — " + ", ".join(problems)
        print(f"{status} {row['name']}{rate}{error}")
    check(report.get("status") in ("passed", "failed"), report.get("error", "incomplete run"))

    output = args.out or work / f"supply-{suffix}.json"
    write_report(output, report)
    print(f"Report: {display(output)}")
    check(save_unchanged, "disposable save was modified")
    if package is None:
        check(report["source_matches_tested_lua"], "working Lua sources changed during the game run")
    if args.require_target:
        check(report["status"] == "passed", "one or more production scenarios failed (see the report above)")


if __name__ == "__main__":
    run(main)
