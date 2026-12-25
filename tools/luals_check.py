"""Run LuaLS on the mod with a local Factorio Mod Tool Kit library."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

from common import SOURCE, check, require, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("api", type=Path, help="output directory of fmtk luals-addon")
    parser.add_argument("--luals", default="lua-language-server", help="LuaLS executable")
    args = parser.parse_args()
    bundle = args.api.resolve() / "factorio"
    library = bundle / "library"
    series = json.loads((SOURCE / "info.json").read_bytes())["factorio_version"]
    try:
        version = json.loads(require(bundle / "config.json").read_bytes())["factorioVersion"]
    except (ValueError, KeyError, TypeError):
        parser.error(f"invalid Factorio bundle metadata in {bundle}")
    check(str(version).startswith(series + "."), f"expected Factorio {series}.x definitions, got {version}")
    for path in ("runtime-api/LuaGameScript.lua", "prototype-api/data.lua"):
        require(library / path)
    executable = shutil.which(args.luals)
    check(executable, f"LuaLS unavailable: {args.luals} (use --luals)")
    log = Path(tempfile.mkdtemp(prefix="aa-luals-"))
    config = log / "check-config.json"
    config.write_text(json.dumps({
        "runtime.version": "Lua 5.2", "workspace.library": [str(library)], "workspace.checkThirdParty": False,
    }), encoding="utf8")
    print(f"Factorio API {version} · LuaLS log: {log}", flush=True)
    result = subprocess.run([executable, f"--check={SOURCE}", f"--configpath={config}",
                             f"--logpath={log}", f"--metapath={log / 'meta'}",
                             "--checklevel=Warning", "--check_format=json"])
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    run(main)
