"""Check production planning, material rates and a small blueprint with real Factorio prototypes."""
import argparse
import json

from common import MOD, ROOT, VERSION, check, display, run
from factorio import add_factorio_option, fresh_profile, install_mod, run_harness


FIXTURES = ROOT / "tests" / "game"
REPORT = "solver-material.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_factorio_option(parser)
    args = parser.parse_args()
    work, mods = fresh_profile("solver-material")
    install_mod(mods, False)
    fixture_name = "aether-solver-fixtures"
    fixture = mods / f"{fixture_name}_0.1.0"
    fixture.mkdir()
    (fixture / "info.json").write_text(json.dumps({
        "name": fixture_name, "version": "0.1.0", "title": "Aether Solver fixtures",
        "author": "Aether", "factorio_version": "2.1", "dependencies": ["base"],
    }), encoding="utf-8")
    (fixture / "data.lua").write_bytes((FIXTURES / "solver_material_data.lua").read_bytes())
    test = (FIXTURES / "solver_material.lua").read_text(encoding="utf-8")
    report, _, seconds, unchanged = run_harness(
        args.factorio, work, mods, harness_name="aether-solver-material-tests",
        harness_title="Aether Solver material checks", harness_dependency=f"{MOD} = {VERSION}",
        test_source=test.replace("__MOD__", f"__{MOD}__"), report_name=REPORT,
        ticks=120, timeout=35, space_age=False, extra_mods=(fixture_name,),
    )
    for row in report.get("checks", []):
        status = "PASS" if row.get("ok") else "FAIL"
        print(f"{status} {row['name']}: {row.get('detail') or ''}")
    print(f"Solver ledger: {report.get('status')}, {seconds:.2f} s")
    print(f"Report: {display(work / 'userdata/script-output' / REPORT)}")
    check(unchanged, "disposable save was modified")
    check(report.get("status") == "passed", "Solver material checks failed")


if __name__ == "__main__":
    run(main)
