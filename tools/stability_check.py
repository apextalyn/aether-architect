"""Check generation, cancellation, and cleanup in an isolated Factorio profile.

Requires Factorio 2.1.24 or later in the 2.1 series and Space Age.
"""
import argparse

from common import INSTALL, MOD, ROOT, VERSION, check, display, run, sha
from factorio import add_factorio_option, add_report_option, find_executable, fresh_profile, install_mod, run_harness, write_report

TEST = ROOT / "tests/game/stability.lua"
REPORT = "stability.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    add_factorio_option(parser)
    add_report_option(parser)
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
    report["source_save_unchanged"] = unchanged
    report["profile"] = display(work)
    if args.package:
        report["package"] = INSTALL.name
        report["package_sha256"] = sha(mods / INSTALL.name)
    output = args.out or work / "stability-acceptance.json"
    write_report(output, report)
    print(f"Report: {display(output)}")
    check(report.get("status") == "passed", f"stability checks failed; report: {display(output)}")
    check(unchanged, "disposable save was modified")


if __name__ == "__main__":
    run(main)
