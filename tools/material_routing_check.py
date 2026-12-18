"""Check independently tagged co-product ports on reimported factories."""

import argparse
import json
from pathlib import Path
import zipfile

from common import MOD, PACKAGE, ROOT, VERSION, check, sha, sha_bytes
from factorio import add_factorio_option, fresh_profile, run_harness


ORIGINAL_CASES = ("item-full", "item-partial", "oil", "oil-variant")
NETWORK_CASES = ("branches", "branches-partial", "branches-renamed", "branches-excess",
                 "branches-capacity", "recipe-replay", "recipe-forced", "recipe-intermediate")
LIQUID_CASES = ("fluid-many", "fluid-many-rotated", "fluid-many-excess")
CASES = ORIGINAL_CASES + NETWORK_CASES + LIQUID_CASES
REPORT = "material-ports.json"


def main():
    p = argparse.ArgumentParser(description=__doc__)
    add_factorio_option(p)
    p.add_argument("--fixture-data", type=Path)
    p.add_argument("--package", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--case", action="append", choices=CASES, required=True)
    p.add_argument("--mode", choices=("classic", "compact"))
    p.add_argument("--warmup", type=int, default=20, choices=range(1, 61), metavar="1-60")
    p.add_argument("--measure", type=int, default=10, choices=range(1, 61), metavar="1-60")
    p.add_argument("--guard", type=int, default=130)
    args = p.parse_args()
    if args.out.exists() or not args.out.parent.is_dir():
        p.error("--out must identify a new file under an existing evidence directory")
    if args.package.name != f"{PACKAGE}.zip" or not args.package.is_file():
        p.error(f"--package must be a curated {PACKAGE}.zip")
    if any(c in ORIGINAL_CASES for c in args.case):
        check(args.fixture_data is not None and args.fixture_data.is_file(), "missing vetted data-stage fixture")
    work, mods = fresh_profile("material-ports")
    package = mods / args.package.name
    package.write_bytes(args.package.read_bytes())
    data_mod = "aether-test-material-data"
    data = mods / f"{data_mod}_0.1.0"
    data.mkdir()
    (data / "info.json").write_text(json.dumps({"name": data_mod, "version": "0.1.0",
        "title": "Co-product measurements: recipe data", "factorio_version": "2.1",
        "author": "Aether", "dependencies": ["base"]}), encoding="ascii")
    fixture = args.fixture_data.read_bytes() if args.fixture_data else b""
    equivalent = (ROOT / "tests/game/material_ports_data.lua").read_bytes() if "oil-variant" in args.case else b""
    network = (ROOT / "tests/game/material_network_data.lua").read_bytes() if any(
        c in NETWORK_CASES for c in args.case) else b""
    liquids = (ROOT / "tests/game/material_liquids_data.lua").read_bytes() if any(
        c in LIQUID_CASES for c in args.case) else b""
    data_bytes = b"\n".join(part.rstrip(b"\r\n") for part in (fixture, equivalent, network, liquids)) + b"\n"
    (data / "data.lua").write_bytes(data_bytes)
    path = ROOT / "tests/game/material_ports.lua"
    modes = [args.mode] if args.mode else ["classic", "compact"]
    script = path.read_text(encoding="utf8")
    replacements = {"__WARMUP__": str(args.warmup * 3600), "__WINDOW__": str(args.measure * 3600),
        "__CASES__": '{' + ','.join(map(json.dumps, args.case)) + '}',
        "__MODES__": '{' + ','.join(map(json.dumps, modes)) + '}'}
    for key, value in replacements.items():
        script = script.replace(key, value)
    with zipfile.ZipFile(package) as z:
        members = {n: sha_bytes(z.read(n)) for n in z.namelist() if not n.endswith("/")}
    report, _, seconds, unchanged = run_harness(
        args.factorio, work, mods, harness_name="material-ports-test", harness_title="Reimported co-product routes",
        harness_dependency=f"{MOD} = {VERSION}", test_source=script, report_name=REPORT,
        ticks=max(1_500_000, len(args.case)*len(modes)*((args.warmup+args.measure)*3600+10_000)),
        timeout=args.guard, space_age=False, extra_mods=(data_mod,))
    report.update(profile=str(work), engine_log_sha256=sha(work / "engine.log"), wall_seconds=seconds,
        source_save_unchanged=unchanged, harness_sha256=sha(path), effective_harness_sha256=sha_bytes(script.encode()),
        fixture_data_sha256=sha(args.fixture_data) if args.fixture_data else None,
        fixture_combined_sha256=sha_bytes(data_bytes), fixture_network_sha256=sha_bytes(network) if network else None,
        fixture_liquids_sha256=sha_bytes(liquids) if liquids else None,
        fixture_equivalent_sha256=sha_bytes(equivalent) if equivalent else None,
        package_sha256=sha(package), package_members=members)
    for row in report.get("scenarios", []):
        bp = work / "userdata/script-output" / (row["name"] + ".txt")
        if bp.is_file():
            row["blueprint_sha256"] = sha(bp)
        print(row["name"], row.get("ok"), row.get("actual"))
    with args.out.open("x", encoding="utf8") as file:
        json.dump(report, file, indent=2)
    print("receipt", args.out, "profile", work, "elapsed", seconds)
    check(unchanged and report.get("status") == "passed", report.get("error") or "physical acceptance failed")


if __name__ == "__main__":
    main()
