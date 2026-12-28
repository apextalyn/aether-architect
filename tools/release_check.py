"""Build a frozen release twice and prepare the verified ZIP and GitHub notes."""
import argparse
import io
import json
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
import tempfile
import zipfile

from common import MOD, ROOT, VERSION, check, require, run, sha, sha_bytes

MOD_TREE = f"src/{MOD}/"


def frozen_files(root, manifest, expected_sha):
    document = require(manifest).read_bytes()
    check(sha_bytes(document) == expected_sha, "source manifest SHA-256 differs from the expected hash")
    rows = json.loads(document.decode("utf-8"))["tree"]
    paths, files = set(), {}
    for entry in rows:
        path = entry["path"]
        rel = PurePosixPath(path)
        key = path.casefold()
        check(path != "." and not rel.is_absolute() and rel.as_posix() == path
              and "\\" not in path and ":" not in path
              and not {"..", ".git", ".runtime", "dist", "__pycache__"}.intersection(rel.parts)
              and key not in paths, f"invalid frozen path: {path}")
        paths.add(key)
        check(entry["mode"] == "100644", f"unsupported frozen file mode: {path}")
        local = root / path
        check(local.resolve().is_relative_to(root) and local.is_file() and not local.is_symlink(),
              f"frozen path missing or outside source: {path}")
        data = local.read_bytes()
        check(len(data) == entry["bytes"] and sha_bytes(data) == entry["sha256"],
              f"frozen input differs: {path}")
        files[path] = data
    check("tools/build.py" in files, "frozen build script is missing")
    return files


def release_notes(changelog, version):
    """Convert the newest Factorio entry to Markdown without changing its wording."""
    lines = changelog.splitlines()
    separator = "-" * 99
    header = f"Version: {version}"
    check(lines[:2] == [separator, header] and lines.count(header) == 1,
          f"expected one leading changelog entry for {version}")
    check(len(lines) > 2 and re.fullmatch(r"Date: \d{4}-\d\d-\d\d", lines[2]),
          f"missing release date for {version}")
    sections = {name: [] for name in ("Changes", "Bugfixes", "Compatibility", "Known limitations")}
    current = None
    has_item = False
    for line in lines[3:]:
        if line == separator:
            break
        if not line:
            continue
        if re.fullmatch(r"  \S.*:", line):
            check(current is None or has_item, f"empty changelog category before {line.strip()}")
            name = line[2:-1]
            if name in ("Major Features", "Features", "Minor Features", "Improvements", "Optimizations"):
                name = "Changes"
            current = sections.get(name)
            check(current is not None, f"unsupported changelog category: {name}")
            has_item = False
        else:
            continuation = has_item and line.startswith("      ")
            check(current is not None and (line.startswith("    - ") or continuation) and line[6:].strip(),
                  f"invalid changelog line for {version}: {line!r}")
            current.append(line[4:])
            has_item = True
    check(has_item, f"empty changelog entry or category for {version}")
    return "\n\n".join(f"### {name}\n\n" + "\n".join(items)
                       for name, items in sections.items() if items)


def build(project, pkg, files):
    for name, data in files.items():
        path = project / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    result = subprocess.run([sys.executable, "-B", "tools/build.py"], cwd=project,
                            capture_output=True, encoding="utf-8", errors="replace", timeout=60)
    check(result.returncode == 0, f"build failed: {result.stderr.strip()}")
    dist = project / "dist" / MOD / VERSION
    return tuple(require(dist / name).read_bytes()
                 for name in (f"{pkg}.zip", f"{pkg}-dev.zip", "manifest.json"))


def verify_install(archive, manifest, pkg, files):
    expected = {name.removeprefix(MOD_TREE): sha_bytes(data)
                for name, data in files.items() if name.startswith(MOD_TREE)}
    receipt = manifest["install_zip"]
    check(manifest["version"] == VERSION and manifest["mod"] == MOD
          and receipt["name"] == f"{pkg}.zip" and receipt["files"] == expected
          and receipt["sha256"] == sha_bytes(archive), "install manifest differs")
    with zipfile.ZipFile(io.BytesIO(archive)) as zip_file:
        entries = zip_file.infolist()
        check([entry.filename for entry in entries] == [f"{pkg}/{name}" for name in sorted(expected)],
              "install ZIP names, order or members differ from frozen source")
        for entry in entries:
            name = entry.filename.removeprefix(pkg + "/")
            check(entry.date_time == (1980, 1, 1, 0, 0, 0) and entry.create_system == 3
                  and entry.external_attr >> 16 == 0o100644 and entry.compress_type == zipfile.ZIP_STORED
                  and sha_bytes(zip_file.read(entry)) == expected[name],
                  f"install ZIP bytes or metadata differ: {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, required=True, help="frozen source tree manifest")
    parser.add_argument("--manifest-sha256", required=True, help="expected manifest SHA-256")
    parser.add_argument("--version", required=True, help="expected version already in the frozen source")
    parser.add_argument("--out", type=Path, required=True, help="new directory outside the source tree")
    args = parser.parse_args()
    check(re.fullmatch(r"[0-9]+[.][0-9]+[.][0-9]+", args.version) and args.version == VERSION,
          "requested version differs from info.json")
    out = args.out.resolve()
    check(not out.is_relative_to(ROOT) and not out.exists() and out.parent.is_dir(),
          "use a new output directory outside the source tree")
    pkg = f"{MOD}_{VERSION}"
    files = frozen_files(ROOT, args.manifest, args.manifest_sha256)
    info = json.loads(files[MOD_TREE + "info.json"].decode("utf-8"))
    check((info["name"], info["version"]) == (MOD, VERSION), "frozen mod identity differs")
    notes = release_notes(files[MOD_TREE + "changelog.txt"].decode("utf-8-sig"), VERSION)
    readme = files[MOD_TREE + "README.md"].decode("utf-8").replace("\r\n", "\n")
    for heading in ("Install", "Remote builds", "License and credits"):
        check(f"\n## {heading}\n" in readme, f"missing player guide section: {heading}")
    warning = readme.partition("\n## Remote builds\n")[2].strip().partition("\n\n")[0]
    check(warning.startswith("> **Remote builds**"), "missing remote build warning in the player guide")
    check("? space-age" in info["dependencies"], "expected optional Space Age support in info.json")
    guide = f"{info['homepage']}/blob/v{VERSION}/{MOD_TREE}README.md"
    notes += (f"\n\n{warning}\n\n**Requirements** — Factorio {info['factorio_version']}. Space Age is optional.\n\n"
              "The mod ZIP is ready for Factorio. GitHub's source archives contain the full project.\n\n"
              f"[Install and update]({guide}#install) · [Remote build safety]({guide}#remote-builds) · "
              f"[Mod Portal](https://mods.factorio.com/mod/{MOD}) · [Credits]({guide}#license-and-credits)\n")
    with tempfile.TemporaryDirectory(prefix="aa-release-") as temp:
        a = build(Path(temp) / "first", pkg, files)
        b = build(Path(temp) / "second", pkg, files)
        check(a == b, "the two isolated builds produced different bytes")
    archive, dev, raw_manifest = a
    manifest = json.loads(raw_manifest)
    verify_install(archive, manifest, pkg, files)
    check(manifest["dev_zip"]["sha256"] == sha_bytes(dev), "development ZIP manifest differs")
    check(frozen_files(ROOT, args.manifest, args.manifest_sha256) == files,
          "frozen inputs changed during the release build")
    result = {
        "source_manifest_sha256": args.manifest_sha256,
        "source_path_count": len(files),
        "version": VERSION,
        "python": sys.version.split()[0],
        "builds": {name: {"install_sha256": sha_bytes(built[0]), "dev_sha256": sha_bytes(built[1])}
                   for name, built in (("first", a), ("second", b))},
        "install": {"name": f"{pkg}.zip", "bytes": len(archive), "sha256": sha_bytes(archive)},
        "build_manifest_sha256": sha_bytes(raw_manifest),
    }
    out.mkdir()
    install = out / f"{pkg}.zip"
    install.write_bytes(archive)
    check(sha(install) == result["install"]["sha256"], "retained installation ZIP differs")
    (out / "manifest.json").write_bytes(raw_manifest)
    (out / "release-notes.md").write_text(notes, encoding="utf-8", newline="\n")
    (out / "reproducibility.json").write_text(json.dumps(result, indent=2) + "\n",
                                              encoding="utf-8", newline="\n")
    print(f"{install}  {len(archive)} bytes  {sha(install)}")


if __name__ == "__main__":
    try:
        run(main)
    except (OSError, KeyError, ValueError, zipfile.BadZipFile, subprocess.TimeoutExpired) as error:
        sys.exit(f"error: {error}")
