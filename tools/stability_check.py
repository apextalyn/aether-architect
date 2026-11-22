"""Targeted in-game checks in an isolated test profile.

Not part of the offline build. Needs Factorio 2.1.24+ with Space Age. Checks
the module load, the shared 2000-machine limit, a staged classic job, compact
job cancellation and a staged-build initialization failure. With --package it
loads the built install ZIP instead of the source tree.
"""
import argparse
import json
import shutil

from common import EVIDENCE, INSTALL, ROOT, SOURCE, VERSION, check, run, sha
from factorio import add_factorio_option, find_executable, fresh_profile, run_harness

TEST = ROOT / "tests/game/stability.lua"
REPORT = "stability.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    add_factorio_option(parser)
    parser.add_argument("--package", action="store_true",
                        help="test the built install ZIP instead of the source directory")
    args = parser.parse_args()

    find_executable(args.factorio)
    work, mods = fresh_profile(f"aa-stability-{VERSION}")
    if args.package:
        shutil.copy2(INSTALL, mods / INSTALL.name)
    else:
        shutil.copytree(SOURCE, mods / SOURCE.name)

    test = TEST.read_text(encoding="utf8").replace(
        "__MOD__", "__aether-architect-autoprint__")
    report, _, seconds, _ = run_harness(
        args.factorio, work, mods,
        mod_name="aether-architect-autoprint",
        harness_name="stability-tests",
        harness_title="Aether Architect stability checks",
        harness_dependency=f"aether-architect-autoprint = {VERSION}",
        test_source=test, report_name=REPORT, ticks=200000, timeout=600)

    print(report.get("status"))
    for row in report.get("checks", []):
        print("ok  " if row.get("ok") else "FAIL", row.get("name"), row.get("detail") or "")
    print("seconds:", round(seconds, 2))
    check(report.get("status") == "passed", json.dumps(report, indent=2))

    if args.package:
        evidence = {
            "package": INSTALL.name,
            "package_sha256": sha(INSTALL),
            "factorio": report.get("factorio"),
            "mod_version": report.get("mod_version"),
            "status": report.get("status"),
            "checks": report.get("checks"),
        }
        (EVIDENCE / "stability-acceptance.json").write_text(
            json.dumps(evidence, indent=2, ensure_ascii=False), encoding="utf8")


if __name__ == "__main__":
    run(main)
