"""Paths and small helpers shared by the Aether Architect tools."""
from pathlib import Path
from collections import Counter
import hashlib
import json
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
MOD = "aether-architect"
SOURCE = ROOT / "src" / MOD
VERSION = json.loads((SOURCE / "info.json").read_bytes())["version"]
PACKAGE = f"{MOD}_{VERSION}"
EVIDENCE = ROOT / "dist" / MOD / VERSION
INSTALL = EVIDENCE / f"{PACKAGE}.zip"
DEV = EVIDENCE / f"{PACKAGE}-dev.zip"
VENDOR = ROOT / "vendor" / "autoprint-fixed_0.2.2.zip"


class ToolError(Exception):
    """A failed check or a missing input, reported without a traceback."""


def check(condition, message):
    if not condition:
        raise ToolError(message)


def require(path):
    """Return the path, or fail with a readable message if it is missing."""
    path = Path(path)
    check(path.exists(), f"missing: {display(path)}")
    return path


def display(path):
    try:
        return Path(path).relative_to(ROOT).as_posix()
    except ValueError:
        return str(path)


def run(main):
    try:
        main()
    except ToolError as error:
        sys.exit(f"error: {error}")


def sha_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha(path):
    return sha_bytes(require(path).read_bytes())


def parse_locale(path):
    data, section = {}, None
    for line in require(path).read_text(encoding="utf8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1]
            check(section not in data, f"duplicate locale section [{section}]: {display(path)}")
            data[section] = {}
        elif "=" in line and section:
            key, value = line.split("=", 1)
            check(key not in data[section], f"duplicate locale key [{section}] {key}: {display(path)}")
            data[section][key] = value
    return data


def check_locales(source=SOURCE):
    """English and Russian dictionaries must have equal keys and placeholders."""
    directories = [source / "locale" / language for language in ("en", "ru")]
    for directory in directories:
        require(directory / "strings.cfg")
    en_files, ru_files = ({path.name for path in directory.glob("*.cfg")}
                          for directory in directories)
    check(en_files == ru_files, "locale files differ")
    keys = {}
    for name in sorted(en_files):
        en, ru = (parse_locale(directory / name) for directory in directories)
        check(set(en) == set(ru), f"locale sections differ: {name}")
        for section in en:
            check(set(en[section]) == set(ru[section]), f"locale keys differ in [{section}]: {name}")
            for key, text in en[section].items():
                full = f"{section}.{key}"
                check(full not in keys, f"duplicate locale key: {full}")
                keys[full] = Counter(re.findall(r"__\d+__", text))
                check(keys[full] == Counter(re.findall(r"__\d+__", ru[section][key])),
                      f"locale placeholders differ: {full}")

    for path in source.rglob("*.lua"):
        text = path.read_text(encoding="utf8")
        for key in re.findall(rf'"({MOD}\.[a-z][a-z0-9-]*)"', text):
            check(key in keys, f"unknown locale key: {key} in {path.name}")
    return {"en_keys": len(keys), "ru_keys": len(keys)}
