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

    rows = report.get("checks", [])
    passed = sum(bool(row.get("ok")) for row in rows)
    print(f"Stability: {report.get('status')} · {passed}/{len(rows)} · {seconds:.2f} s")
    for row in rows:
        if not row.get("ok"):
            print("FAIL", row.get("name"), row.get("detail") or "")
    check(report.get("status") == "passed",
          f"stability checks failed; report: {display(work / 'userdata/script-output' / REPORT)}")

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
        output = EVIDENCE / "stability-acceptance.json"
        output.write_text(json.dumps(evidence, indent=2, ensure_ascii=False), encoding="utf8")
    else:
        output = work / "userdata/script-output" / REPORT
    print(f"Report: {display(output)}")


if __name__ == "__main__":
    run(main)
