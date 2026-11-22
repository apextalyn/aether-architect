"""Reproducible Aether Architect 0.4.4 build (offline, no Factorio needed).

  python tools/build_044.py                 build install + dev ZIP
  python tools/build_044.py --refresh-reference
                                            rewrite dist/0.4.4/reference.json
                                            from the current sources first

The install ZIP is deterministic: fixed timestamps, sorted entries, one
root folder matching name_version in info.json. The dev ZIP is a compact,
self-contained source/tools/tests/docs archive; it excludes .runtime, data,
archive, .git, caches, old versions and user saves.
"""
import json
import sys
import zipfile

from common import DIST, MOD, ROOT, VENDOR, check, check_locales, run, sha, sha_bytes

VERSION = "0.4.4"
SOURCE = ROOT / "src" / f"{MOD}_{VERSION}"
EVIDENCE = DIST / VERSION
INSTALL = DIST / f"{SOURCE.name}.zip"
DEV = DIST / f"{SOURCE.name}-dev.zip"

DEV_ROOT = f"{INSTALL.stem}-dev/"
VENDOR_PREFIX = "autoprint-fixed_0.2.2/"
REFERENCE = EVIDENCE / "reference.json"
REFERENCE_043 = ROOT / "dist/0.4.3/reference.json"
BASELINE = ROOT / "dist/aether-architect-autoprint_0.4.3.zip"
FIXED_TIME = (2026, 11, 18, 0, 0, 0)

UNCHANGED_VENDOR = ("protos", "anatomy", "metrics", "miner")
CHANGED = ("info.json", "control.lua", "changelog.txt", "README_AETHER_RU.md",
           "locale/en/strings.cfg", "locale/ru/strings.cfg", "scripts/gui.lua",
           "scripts/pipeline.lua", "scripts/supply.lua", "scripts/router.lua",
           "scripts/piper.lua", "scripts/compact.lua")


def source_files():
    return {path.relative_to(SOURCE).as_posix(): path.read_bytes()
            for path in sorted(SOURCE.rglob("*"))
            if path.is_file() and "__pycache__" not in path.parts
            and path.suffix != ".pyc"}


def write_zip(path, files, prefix, *, compression=zipfile.ZIP_DEFLATED):
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w", compression, compresslevel=9) as archive:
        for relative in sorted(files):
            info = zipfile.ZipInfo(prefix + relative, FIXED_TIME)
            info.compress_type = compression
            info.create_system = 3
            info.external_attr = 0o644 << 16
            archive.writestr(info, files[relative])


def check_upstream():
    metadata = json.loads((SOURCE / "UPSTREAM.json").read_text(encoding="utf8"))
    check(sha(VENDOR) == metadata["sha256"], "vendored AutoPrint zip hash changed")
    with zipfile.ZipFile(VENDOR) as archive:
        check(archive.testzip() is None, "vendored AutoPrint zip is corrupt")
        licence = archive.read(VENDOR_PREFIX + "LICENSE")
        check(licence == (SOURCE / "LICENSE").read_bytes(), "LICENSE changed")
        check(licence == (ROOT / "vendor/LICENSE-autoprint-fixed-0.2.2.txt").read_bytes(),
              "vendored LICENSE copy changed")
        for module in UNCHANGED_VENDOR:
            relative = f"scripts/{module}.lua"
            check((SOURCE / relative).read_bytes() == archive.read(VENDOR_PREFIX + relative),
                  f"{relative} differs from AutoPrint Fixed 0.2.2")

    reference = json.loads(REFERENCE_043.read_text(encoding="utf8"))
    with zipfile.ZipFile(BASELINE) as archive:
        prefix = BASELINE.stem + "/"
        baseline_files = {n[len(prefix):]: sha_bytes(archive.read(n))
                          for n in archive.namelist() if n.startswith(prefix) and not n.endswith("/")}
        check(baseline_files == reference["files"], "0.4.3 comparison payload changed")
    current = {path: sha_bytes(data) for path, data in source_files().items()}
    previous = reference["files"]
    for relative in current.keys() | previous.keys():
        if relative not in CHANGED:
            check(current.get(relative) == previous.get(relative),
                  f"{relative} differs from 0.4.3 outside the release scope")


def check_install(files, *, install=INSTALL, source=SOURCE, version=VERSION):
    with zipfile.ZipFile(install) as archive:
        check(archive.testzip() is None, "install ZIP CRC failure")
        names = archive.namelist()
        check(len(names) == len(set(names)), "duplicate ZIP entries")
        root = source.name + "/"
        check(all(name.startswith(root) for name in names), "extra top-level entry")
        relative = [name[len(root):] for name in names]
        for name in relative:
            check(name and "\\" not in name and not name.startswith("/"),
                  f"bad entry path: {name!r}")
            check(".." not in name.split("/"), f"bad entry path: {name!r}")
            check(not name.endswith((".zip", ".pyc")), f"unexpected file: {name}")
            check("__pycache__" not in name, f"cache in ZIP: {name}")
        info = json.loads(archive.read(root + "info.json"))
        check(info["name"] + "_" + info["version"] == source.name, "folder/version mismatch")
        check(info["version"] == version, f"version is {info['version']}, expected {version}")
        check(info["factorio_version"] == "2.1", "factorio_version must be 2.1")
        check(info["dependencies"] and "base" in info["dependencies"][0],
              "base dependency missing")
        check("control.lua" in relative, "control.lua missing")
        packaged = {name[len(root):]: sha_bytes(archive.read(name)) for name in names}
        check(packaged == {name: sha_bytes(data) for name, data in files.items()},
              "install ZIP content differs from src/")
        return packaged


DEV_FILES = (
    ".gitignore", "README_RU.md", "HISTORY_RU.md",
    "tools/common.py", "tools/factorio.py", "tools/build_043.py", "tools/build_044.py",
    "tools/stability_check.py", "tools/supply_check.py",
    "tools/supply_regression_043.py",
    "tests/check_locales.py", "tests/test_tools.py", "tests/README_RU.md",
    "tests/game/external_supply.lua", "tests/game/stability.lua",
    "tests/game/supply_regression_043.lua",
    "vendor/autoprint-fixed_0.2.2.zip",
    "vendor/LICENSE-autoprint-fixed-0.2.2.txt",
    "vendor/README_RU.md",
    "dist/aether-architect-autoprint_0.4.3.zip",
    "dist/0.4.3/reference.json",
)


def dev_files():
    paths = [*DEV_FILES, f"dist/{INSTALL.name}"]
    for folder in (f"src/{SOURCE.name}", "docs", f"dist/{VERSION}"):
        for path in sorted((ROOT / folder).rglob("*")):
            if path.is_file() and "__pycache__" not in path.parts and path.suffix != ".pyc":
                if path.name == "manifest.json" and folder == f"dist/{VERSION}":
                    continue  # full-project artifact; it carries the dev ZIP hash
                paths.append(path.relative_to(ROOT).as_posix())
    files = {}
    for relative in paths:
        path = ROOT / relative
        check(path.exists(), f"missing for dev ZIP: {relative}")
        files[relative] = path.read_bytes()
    return files


def check_dev(files, *, dev=DEV, root=DEV_ROOT, required=(*DEV_FILES, f"dist/{INSTALL.name}")):
    with zipfile.ZipFile(dev) as archive:
        check(archive.testzip() is None, "dev ZIP CRC failure")
        names = archive.namelist()
        check(len(names) == len(set(names)), "duplicate dev ZIP entries")
        check(all(name.startswith(root) for name in names), "extra top-level entry")
        relative = [name[len(root):] for name in names]
        for name in relative:
            check(name and "\\" not in name and not name.startswith("/"),
                  f"bad dev entry path: {name!r}")
            check(".." not in name.split("/"), f"bad dev entry path: {name!r}")
            check(not name.startswith((".runtime/", "data/", "archive/", ".git/")),
                  f"excluded folder in dev ZIP: {name}")
            check(not name.endswith(".pyc") and "__pycache__" not in name,
                  f"cache in dev ZIP: {name}")
        for name in required:
            check(name in relative, f"missing in dev ZIP: {name}")
        packaged = {name[len(root):]: sha_bytes(archive.read(name)) for name in names}
        check(packaged == {name: sha_bytes(data) for name, data in files.items()},
              "dev ZIP content differs from the tree")
        return len(relative)


def refresh_reference(packaged):
    reference = {
        "package": INSTALL.name,
        "sha256": sha(INSTALL),
        "files": packaged,
        "upstream_sha256": sha(VENDOR),
        "unchanged_vendor": list(UNCHANGED_VENDOR),
        "changed": list(CHANGED),
        "baseline_043_sha256": sha(BASELINE),
    }
    REFERENCE.write_text(json.dumps(reference, indent=2), encoding="utf8")
    return reference


def manifest(packaged, dev_count, locales):
    return {
        "version": VERSION,
        "install_zip": {"name": INSTALL.name, "sha256": sha(INSTALL), "files": packaged},
        "dev_zip": {"name": DEV.name, "sha256": sha(DEV), "files": dev_count},
        "upstream_sha256": sha(VENDOR),
        "unchanged_vendor": list(UNCHANGED_VENDOR),
        "changed": list(CHANGED),
        "locales": locales,
        "evidence": {path.name: sha(path) for path in sorted(EVIDENCE.glob("*"))
                     if path.is_file() and path.name != "manifest.json"},
        "build": "python tools/build_044.py",
    }


def main():
    refresh = "--refresh-reference" in sys.argv
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    locales = check_locales(SOURCE)
    check_upstream()

    files = source_files()
    write_zip(INSTALL, files, SOURCE.name + "/")
    packaged = check_install(files)

    if refresh or not REFERENCE.exists():
        refresh_reference(packaged)
    else:
        reference = json.loads(REFERENCE.read_text(encoding="utf8"))
        check(reference["files"] == packaged,
              "source changed since reference.json (use --refresh-reference)")
        check(reference["sha256"] == sha(INSTALL), "install ZIP differs from reference")

    dev = dev_files()
    write_zip(DEV, dev, DEV_ROOT)
    dev_count = check_dev(dev)

    (EVIDENCE / "manifest.json").write_text(
        json.dumps(manifest(packaged, dev_count, locales), indent=2), encoding="utf8")
    print(INSTALL)
    print(sha(INSTALL))
    print(DEV)
    print(sha(DEV))


if __name__ == "__main__":
    run(main)
