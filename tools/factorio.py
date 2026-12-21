"""Run a throw-away Factorio profile with a test mod (shared by the game checks)."""
import argparse
from pathlib import Path
import io
import json
import os
import re
import shutil
import subprocess
import time
import tempfile
import zipfile

from common import INSTALL, MOD, PACKAGE, SOURCE, VERSION, ToolError, check, display, sha, sha_bytes

DEFAULT_INSTALL = (Path(r"C:\Program Files (x86)\Steam\steamapps\common\Factorio")
                   if os.name == "nt" else Path("/opt/factorio"))
BASE_MODS = ("base", "space-age", "quality", "elevated-rails")


def add_factorio_option(parser):
    parser.add_argument(
        "--factorio", type=Path,
        default=Path(os.environ.get("FACTORIO_ROOT", DEFAULT_INSTALL)),
        help="Factorio 2.1.24+ install directory (default: $FACTORIO_ROOT, Windows Steam or /opt/factorio)")


def add_package_options(parser, *, required=False):
    parser.add_argument("--package", type=Path, metavar="ZIP", required=required,
                        help=f"explicit {INSTALL.name}" + ("" if required else " (omit to test current source)"))
    parser.add_argument("--package-sha256", metavar="SHA256", required=required,
                        help="expected SHA-256 from the selected build's manifest (required with --package)")


def read_package(parser, args):
    """Check the selected archive before creating a profile; return the bytes to test."""
    path, expected = args.package, args.package_sha256
    if path is None:
        if expected is not None:
            parser.error("--package-sha256 requires --package ZIP")
        return None
    if not re.fullmatch(r"[0-9a-fA-F]{64}", expected or ""):
        parser.error("--package requires --package-sha256 with 64 hexadecimal digits")
    if path.name != INSTALL.name:
        parser.error(f"--package must name {INSTALL.name} (version from info.json)")
    try:
        data = path.read_bytes()
    except OSError as error:
        parser.error(f"cannot read --package {display(path)}: {error}")
    actual = sha_bytes(data)
    if actual != expected.lower():
        parser.error(f"--package SHA-256 mismatch for {display(path)}: expected {expected.lower()}, got {actual}")

    info_path = f"{PACKAGE}/info.json"
    limit = 64 * 1024
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            entries = [entry for entry in archive.infolist() if entry.filename == info_path]
            if len(entries) != 1:
                parser.error(f"--package ZIP must contain exactly one {info_path}")
            if entries[0].file_size > limit:
                parser.error(f"--package ZIP has an oversized {info_path}")
            with archive.open(entries[0]) as member:
                info = json.loads(member.read(limit))
    except zipfile.BadZipFile:
        parser.error(f"--package is not a valid ZIP archive: {display(path)}")
    except Exception as error:
        # Invalid metadata can fail in the decompressor as well as the JSON parser.
        parser.error(f"--package ZIP has unreadable {info_path}: {display(path)} ({error})")
    if not isinstance(info, dict) or info.get("name") != MOD or info.get("version") != VERSION:
        parser.error(f"--package {info_path} must declare {MOD} version {VERSION}")
    return data


def add_report_option(parser):
    def new_path(value):
        output = Path(value).expanduser().absolute()
        if not output.parent.is_dir() or output.exists() or output.is_symlink():
            raise argparse.ArgumentTypeError("use a new report path with an existing parent directory")
        return output

    parser.add_argument("--out", type=new_path, help="new report file (default: in this run's profile)")


def write_report(output, report):
    try:
        with output.open("x", encoding="utf-8", newline="\n") as file:
            json.dump(report, file, ensure_ascii=False, indent=2)
            file.write("\n")
    except FileExistsError as error:
        raise ToolError(f"report already exists: {display(output)}") from error


def find_executable(install):
    executable = install / "bin" / "x64" / ("factorio.exe" if os.name == "nt" else "factorio")
    check(executable.is_file() and os.access(executable, os.X_OK),
          f"Factorio not found: {executable} (use --factorio or FACTORIO_ROOT)")
    return executable


def fresh_profile(name):
    """Create a new profile and leave existing test runs intact."""
    configured = os.environ.get("AETHER_RUNTIME")
    runtime = Path(configured).expanduser() if configured else Path(tempfile.gettempdir()) / MOD
    check(runtime.is_absolute(), "AETHER_RUNTIME must be an absolute path")
    runtime = runtime.resolve()
    runtime.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix=f"aa-{name}-", dir=runtime))
    mods = work / "mods"
    mods.mkdir()
    return work, mods


def install_mod(mods, package=None):
    if package is not None:
        (mods / INSTALL.name).write_bytes(package)
    else:
        shutil.copytree(SOURCE, mods / PACKAGE)


def run_harness(install, work, mods, *, harness_name, harness_title,
                harness_dependency, test_source, report_name, ticks, timeout=None, locale=None,
                space_age=True, extra_mods=(), display=None):
    """Create a save, run the harness in benchmark mode and return its JSON report.

    Returns (report, engine_log, wall_seconds, save_unchanged).
    """
    executable = find_executable(install)
    harness = mods / f"{harness_name}_0.1.0"
    harness.mkdir()
    dependencies = [harness_dependency]
    if space_age:
        dependencies.append("space-age")
    (harness / "info.json").write_text(json.dumps({
        "name": harness_name, "version": "0.1.0", "title": harness_title,
        "author": "Aether", "factorio_version": "2.1",
        "dependencies": dependencies,
    }))
    (harness / "control.lua").write_text(test_source, encoding="utf8")
    # Factorio enables bundled mods omitted from mod-list.json on first launch.
    bundled_mods = BASE_MODS if space_age else ("base",)
    entries = [{"name": name, "enabled": True} for name in (*bundled_mods, MOD, harness_name, *extra_mods)]
    if not space_age:
        entries.extend({"name": name, "enabled": False} for name in (*BASE_MODS[1:], "recycler"))
    (mods / "mod-list.json").write_text(json.dumps({"mods": entries}))
    window_size, ui_scale = display or (("1024x768", 1.25) if locale == "ru" else ("1280x900", 1))
    config = work / "config.ini"
    config.write_text(
        f"[path]\nread-data={install.as_posix()}/data\n"
        f"write-data={work.as_posix()}/userdata\n[other]\ncheck-updates=false\n"
        + (f"[general]\nlocale={locale}\n" if locale else "")
        + (f"[graphics]\nfull-screen=false\n[interface]\nui-scale-mode=manual-pixels\n"
           f"custom-ui-scale={ui_scale}\n" if locale else ""), encoding="utf8")
    command = [str(executable), "--config", str(config), "--mod-directory", str(mods)]
    if locale:
        command.append("--disable-audio")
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
        launch = (["--load-scenario", "base/sandbox", "--window-size", window_size] if locale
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
