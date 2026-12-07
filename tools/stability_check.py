"""Targeted in-game checks in an isolated test profile.

Not part of the offline build. Needs Factorio 2.1.24+ with Space Age. Checks
the module load, the shared 2000-machine limit, a staged classic job, compact
job cancellation and a staged-build initialization failure. With --package it
loads the built install ZIP instead of the source tree.
"""
import argparse
import json

from common import EVIDENCE, INSTALL, MOD, ROOT, VERSION, check, display, run, sha
from factorio import add_factorio_option, find_executable, fresh_profile, install_mod, run_harness

TEST = ROOT / "tests/game/stability.lua"
REPORT = "stability.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    add_factorio_option(parser)
    parser.add_argument("--package", action="store_true",
                        help="test the built install ZIP instead of the source directory")
    args = parser.parse_args()

    find_executable(args.factorio)
    work, mods = fresh_profile("stability")
    install_mod(mods, args.package)
    test = TEST.read_text(encoding="utf8").replace("__MOD__", f"__{MOD}__")
    report, _, seconds, unchanged = run_harness(
        args.factorio, work, mods,
        harness_name="stability-tests",
        harness_title="Aether Architect stability checks",
        harness_dependency=f"{MOD} = {VERSION}",
        test_source=test, report_name=REPORT, ticks=200000, timeout=600)

    print(report.get("status"))
    for row in report.get("checks", []):
        print("ok  " if row.get("ok") else "FAIL", row.get("name"), row.get("detail") or "")
    print("seconds:", round(seconds, 2))
    check(report.get("status") == "passed", json.dumps(report, indent=2))

    check(unchanged, "disposable save was modified")
    if args.package:
        EVIDENCE.mkdir(parents=True, exist_ok=True)
        evidence = {
            "package": INSTALL.name,
            "package_sha256": sha(INSTALL),
            "factorio": report.get("factorio"),
            "mod_version": report.get("mod_version"),
            "status": report.get("status"),
            "source_save_unchanged": unchanged,
            "profile": display(work),
            "checks": report.get("checks"),
        }
        (EVIDENCE / "stability-acceptance.json").write_text(
            json.dumps(evidence, indent=2, ensure_ascii=False), encoding="utf8")


if __name__ == "__main__":
    run(main)
