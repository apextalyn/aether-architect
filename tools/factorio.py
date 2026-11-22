"""Run a throw-away Factorio profile with a test mod (shared by the game checks)."""
from pathlib import Path
import json
import os
import shutil
import subprocess
import time

from common import ROOT, check, sha

DEFAULT_INSTALL = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Factorio")
BASE_MODS = ("base", "space-age", "quality", "elevated-rails")


def add_factorio_option(parser):
    parser.add_argument(
        "--factorio", type=Path,
        default=Path(os.environ.get("FACTORIO_ROOT", DEFAULT_INSTALL)),
        help="Factorio 2.1.24+ install directory (default: $FACTORIO_ROOT or Steam)")


def find_executable(install):
    executable = install / "bin" / "x64" / "factorio.exe"
    check(executable.exists(), f"Factorio not found: {install} (use --factorio or FACTORIO_ROOT)")
    return executable


def fresh_profile(name):
    """Empty .runtime/<name> directory; returns (work, mods)."""
    work = ROOT / ".runtime" / name
    if work.exists():
        shutil.rmtree(work)
    mods = work / "mods"
    mods.mkdir(parents=True)
    return work, mods


def run_harness(install, work, mods, *, mod_name, harness_name, harness_title,
                harness_dependency, test_source, report_name, ticks, timeout=None, graphical=False, locale=None):
    """Create a save, run the harness in benchmark mode and return its JSON report.

    Returns (report, engine_log, wall_seconds, save_unchanged).
    """
    executable = find_executable(install)
    harness = mods / f"{harness_name}_0.1.0"
    harness.mkdir()
    (harness / "info.json").write_text(json.dumps({
        "name": harness_name, "version": "0.1.0", "title": harness_title,
        "author": "Aether", "factorio_version": "2.1",
        "dependencies": [harness_dependency, "space-age"],
    }))
    (harness / "control.lua").write_text(test_source, encoding="utf8")
    (mods / "mod-list.json").write_text(json.dumps({"mods": [
        {"name": name, "enabled": True}
        for name in (*BASE_MODS, mod_name, harness_name)]}))
    config = work / "config.ini"
    config.write_text(
        f"[path]\nread-data={install.as_posix()}/data\n"
        f"write-data={work.as_posix()}/userdata\n[other]\ncheck-updates=false\n"
        + (f"[general]\nlocale={locale}\n" if locale else "")
        + ("[graphics]\nfull-screen=false\n" if graphical else ""))
    command = [str(executable), "--config", str(config),
               "--mod-directory", str(mods), "--disable-audio"]
    env = {**os.environ, "SteamAppId": "427520", "SteamGameId": "427520"}

    save = work / "fresh.zip"
    save_hash = None
    if not locale:
        with (work / "create.log").open("w") as log:
            created = subprocess.run(command + ["--create", str(save)],
                                     stdout=log, stderr=subprocess.STDOUT, env=env)
        check(created.returncode == 0 and save.exists(),
              (work / "create.log").read_text(errors="replace")[-4000:])
        save_hash = sha(save)

    report = work / "userdata" / "script-output" / report_name
    started = time.monotonic()
    with (work / "engine.log").open("w") as log:
        launch = (["--load-scenario", "base/sandbox", "--window-size", "1280x900"] if locale
                  else ["--load-game", str(save), "--window-size", "1280x900"] if graphical
                  else ["--benchmark", str(save), "--benchmark-ticks", str(ticks),
                        "--benchmark-runs", "1"])
        process = subprocess.Popen(command + launch, stdout=log, stderr=subprocess.STDOUT, env=env)
        while process.poll() is None:
            if report.exists():
                try:
                    status = json.loads(report.read_text(encoding="utf8")).get("status")
                except json.JSONDecodeError:
                    status = "running"
                if status != "running":
                    break
            if timeout and time.monotonic() - started > timeout:
                break
            time.sleep(0.3)
        if process.poll() is None:
            process.terminate()
            process.wait()
    seconds = time.monotonic() - started
    engine_log = (work / "engine.log").read_text(errors="replace")
    check(report.exists(), engine_log[-4000:])
    return json.loads(report.read_text(encoding="utf8")), engine_log, seconds, (not save.exists() if locale else sha(save) == save_hash)
