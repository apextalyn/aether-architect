"""Build reproducible Aether Architect installation and development ZIPs."""
import argparse
import io
import json
from pathlib import Path, PurePosixPath
import struct
import zipfile

from common import (DEV, EVIDENCE, INSTALL, MOD, PACKAGE, ROOT, SOURCE, VERSION,
                    ToolError, check, check_locales, display, require, run, sha_bytes)

ARTWORK = (
    ("thumbnail.png", 144),
    ("graphics/shortcut.png", 64),
    ("graphics/shortcut-small.png", 32),
)
PACKAGE_FILES = "tools/package-files.txt"


def read_package_files():
    names = require(ROOT / PACKAGE_FILES).read_text(encoding="utf-8").splitlines()
    files, seen = {}, set()
    for name in names:
        rel = PurePosixPath(name)
        key = name.casefold()
        check(name not in ("", ".") and name == rel.as_posix() and not rel.is_absolute()
              and "\\" not in name and ":" not in name
              and not {"..", ".git", ".runtime", "dist", "__pycache__"}.intersection(rel.parts)
              and key not in seen, f"invalid package path: {name}")
        path = require(ROOT / name)
        check(path.is_file() and path.resolve() == path, f"package input must be a regular file: {name}")
        files[name] = path.read_bytes()
        seen.add(key)
    check(PACKAGE_FILES in files, "package file list must include itself")
    return files


def archive_bytes(files, prefix=""):
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        for name, data in sorted(files.items()):
            info = zipfile.ZipInfo(prefix + name)
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)
    return buffer.getvalue()


def write_outputs(out, files):
    try:
        # Reserve the whole destination before writing any member of the triplet.
        out.mkdir()
    except FileExistsError as error:
        raise ToolError(f"output already exists: {display(out)}; use --out with a new directory") from error
    except OSError as error:
        raise ToolError(f"cannot create build directory {display(out)}: {error}") from error
    created = []
    try:
        for name, data in files.items():
            path = out / name
            with path.open("xb") as file:
                created.append(path)
                file.write(data)
    except OSError as error:
        # Do not remove the destination if something else has written to it.
        for path in created:
            try:
                path.unlink()
            except OSError:
                pass
        try:
            out.rmdir()
        except OSError:
            pass
        raise ToolError(f"cannot write build outputs in {display(out)}: {error}") from error


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, help="new output directory (default: dist/aether-architect/<version>)")
    args = parser.parse_args()
    output = args.out.expanduser().absolute() if args.out else EVIDENCE
    if args.out:
        check(output.parent.is_dir(), "the parent of --out must already exist")

    dev_files = read_package_files()
    source_prefix = SOURCE.relative_to(ROOT).as_posix() + "/"
    files = {path.removeprefix(source_prefix): data for path, data in dev_files.items()
             if path.startswith(source_prefix)}
    check({"info.json", "data.lua", "control.lua", "LICENSE", "UPSTREAM.json"} <= files.keys(),
          "mod source is missing required files")
    check(json.loads(files["info.json"])["name"] == MOD, "unexpected mod ID")
    for name, size in ARTWORK:
        header = struct.pack(">8sI4sII", b"\x89PNG\r\n\x1a\n", 13, b"IHDR", size, size)
        check(files.get(name, b"").startswith(header + b"\x08\x06"),
              f"{name} must be a {size}×{size} RGBA PNG")
    upstream = json.loads(files["UPSTREAM.json"])
    check(files["LICENSE"] == require(ROOT / "LICENSE").read_bytes(),
          "mod LICENSE differs from the repository LICENSE")
    locales = check_locales(files=files)

    install = archive_bytes(files, PACKAGE + "/")
    dev_files[INSTALL.relative_to(ROOT).as_posix()] = install
    dev = archive_bytes(dev_files, DEV.stem + "/")
    manifest = {
        "mod": MOD,
        "version": VERSION,
        "install_zip": {"name": INSTALL.name, "sha256": sha_bytes(install),
                        "files": {name: sha_bytes(data) for name, data in sorted(files.items())}},
        "dev_zip": {"name": DEV.name, "sha256": sha_bytes(dev), "files": len(dev_files)},
        "upstream_sha256": upstream["sha256"],
        "locales": locales,
    }
    if args.out is None:
        output.parent.mkdir(parents=True, exist_ok=True)
    write_outputs(output, {INSTALL.name: install, DEV.name: dev,
                           "manifest.json": (json.dumps(manifest, indent=2) + "\n").encode("utf8")})
    for name, data in ((INSTALL.name, install), (DEV.name, dev)):
        print(output / name, sha_bytes(data))


if __name__ == "__main__":
    run(main)
