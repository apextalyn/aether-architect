"""Build and verify the reproducible 0.5.0 install and development ZIPs."""
import argparse
import json
import struct
import zipfile

from build_044 import DEV_FILES, VENDOR_PREFIX, check_dev, check_install, write_zip
from common import (DEV, DIST, EVIDENCE, INSTALL, MOD, ROOT, SOURCE, VERSION, VENDOR,
                    check, check_locales, require, run, sha, sha_bytes)

BASELINE = DIST / f"{MOD}_0.4.9.zip"
BASELINE_REFERENCE = DIST / "0.4.9/reference.json"
REFERENCE = EVIDENCE / "reference.json"
ARTWORK = (
    ("AA-logo.png", "thumbnail.png", 144),
    ("AA-shortcut.png", "graphics/shortcut.png", 64),
    ("AA-shortcut-small.png", "graphics/shortcut-small.png", 32),
)
CHANGED = (
    "info.json", "changelog.txt", "README.md", "README_AETHER_RU.md", "control.lua",
    "locale/en/strings.cfg", "locale/ru/strings.cfg",
    *(f"scripts/{name}.lua" for name in (
        "anatomy", "compact", "gui", "heat", "jobs", "layout", "pipeline", "piper",
        "protos", "rate", "router", "solver", "supply", "verify",
    )),
)
HISTORICAL_REPORT_FILES = (
    "0.4.6/0.4.5-chemical-capacity-classic.json",
    "0.4.6/0.4.6-chemical-capacity-classic-staged-package.json",
    "0.4.6/0.4.6-chemical-capacity-compact-16min-package.json",
    "0.4.6/routing-investigation.json",
    "0.4.7/upgrade-046.json",
    "0.4.7/stability-check.json",
    "0.4.7/supply-geometry.json",
    "0.4.7/supply-gui.json",
    "0.4.7/luals.json",
    "0.4.7/manifest.json",
    "0.4.7/0.4.7-chemical100-classic-16min-package.json",
    "0.4.7/0.4.7-chemical100-compact-16min-package.json",
    "0.4.7/0.4.7-chemical-capacity-classic-staged-package.json",
    "0.4.7/0.4.7-chemical-capacity-compact-16min-package.json",
)


def check_artwork(files):
    for asset, name, size in ARTWORK:
        header = struct.pack(">8sI4sII", b"\x89PNG\r\n\x1a\n", 13, b"IHDR", size, size)
        approved = require(ROOT / "assets" / asset).read_bytes()
        check(approved.startswith(header + b"\x08\x06"), f"{asset} must be a {size}×{size} RGBA PNG")
        check(files.get(name) == approved, f"{name} differs from assets/{asset}")


def files_under(folder):
    return [path for path in sorted(require(folder).rglob("*"))
            if path.is_file() and "__pycache__" not in path.parts and path.suffix != ".pyc"]


def check_origin(files, *, working=False):
    metadata = json.loads(files["UPSTREAM.json"])
    check(sha(VENDOR) == metadata["sha256"], "vendored AutoPrint zip hash changed")
    with zipfile.ZipFile(VENDOR) as archive:
        licence = archive.read(VENDOR_PREFIX + "LICENSE")
        check(licence == files["LICENSE"] and
              licence == require(ROOT / "vendor/LICENSE-autoprint-fixed-0.2.2.txt").read_bytes(),
              "LICENSE changed")

    if working:
        return

    reference = json.loads(require(BASELINE_REFERENCE).read_bytes())
    check(sha(BASELINE) == reference["sha256"], "0.4.9 comparison ZIP changed")
    prefix = BASELINE.stem + "/"
    with zipfile.ZipFile(BASELINE) as archive:
        previous = {name.removeprefix(prefix): sha_bytes(archive.read(name))
                    for name in archive.namelist() if not name.endswith("/")}
    check(previous == reference["files"], "0.4.9 comparison payload changed")
    current = {name: sha_bytes(data) for name, data in files.items()}
    for name in previous.keys() | current.keys():
        if name not in CHANGED:
            check(current.get(name) == previous.get(name),
                  f"{name} differs from 0.4.9 outside the release scope")
    return current


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--refresh-reference", action="store_true")
    mode.add_argument("--working", action="store_true",
                      help="build a working install ZIP under .runtime/working without updating release files")
    args = parser.parse_args()
    files = {path.relative_to(SOURCE).as_posix(): path.read_bytes() for path in files_under(SOURCE)}
    check_artwork(files)
    locales = check_locales(SOURCE)
    hashes = check_origin(files, working=args.working)
    if args.working:
        install = ROOT / ".runtime" / "working" / INSTALL.name
        write_zip(install, files, SOURCE.name + "/", compression=zipfile.ZIP_STORED)
        check_install(files, install=install, source=SOURCE, version=VERSION)
        print(install, sha(install))
        return
    if not args.refresh_reference:
        reference = json.loads(require(REFERENCE).read_bytes())
        check(reference["files"] == hashes, "source changed since reference.json (use --refresh-reference)")

    write_zip(INSTALL, files, SOURCE.name + "/", compression=zipfile.ZIP_STORED)
    check_install(files, install=INSTALL, source=SOURCE, version=VERSION)
    release = {"package": INSTALL.name, "sha256": sha(INSTALL), "files": hashes,
               "baseline_049_sha256": sha(BASELINE), "upstream_sha256": sha(VENDOR),
               "changed": list(CHANGED)}
    if args.refresh_reference:
        EVIDENCE.mkdir(parents=True, exist_ok=True)
        REFERENCE.write_text(json.dumps(release, indent=2) + "\n", encoding="utf8", newline="\n")
    else:
        check(release == reference, "install ZIP differs from reference")

    evidence = [REFERENCE]
    paths = [ROOT / name for name in DEV_FILES if not name.startswith("dist/")]
    paths += [ROOT / name for name in (".gitattributes", "AGENTS.md", "README.md", "tools/build_050.py")]
    paths += [BASELINE, INSTALL, *(DIST / f"{MOD}_{version}.zip"
                                  for version in ("0.4.4", "0.4.5", "0.4.7", "0.4.8"))]
    paths += [ROOT / "assets" / asset for asset, _, _ in ARTWORK]
    paths += [BASELINE_REFERENCE, *sorted(BASELINE_REFERENCE.parent.glob("*-acceptance.json"))]
    paths += files_under(DIST / "0.4.8")
    paths += [DIST / name for name in HISTORICAL_REPORT_FILES]
    paths += files_under(SOURCE) + files_under(ROOT / "docs") + evidence
    dev_files = {require(path).relative_to(ROOT).as_posix(): path.read_bytes() for path in paths}
    dev_root = DEV.stem + "/"
    write_zip(DEV, dev_files, dev_root, compression=zipfile.ZIP_STORED)
    dev_count = check_dev(dev_files, dev=DEV, root=dev_root, required=dev_files)

    manifest = {
        "version": VERSION,
        "install_zip": {"name": INSTALL.name, "sha256": release["sha256"], "files": hashes},
        "dev_zip": {"name": DEV.name, "sha256": sha(DEV), "files": dev_count},
        "baseline_049_sha256": release["baseline_049_sha256"],
        "upstream_sha256": release["upstream_sha256"], "changed": list(CHANGED),
        "locales": locales, "evidence": {path.name: sha(path) for path in evidence},
        "build": "python tools/build_050.py",
    }
    (EVIDENCE / "manifest.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf8", newline="\n")
    print(INSTALL, release["sha256"])
    print(DEV, manifest["dev_zip"]["sha256"])


if __name__ == "__main__":
    run(main)
