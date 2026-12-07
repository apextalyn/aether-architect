"""Build reproducible Aether Architect installation and development ZIPs."""
import json
import struct
import zipfile

from common import (DEV, EVIDENCE, INSTALL, MOD, PACKAGE, ROOT, SOURCE, VERSION, VENDOR,
                    check, check_locales, require, run, sha, sha_bytes)

ARTWORK = (
    ("AA-logo.png", "thumbnail.png", 144),
    ("AA-shortcut.png", "graphics/shortcut.png", 64),
    ("AA-shortcut-small.png", "graphics/shortcut-small.png", 32),
)
DEVELOPMENT_DOCS = ("README.md", "LICENSE", "HISTORY_RU.md", "AGENTS.md", ".gitignore", ".gitattributes")


def read_tree(folder):
    return {path.relative_to(ROOT).as_posix(): path.read_bytes()
            for path in sorted(require(folder).rglob("*"))
            if path.is_file() and "__pycache__" not in path.parts and path.suffix != ".pyc"}


def write_zip(path, files, prefix=""):
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w") as archive:
        for name, data in sorted(files.items()):
            info = zipfile.ZipInfo(prefix + name)
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)


def main():
    source_files = read_tree(SOURCE)
    source_prefix = SOURCE.relative_to(ROOT).as_posix() + "/"
    files = {path.removeprefix(source_prefix): data for path, data in source_files.items()}
    check({"info.json", "data.lua", "control.lua", "LICENSE", "UPSTREAM.json"} <= files.keys(),
          "mod source is missing required files")
    check(json.loads(files["info.json"])["name"] == MOD, "unexpected mod ID")
    for asset, name, size in ARTWORK:
        header = struct.pack(">8sI4sII", b"\x89PNG\r\n\x1a\n", 13, b"IHDR", size, size)
        approved = require(ROOT / "assets" / asset).read_bytes()
        check(approved.startswith(header + b"\x08\x06"), f"{asset} must be a {size}×{size} RGBA PNG")
        check(files.get(name) == approved, f"{name} differs from assets/{asset}")
    upstream = json.loads(files["UPSTREAM.json"])
    upstream_hash = sha(VENDOR)
    check(upstream_hash == upstream["sha256"], "vendored AutoPrint ZIP hash changed")
    with zipfile.ZipFile(VENDOR) as archive:
        licence = archive.read(VENDOR.stem + "/LICENSE")
    check(licence == files["LICENSE"] ==
          require(ROOT / "vendor/LICENSE-autoprint-fixed-0.2.2.txt").read_bytes(), "LICENSE changed")
    locales = check_locales()

    write_zip(INSTALL, files, PACKAGE + "/")
    dev_files = dict(source_files)
    for folder in ("assets", "docs", "tools", "tests", "vendor"):
        dev_files.update(read_tree(ROOT / folder))
    dev_files.update({name: require(ROOT / name).read_bytes() for name in DEVELOPMENT_DOCS})
    dev_files[INSTALL.relative_to(ROOT).as_posix()] = INSTALL.read_bytes()
    write_zip(DEV, dev_files, DEV.stem + "/")
    manifest = {
        "mod": MOD,
        "version": VERSION,
        "install_zip": {"name": INSTALL.name, "sha256": sha(INSTALL),
                        "files": {name: sha_bytes(data) for name, data in sorted(files.items())}},
        "dev_zip": {"name": DEV.name, "sha256": sha(DEV), "files": len(dev_files)},
        "upstream_sha256": upstream_hash,
        "locales": locales,
    }
    (EVIDENCE / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n",
                                            encoding="utf8", newline="\n")
    for package in (INSTALL, DEV):
        print(package, sha(package))


if __name__ == "__main__":
    run(main)
