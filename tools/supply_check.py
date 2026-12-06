"""Physical production acceptance in isolated .runtime/aa-routes-* profiles.

Not part of the offline build. Needs Factorio 2.1.24+ with Space Age. Heavy:
20 warm-up minutes and 10 measured minutes per run.
"""
import argparse
import json
import re
import shutil
import zipfile
from uuid import uuid4

from common import DIST, EVIDENCE, ROOT, SOURCE, VERSION, VENDOR, check, run, sha, sha_bytes
from factorio import add_factorio_option, fresh_profile, run_harness

TEST = ROOT / "tests/game/external_supply.lua"
REPORT = "supply-acceptance.json"
CASES = (
    "military", "production", "circuits", "chemical", "chemical100", "battery250", "accumulator250",
    "rails", "iron", "battery-chain", "chemical-capacity", "superconductor", "casting", "shared-battery",
    "agricultural", "bioflux", "molten-copper-export", "molten-iron-export-reuse", "metallurgic",
    "metallurgic-lava", "casting-lava-reuse", "electromagnetic", "lithium", "lithium-smelting", "ice-platform",
)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    add_factorio_option(parser)
    parser.add_argument("--original", action="store_true",
                        help="run the untouched AutoPrint Fixed 0.2.2 instead")
    parser.add_argument("--case", action="append", choices=CASES)
    version_options = parser.add_mutually_exclusive_group()
    version_options.add_argument("--baseline", nargs="?", const="0.4.5", choices=["0.4.5", "0.4.4", "0.4.3"],
                                 help="test the previous install ZIP (default: 0.4.5)")
    version_options.add_argument("--package", action="store_true", help="test the current install ZIP")
    parser.add_argument("--mode", choices=["classic", "compact"])
    parser.add_argument("--planet", choices=["nauvis", "vulcanus", "fulgora", "gleba", "aquilo"],
                        help="run the Space Age cases on the actual planet in a new profile")
    parser.add_argument("--staged-classic", action="store_true",
                        help="profile Classic through the same staged build and budgets as the GUI")
    parser.add_argument("--quick", action="store_true", help="diagnostic: 5+2 simulated minutes")
    parser.add_argument("--measure-minutes", type=int, default=10,
                        help="measurement duration after the standard 20-minute warm-up")
    parser.add_argument("--require-target", action="store_true", help="fail if a scenario misses its requested rate")
    parser.add_argument("--accuracy", action="store_true", help="check the five-percent production tolerance")
    args = parser.parse_args()
    if args.planet and (args.original or args.baseline or args.package):
        parser.error("--planet uses working sources")
    if not 1 <= args.measure_minutes <= 60 or (args.quick and args.measure_minutes != 10):
        parser.error("--measure-minutes must be 1–60 and cannot be used with --quick")
    if args.staged_classic and (args.mode != "classic" or args.original):
        parser.error("--staged-classic requires --mode classic with Aether Architect")

    source = SOURCE.with_name(f"aether-architect-autoprint_{args.baseline}") if args.baseline else SOURCE
    name, version = (("autoprint-fixed", "0.2.2") if args.original
                     else source.name.rsplit("_", 1))
    duration = "quick" if args.quick else f"{args.measure_minutes}min" if args.measure_minutes != 10 else None
    suffix = "-".join(filter(None, [version, *(args.case or []), args.mode,
                                    "staged" if args.staged_classic else None, duration,
                                    "package" if args.package else None]))
    profile = f"aa-planet-{args.planet}-{uuid4().hex[:8]}" if args.planet else f"aa-acceptance-{VERSION}-{suffix}"
    work, mods = fresh_profile(profile)
    package = DIST / f"{source.name}.zip" if args.baseline or args.package else None

    if args.original:
        metadata = json.loads((SOURCE / "UPSTREAM.json").read_text(encoding="utf8"))
        check(sha(VENDOR) == metadata["sha256"], "vendored AutoPrint zip hash changed")
        shutil.copy2(VENDOR, mods / VENDOR.name)
    elif package:
        check(package.is_file(), f"missing comparison or install ZIP: {package.name}")
        package = shutil.copy2(package, mods / package.name)
    else:
        shutil.copytree(source, mods / source.name)

    test = TEST.read_text(encoding="utf8").replace("__MOD__", "__" + name + "__")
    if args.planet:
        test = test.replace("local planet_name=nil", f'local planet_name="{args.planet}"')
    if args.staged_classic:
        test = test.replace("local staged_classic=false", "local staged_classic=true")
    if args.accuracy:
        test = test.replace("local accuracy=false", "local accuracy=true")
    warmup, window = (18000, 7200) if args.quick else (72000, args.measure_minutes * 3600)
    test = test.replace("72000,36000", f"{warmup},{window}")
    if args.case:
        cases = " or ".join(f's[1]=="{case}"' for case in args.case)
        selector = (("for _,s in ipairs(additional_cases)do specs[#specs+1]=s end\n" if not args.planet else "") +
                    f'local selected={{}};for _,s in ipairs(specs)do if {cases} '
                    'then selected[#selected+1]=s end end;assert(#selected>0,"no cases for this surface");specs=selected\nlocal report=')
        test = test.replace("local report=", selector, 1)
    if args.mode:
        test = test.replace("#specs*2", "#specs").replace(
            "specs[math.floor((index-1)/2)+1]", "specs[index]").replace(
            'index%2==1 and "classic"or "compact"', f'"{args.mode}"')

    # The benchmark stops when the report is ready. Leave enough ticks for
    # each requested warm-up and measurement, including long matrix runs.
    runs = len(args.case or CASES) * (1 if args.mode else 2)
    ticks = max(1_500_000, (warmup + window + 10_000) * runs)
    report, engine_log, seconds, save_unchanged = run_harness(
        args.factorio, work, mods,
        mod_name=name,
        harness_name="supply-tests",
        harness_title="Isolated external supply checks",
        harness_dependency=f"{name} = {version}",
        test_source=test, report_name=REPORT, ticks=ticks)
    report["wall_seconds"] = round(seconds, 2)
    report["source_save_unchanged"] = save_unchanged
    for row in report.get("scenarios", []):
        if row.get("blueprint_export_import"):
            row["blueprint_sha256"] = sha(work / "userdata/script-output" / f"{row['name']}.txt")
        timings = [float(ms) for scenario, ms in re.findall(
            r"NEXT_SLICE ([\w-]+) [^ ]+ Duration: ([\d.]+)ms", engine_log)
            if scenario == row["name"]]
        if timings:
            row["timing"] = {"slices": len(timings), "total_ms": sum(timings),
                             "maximum_ms": max(timings)}
        wait = re.search(r"NEXT_WAIT " + re.escape(row["name"]) + r" Duration: ([\d.]+)ms", engine_log)
        if wait and timings:
            row["timing"]["wait_ms"] = float(wait[1])
    if not args.original:
        if package:
            report["package_sha256"] = sha(package)
            with zipfile.ZipFile(package) as archive:
                report["tested_sha256"] = {key.split("/", 1)[1]: sha_bytes(archive.read(key))
                                           for key in archive.namelist() if not key.endswith("/")}
        else:
            tested = mods / source.name
            report["tested_sha256"] = {path.relative_to(tested).as_posix(): sha(path)
                                       for path in tested.rglob("*") if path.is_file()}
        source_lua = {path.relative_to(source).as_posix(): sha(path) for path in source.rglob("*.lua")}
        tested_lua = {name: digest for name, digest in report["tested_sha256"].items()
                      if name.endswith(".lua")}
        report["source_matches_tested_lua"] = bool(source_lua) and source_lua == tested_lua

    print(report.get("status"), report.get("error"), "seconds:", round(seconds, 2))
    for row in report.get("scenarios", []):
        print({key: row.get(key) for key in
               ("name", "area", "objects", "supply_points", "fluid_supply_points",
                "delivered_per_minute", "error", "ok")})
    check(report.get("status") in ("passed", "failed"), report.get("error", "incomplete run"))

    evidence = work if args.planet else EVIDENCE
    evidence.mkdir(parents=True, exist_ok=True)
    output = evidence / (REPORT if args.planet else f"{suffix}.json")
    output.write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf8")
    if args.planet:
        print(output)
    if not args.original and not package:
        check(report["source_matches_tested_lua"], "working Lua sources changed during the game run")
    if args.require_target:
        check(report["status"] == "passed", "one or more production targets were missed")


if __name__ == "__main__":
    run(main)
