"""Offline tests for the Python tools. Run: python -m unittest discover tests

Uses the standard library and optional luac 5.2. No Factorio required.
Build tests use a temporary copy and leave the project's dist/ untouched.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from graphlib import CycleError, TopologicalSorter
from pathlib import Path
import json
import os
import posixpath
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "tools"
PYTHON = sys.executable

sys.path.insert(0, str(TOOLS))
import common  # noqa: E402
from blueprint_check import gui_slice_stats, run_check  # noqa: E402
from build import read_package_files, write_outputs
from factorio import (add_package_options, find_executable, fresh_profile, install_mod,
                      read_package, run_harness, write_report)
from release_check import release_notes
from supply_check import actual_output  # noqa: E402


def run_tool(*args, cwd=None):
    return subprocess.run([PYTHON, *map(str, args)], cwd=cwd, text=True,
                          capture_output=True, encoding="utf8")



def copy_project(destination):
    for name in ("README.md", "LICENSE", ".gitignore", ".gitattributes"):
        shutil.copy2(ROOT / name, destination / name)
    for folder in ("src", "tools", "tests", "docs", "assets"):
        shutil.copytree(ROOT / folder, destination / folder,
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))


class ModIdentity(unittest.TestCase):
    def test_mod_uses_version_independent_source_directory(self):
        self.assertEqual(list((ROOT / "src").iterdir()), [common.SOURCE])
        info = json.loads((common.SOURCE / "info.json").read_bytes())
        self.assertEqual(info["name"], "aether-architect")
        self.assertEqual(common.SOURCE.name, info["name"])
        self.assertEqual(common.INSTALL.name, f"{info['name']}_{info['version']}.zip")

    def test_runtime_and_harnesses_use_current_identifiers(self):
        old = re.compile(r"aether-autoprint|aether-architect-autoprint|autoprint[.\[-]|\btags\.af\b")
        for folder in (common.SOURCE, ROOT / "tests/game", TOOLS):
            for path in folder.rglob("*"):
                if path.suffix not in (".lua", ".cfg", ".py"):
                    continue
                text = path.read_text(encoding="utf8")
                with self.subTest(path=path):
                    self.assertIsNone(old.search(text))


class Lua(unittest.TestCase):
    def test_syntax(self):
        explicit = os.environ.get("LUAC")
        compiler = explicit or shutil.which("luac5.2") or shutil.which("luac52") or shutil.which("luac")
        if not compiler:
            self.skipTest("Lua 5.2 compiler unavailable (set LUAC)")
        if not shutil.which(compiler):
            self.fail(f"LUAC not found: {compiler}")
        version = subprocess.run([compiler, "-v"], capture_output=True, text=True)
        banner = (version.stdout + version.stderr).strip()
        if version.returncode or not re.match(r"Lua 5\.2\b", banner):
            if explicit:
                self.fail(f"LUAC must be Lua 5.2, got {banner}")
            self.skipTest(f"Lua 5.2 compiler unavailable, found {banner}")
        for folder in (common.SOURCE, ROOT / "tests/game"):
            for path in sorted(folder.rglob("*.lua")):
                name = path.relative_to(ROOT)
                with self.subTest(path=name):
                    result = subprocess.run([compiler, "-p", name], cwd=ROOT, capture_output=True)
                    self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))

    # Match literal imports, skipping Lua comments and string contents.
    imports = re.compile(
        r"""(?:--)?\[(=*)\[.*?\]\1\]|--[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"""
        r"""|(?<![\w.:])require\s*\(?\s*(["'])(?P<module>[^"'\n]+)\2(?!\s*\.\.)""", re.DOTALL)

    def check_modules(self, sources):
        graph = TopologicalSorter()
        for name, source in sources.items():
            for match in self.imports.finditer(source):
                if not match["module"]:
                    continue
                target = match["module"].removesuffix(".lua").replace("/", ".")
                target = target.removeprefix(f"__{common.MOD}__.")
                if target.startswith("scripts."):
                    if target not in sources:
                        self.fail(f"{name} requires missing module {target}")
                    graph.add(name, target)
        try:
            graph.prepare()
        except CycleError as error:
            self.fail("Lua require cycle: " + " -> ".join(error.args[1]))

    def test_internal_modules(self):
        self.check_modules({
            ".".join(path.relative_to(common.SOURCE).with_suffix("").parts): path.read_text(encoding="utf8")
            for path in common.SOURCE.rglob("*.lua")
        })

    def test_missing_and_cyclic_imports(self):
        self.check_modules({"control": """-- require 'scripts.comment'
            --[[ require('scripts.example') ]]
            local example = "require('scripts.string')"
            require("scripts." .. name)
            require('util')
            require('__base__/scripts/external')"""})
        sources = {"scripts.a": "local b = require 'scripts/b'"}
        with self.assertRaisesRegex(AssertionError, "missing module scripts.b"):
            self.check_modules(sources)
        sources["scripts.b"] = 'return require("scripts.a")'
        with self.assertRaisesRegex(AssertionError, "Lua require cycle"):
            self.check_modules(sources)

    def test_luals_refuses_wrong_api_series(self):
        with tempfile.TemporaryDirectory() as temp:
            bundle = Path(temp) / "factorio"
            bundle.mkdir()
            (bundle / "config.json").write_text('{"factorioVersion": "1.1.110"}', encoding="utf8")
            result = run_tool(TOOLS / "luals_check.py", temp, cwd=temp)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("expected Factorio", result.stderr)


class Locales(unittest.TestCase):
    def test_real_locales_match(self):
        counts = common.check_locales()
        self.assertEqual(counts["en_keys"], counts["ru_keys"])
        self.assertGreater(counts["en_keys"], 0)

    def test_placeholder_mismatch_is_detected(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp)
            for language, text in (("en", "[s]\nhello=Hi __1__\n"),
                                   ("ru", "[s]\nhello=Привет\n")):
                folder = source / "locale" / language
                folder.mkdir(parents=True)
                (folder / "strings.cfg").write_text(text, encoding="utf8")
            with self.assertRaises(common.ToolError):
                common.check_locales(source)

    def test_unknown_key_in_lua_is_reported(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp)
            for language in ("en", "ru"):
                folder = source / "locale" / language
                folder.mkdir(parents=True)
                (folder / "strings.cfg").write_text("[aether-architect]\nknown=OK\n", encoding="utf8")
            (source / "gui.lua").write_text('player.print({"aether-architect.unknown"})', encoding="utf8")
            with self.assertRaisesRegex(common.ToolError, "unknown locale key: aether-architect.unknown"):
                common.check_locales(source)

    def test_missing_locale_file_is_reported(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaises(common.ToolError) as raised:
                common.check_locales(Path(temp))
            self.assertIn("missing", str(raised.exception))


class CommandLine(unittest.TestCase):
    def test_graphical_slice_timings_support_both_locales(self):
        for duration in ("Duration: 12.5ms", "Длительность: 12.5мс"):
            with self.subTest(duration=duration):
                line = f"AETHER-ARCHITECT-TIMING gui-case#s01-route {duration}"
                self.assertEqual(gui_slice_stats(line, "gui-case")["p95_ms"], 12.5)
                self.assertIsNone(gui_slice_stats(line, "gui-other"))

    def test_only_graphical_factorio_receives_disable_audio(self):
        for locale in (None, "en"):
            with self.subTest(locale=locale), tempfile.TemporaryDirectory() as temp:
                work = Path(temp)
                mods = work / "mods"
                mods.mkdir()
                report = work / "userdata/script-output/result.json"
                report.parent.mkdir(parents=True)
                report.write_text('{"status": "passed"}', encoding="utf8")
                if locale is None:
                    (work / "fresh.zip").write_bytes(b"disposable save")
                with (patch("factorio.find_executable", return_value=work / "factorio"),
                      patch("factorio.subprocess.run") as create,
                      patch("factorio.subprocess.Popen") as launch):
                    create.return_value.returncode = 0
                    launch.return_value.poll.return_value = 0
                    result, *_ = run_harness(work, work, mods, harness_name="fixture", harness_title="Fixture",
                                harness_dependency="aether-architect", test_source="",
                                report_name=report.name, ticks=1, locale=locale,
                                space_age=locale is not None, extra_mods=("fixture-addon",))
                dependencies = json.loads((mods / "fixture_0.1.0/info.json").read_bytes())["dependencies"]
                entries = json.loads((mods / "mod-list.json").read_bytes())["mods"]
                enabled = {mod["name"] for mod in entries if mod["enabled"]}
                if locale is None:
                    self.assertEqual({mod["name"] for mod in entries if not mod["enabled"]},
                                     {"space-age", "quality", "elevated-rails", "recycler"})
                self.assertIn("fixture-addon", enabled)
                self.assertEqual("space-age" in dependencies, locale is not None)
                self.assertEqual("space-age" in enabled, locale is not None)
                command = launch.call_args.args[0]
                if locale is None:
                    create.assert_called_once()
                    self.assertIn("--create", create.call_args.args[0])
                    argv = create.call_args.args[0]
                    self.assertEqual(int(argv[argv.index("--map-gen-seed") + 1]), result["map_gen_seed"])
                    self.assertNotIn("--disable-audio", create.call_args.args[0])
                    self.assertIn("--benchmark", command)
                    self.assertNotIn("--disable-audio", command)
                else:
                    create.assert_not_called()
                    self.assertNotIn("map_gen_seed", result)
                    self.assertIn("--load-scenario", command)
                    self.assertIn("--disable-audio", command)

    def test_recovery_waits_for_save_and_reads_a_fresh_report(self):
        with (tempfile.TemporaryDirectory() as temp,
              patch("factorio.find_executable", return_value=Path(temp) / "factorio"),
              patch("blueprint_check.fresh_profile") as profile,
              patch("factorio.subprocess.Popen") as launch,
              patch("factorio.time.sleep") as wait):
            work = Path(temp)
            profile.return_value = work, work / "mods"
            report = work / "userdata/script-output/planner-mixed-ui.json"
            report.parent.mkdir(parents=True)
            save = work / "userdata/saves/_autosave-aether-mixed-book.zip"
            save.parent.mkdir()

            def start(command, **kwargs):
                if "--load-scenario" in command:
                    report.write_text('{"status":"checkpoint"}', encoding="utf8")
                    save.write_bytes(b"unfinished")
                else:
                    self.assertEqual(command[command.index("--load-game") + 1], str(save))
                    self.assertFalse(report.exists())
                    report.write_text('{"status":"passed"}', encoding="utf8")
                return launch.return_value

            def complete_save(_):
                self.assertEqual(wait.call_count, 1)
                with zipfile.ZipFile(save, "w") as archive:
                    archive.writestr("level.dat", b"fixture")

            launch.side_effect = start
            wait.side_effect = complete_save
            launch.return_value.poll.return_value = None
            _, result = run_check(work, None, "ru", recovery="book")
            self.assertEqual(launch.call_count, 2)
            self.assertTrue(result["source_save_unchanged"])
            control = (work / "mods" / common.PACKAGE / "control.lua").read_text(encoding="utf8")
            self.assertNotIn("__LOCALE__", control)

    def test_find_native_factorio_executable(self):
        with tempfile.TemporaryDirectory() as temp:
            install = Path(temp)
            executable = install / "bin" / "x64" / ("factorio.exe" if os.name == "nt" else "factorio")
            executable.parent.mkdir(parents=True)
            executable.touch(mode=0o755)
            self.assertEqual(find_executable(install), executable)

    def test_external_runtime_gets_distinct_profiles(self):
        with tempfile.TemporaryDirectory() as temp:
            runtime = Path(temp).resolve() / "external runtime"
            with patch.dict(os.environ, {"AETHER_RUNTIME": str(runtime)}):
                work, mods = fresh_profile("test")
                another, _ = fresh_profile("test")
            self.assertEqual(work.parent, runtime)
            self.assertEqual(another.parent, runtime)
            self.assertNotEqual(work, another)
            self.assertTrue(mods.is_dir())

    def test_game_tools_have_help_and_work_from_any_directory(self):
        for tool in ("stability_check.py", "supply_check.py", "blueprint_check.py", "material_routing_check.py"):
            with tempfile.TemporaryDirectory() as elsewhere:
                result = run_tool(TOOLS / tool, "--help", cwd=elsewhere)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("--factorio", result.stdout)
                self.assertIn("--package ZIP", result.stdout)
                self.assertIn("--package-sha256 SHA256", result.stdout)

    def test_explicit_package_installs_the_verified_bytes(self):
        parser = argparse.ArgumentParser()
        add_package_options(parser)
        self.assertIsNone(read_package(parser, parser.parse_args([])))
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / common.INSTALL.name
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr(f"{common.PACKAGE}/info.json",
                                 json.dumps({"name": common.MOD, "version": common.VERSION}))
                archive.writestr(f"{common.PACKAGE}/control.lua", b"-- verified build")
            original = path.read_bytes()
            args = parser.parse_args(["--package", str(path),
                                      "--package-sha256", common.sha_bytes(original).upper()])
            package = read_package(parser, args)
            path.write_bytes(b"file changed after verification")
            mods = Path(temp) / "mods"
            mods.mkdir()
            install_mod(mods, package)
            self.assertEqual((mods / common.INSTALL.name).read_bytes(), original)

    def test_package_checks_stop_before_creating_a_game_profile(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            package = root / common.INSTALL.name
            package.write_bytes(b"not an archive")
            no_mod = root / "no-mod" / common.INSTALL.name
            no_mod.parent.mkdir()
            with zipfile.ZipFile(no_mod, "w") as archive:
                archive.writestr("readme.txt", "not a mod")
            wrong_mod = root / "wrong-mod" / common.INSTALL.name
            wrong_mod.parent.mkdir()
            with zipfile.ZipFile(wrong_mod, "w") as archive:
                archive.writestr(f"{common.PACKAGE}/info.json",
                                 json.dumps({"name": "another-mod", "version": common.VERSION}))
            runtime = root / "no-profile"
            report = root / "no-report.json"
            tools = {
                "stability_check.py": (),
                "supply_check.py": (),
                "blueprint_check.py": ("--locale", "ru"),
                "material_routing_check.py": ("--out", report, "--case", "branches"),
            }
            with patch.dict(os.environ, {"AETHER_RUNTIME": str(runtime)}):
                for tool, extra_args in tools.items():
                    for given, message in (
                        (("--package",), "expected one argument"),
                        (("--package", package), "--package-sha256"),
                        (("--package", package, "--package-sha256", "bad"), "64 hexadecimal digits"),
                        (("--package", package, "--package-sha256", "0" * 64), "SHA-256 mismatch"),
                        (("--package", package, "--package-sha256", common.sha(package)), "not a valid ZIP"),
                        (("--package", no_mod, "--package-sha256", common.sha(no_mod)), "must contain exactly one"),
                        (("--package", wrong_mod, "--package-sha256", common.sha(wrong_mod)), f"must declare {common.MOD}"),
                        (("--package-sha256", "0" * 64), "--package"),
                    ):
                        with self.subTest(tool=tool, given=given):
                            result = run_tool(TOOLS / tool, "--factorio", root / "missing",
                                              *extra_args, *given)
                            self.assertEqual(result.returncode, 2, result.stderr)
                            self.assertIn(message, result.stderr)
                            self.assertFalse(runtime.exists())
                            self.assertFalse(report.exists())

    def test_parallel_reports_are_create_only(self):
        def write(path, value):
            try:
                write_report(path, {"value": value})
                return value
            except common.ToolError:
                return None

        with tempfile.TemporaryDirectory() as temp, ThreadPoolExecutor(2) as pool:
            path = Path(temp) / "same-report.json"
            results = list(pool.map(lambda value: write(path, value), (1, 2)))
            saved = json.loads(path.read_bytes())["value"]
            self.assertCountEqual(results, [saved, None])
            for tool in ("supply_check.py", "stability_check.py", "blueprint_check.py"):
                result = run_tool(TOOLS / tool, "--out", path)
                self.assertEqual(result.returncode, 2)
                self.assertIn("new report path", result.stderr)
            self.assertEqual(json.loads(path.read_bytes()), {"value": saved})

    def test_unknown_option_is_rejected(self):
        result = run_tool(TOOLS / "supply_check.py", "--case", "nonsense")
        self.assertEqual(result.returncode, 2)
        self.assertIn("invalid choice", result.stderr)

    def test_missing_factorio_gives_readable_error(self):
        with tempfile.TemporaryDirectory() as empty:
            result = run_tool(TOOLS / "stability_check.py", "--factorio", empty)
            self.assertEqual(result.returncode, 1)
            self.assertTrue(result.stderr.startswith("error: Factorio not found"),
                            result.stderr)
            self.assertNotIn("Traceback", result.stderr)

    def test_check_locales_script_runs_from_any_directory(self):
        with tempfile.TemporaryDirectory() as elsewhere:
            result = run_tool(ROOT / "tests/check_locales.py", cwd=elsewhere)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("locales: ok", result.stdout)

    def test_missing_input_reported_not_traceback(self):
        with tempfile.TemporaryDirectory() as temp:
            copy = Path(temp)
            copy_project(copy)
            (copy / "LICENSE").unlink()
            result = run_tool(copy / "tools/build.py", cwd=temp)
            self.assertEqual(result.returncode, 1)
            self.assertIn("error: missing: LICENSE", result.stderr)
            self.assertNotIn("Traceback", result.stderr)


class SupplyEvidence(unittest.TestCase):
    def test_accuracy_uses_production_and_delivery_trajectory_not_only_average(self):
        row = dict(requested=100, produced_per_minute=100, delivered_per_minute=100,
                   sample_count_tolerance=1, measurement_ticks=36000, blueprint_export_import=True,
                   delivered_per_minute_samples=[100] * 5)
        self.assertTrue(actual_output(row)["ok"])
        self.assertIn("underproduction", actual_output({**row, "produced_per_minute": 94})["failures"])
        evidence = actual_output({**row, "delivered_per_minute_samples": [0, 125, 125, 125, 125]})
        self.assertEqual(evidence["low_bins"], [1])
        self.assertEqual(evidence["failures"], ["low delivery bins"])
        self.assertFalse(actual_output({**row, "delivered_per_minute_samples": [100] * 4})["ok"])

    def test_rare_products_need_resolution_but_a_batch_can_cross_bin_edge(self):
        row = dict(requested=1, produced_per_minute=1, delivered_per_minute=1,
                   sample_count_tolerance=1, measurement_ticks=72000, blueprint_export_import=True,
                   delivered_per_minute_samples=[0.75, 1, 1.25, 1, 1])
        self.assertTrue(actual_output(row)["ok"])
        short = actual_output({**row, "measurement_ticks": 36000})
        self.assertIn("measurement too short for 5% batch resolution", short["failures"])


class ReleaseCheck(unittest.TestCase):
    def test_exact_frozen_source_builds_twice_and_retains_one_zip(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            source = temp / "project"
            source.mkdir()
            copy_project(source)
            rows = [{"path": name, "mode": "100644", "bytes": len(data), "sha256": common.sha_bytes(data)}
                    for name, data in read_package_files().items()]
            manifest = temp / "frozen.json"
            manifest.write_text(json.dumps({"tree": rows}), encoding="utf-8")
            # This local scratch file is not part of the frozen tree.
            (source / "src" / common.MOD / "scratch.txt").write_text("local only", encoding="utf-8")
            out = temp / "release"
            cli = (source / "tools/release_check.py", "--manifest", manifest,
                   "--manifest-sha256", common.sha(manifest), "--version", common.VERSION)
            result = run_tool(*cli, "--out", out, cwd=temp)
            self.assertEqual(result.returncode, 0, result.stderr)
            archive = out / common.INSTALL.name
            self.assertEqual({p.name for p in out.iterdir()},
                             {archive.name, "manifest.json", "reproducibility.json", "release-notes.md"})
            notes = (out / "release-notes.md").read_text(encoding="utf-8")
            changes = release_notes((common.SOURCE / "changelog.txt").read_text(encoding="utf8"), common.VERSION)
            self.assertTrue(notes.startswith(changes + "\n\n> **Remote builds**"))
            self.assertIn("Never use a live game surface, even if the area is empty.", notes)
            info = json.loads((common.SOURCE / "info.json").read_bytes())
            guide = f"{info['homepage']}/blob/v{common.VERSION}/src/{common.MOD}/README.md"
            self.assertTrue(notes.endswith(
                f"**Requirements** — Factorio {info['factorio_version']}. Space Age is optional.\n\n"
                "The mod ZIP is ready for Factorio. GitHub's source archives contain the full project.\n\n"
                f"[Install and update]({guide}#install) · [Remote build safety]({guide}#remote-builds) · "
                f"[Mod Portal](https://mods.factorio.com/mod/{common.MOD}) · [Credits]({guide}#license-and-credits)\n"))
            proof = json.loads((out / "reproducibility.json").read_bytes())
            self.assertEqual(proof["builds"]["first"], proof["builds"]["second"])
            self.assertEqual(proof["install"]["sha256"], common.sha(archive))
            self.assertEqual(proof["install"]["bytes"], archive.stat().st_size)
            self.assertEqual(proof["source_manifest_sha256"], common.sha(manifest))
            self.assertFalse((source / "dist").exists())
            with zipfile.ZipFile(archive) as package:
                self.assertNotIn(common.PACKAGE + "/scratch.txt", package.namelist())

            # A different byte in an allowlisted input must stop before making any output.
            script = source / "tools/build.py"
            script.write_bytes(script.read_bytes() + b"\n")
            refused = temp / "refused"
            result = run_tool(*cli, "--out", refused, cwd=temp)
            self.assertEqual(result.returncode, 1)
            self.assertIn("frozen input differs: tools/build.py", result.stderr)
            self.assertFalse(refused.exists())


class Build(unittest.TestCase):
    """One build in a temporary copy, then several checks on its output."""

    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.copy = Path(cls.temp.name) / "project"
        cls.copy.mkdir()
        copy_project(cls.copy)
        cls.build = run_tool(cls.copy / "tools/build.py", cwd=cls.temp.name)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def test_build_succeeds(self):
        self.assertEqual(self.build.returncode, 0, self.build.stderr)

    def test_install_zip_layout(self):
        with zipfile.ZipFile(self.copy / common.INSTALL.relative_to(ROOT)) as archive:
            self.assertIsNone(archive.testzip())
            names = archive.namelist()
            for target in ("thumbnail.png", "graphics/shortcut.png", "graphics/shortcut-small.png"):
                self.assertEqual(archive.read(common.PACKAGE + "/" + target),
                                 (common.SOURCE / target).read_bytes())
        root = common.PACKAGE + "/"
        self.assertTrue(all(name.startswith(root) for name in names))
        self.assertIn(root + "info.json", names)
        self.assertIn(root + "control.lua", names)
        self.assertEqual(len(names), len(set(names)))
        self.assertFalse([n for n in names if n.endswith((".zip", ".pyc")) or "\\" in n])

    def test_dev_zip_is_self_contained(self):
        with zipfile.ZipFile(self.copy / common.DEV.relative_to(ROOT)) as archive:
            self.assertIsNone(archive.testzip())
            names = [n.split("/", 1)[1] for n in archive.namelist()]
        for required in ("README.md", "LICENSE", "docs/CONTRIBUTING.md", "tools/build.py", "tools/common.py",
                         "tests/test_tools.py", "src/aether-architect/UPSTREAM.json",
                         "src/aether-architect/LICENSE", "src/aether-architect/changelog.txt",
                         "src/aether-architect/thumbnail.png", "src/aether-architect/graphics/shortcut.png",
                         "src/aether-architect/graphics/shortcut-small.png",
                         common.INSTALL.relative_to(ROOT).as_posix()):
            self.assertIn(required, names)
        self.assertNotIn("AGENTS.md", names)
        self.assertFalse([n for n in names
                          if n.startswith((".runtime/", "data/", "archive/", ".git/", "dist/0.",
                                           "vendor/"))
                          or "__pycache__" in n])
        self.assertEqual([name for name in names if name.endswith(".zip")],
                         [common.INSTALL.relative_to(ROOT).as_posix()])

    def test_markdown_links_resolve_in_both_archives(self):
        for package in (common.INSTALL, common.DEV):
            with zipfile.ZipFile(self.copy / package.relative_to(ROOT)) as archive:
                names = set(archive.namelist())
                docs = {name: archive.read(name).decode("utf8") for name in names if name.endswith(".md")}
            for document, text in docs.items():
                for markdown, html in re.findall(r'\]\(([^)]+)\)|(?:src|href)="([^"]+)"', text):
                    link = markdown or html
                    if "://" in link:
                        continue
                    path, _, anchor = link.partition("#")
                    target = document
                    if path:
                        target = posixpath.normpath(posixpath.join(posixpath.dirname(document), path))
                    self.assertIn(target, names, f"{document}: {link}")
                    if anchor:
                        headings = re.findall(r"^#+ (.+)", docs[target], re.MULTILINE)
                        ids = {re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-") for title in headings}
                        self.assertIn(anchor, ids, f"{document}: {link}")

    def test_default_build_refuses_existing_triplet(self):
        output = self.copy / common.EVIDENCE.relative_to(ROOT)
        before = {p.name: p.read_bytes() for p in output.iterdir()}
        self.assertEqual(set(before), {common.INSTALL.name, common.DEV.name, "manifest.json"})
        result = run_tool(self.copy / "tools/build.py", cwd=self.temp.name)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("output already exists", result.stderr)
        self.assertEqual({p.name: p.read_bytes() for p in output.iterdir()}, before)

    def test_build_refuses_empty_or_partial_output_without_writing(self):
        with tempfile.TemporaryDirectory() as temp:
            for i, existing in enumerate(({}, {"manifest.json": b"private receipt"},
                                          {common.INSTALL.name: b"existing installer",
                                           "manifest.json": b"existing receipt"})):
                with self.subTest(existing=tuple(existing)):
                    output = Path(temp) / str(i)
                    output.mkdir()
                    for name, data in existing.items():
                        (output / name).write_bytes(data)
                    result = run_tool(self.copy / "tools/build.py", "--out", output, cwd=temp)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn("output already exists", result.stderr)
                    self.assertEqual({p.name: p.read_bytes() for p in output.iterdir()}, existing)

    def test_parallel_builds_reserve_the_output_as_one_triplet(self):
        with tempfile.TemporaryDirectory() as temp, ThreadPoolExecutor(2) as pool:
            output = Path(temp) / "concurrent"
            calls = [pool.submit(run_tool, self.copy / "tools/build.py", "--out", output, cwd=temp)
                     for _ in range(2)]
            results = [call.result() for call in calls]
            self.assertCountEqual([row.returncode for row in results], [0, 1])
            refusal, = [row for row in results if row.returncode == 1]
            self.assertIn("output already exists", refusal.stderr)
            default = self.copy / common.EVIDENCE.relative_to(ROOT)
            self.assertEqual({p.name: p.read_bytes() for p in output.iterdir()},
                             {p.name: p.read_bytes() for p in default.iterdir()})

    def test_failed_output_rolls_back_own_files_only(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "new"
            names = {"install.zip": b"first", "manifest.json": b"second", "dev.zip": b"third"}
            real_open = Path.open

            def collide(path, mode):
                if path.name == "manifest.json":
                    with real_open(path, "xb") as file:
                        file.write(b"other process")
                return real_open(path, mode)

            with patch.object(Path, "open", collide), self.assertRaisesRegex(common.ToolError, "cannot write"):
                write_outputs(output, names)
            self.assertEqual({p.name: p.read_bytes() for p in output.iterdir()},
                             {"manifest.json": b"other process"})

    def test_build_is_deterministic(self):
        before = (common.sha(self.copy / common.INSTALL.relative_to(ROOT)),
                  common.sha(self.copy / common.DEV.relative_to(ROOT)))
        local_instructions = self.copy / "AGENTS.md"
        local_instructions.write_text("Local instructions\n", encoding="utf8")
        self.addCleanup(local_instructions.unlink)
        for scratch, raw in (
            (self.copy / common.SOURCE.relative_to(ROOT) / "scratch.lua", b'log("aether-architect.unshipped-key")'),
            (self.copy / common.SOURCE.relative_to(ROOT) / "locale/en/scratch.cfg", b"[temp]\na=b"),
            (self.copy / "docs" / "scratch.md", b"internal draft"),
        ):
            scratch.write_bytes(raw)
            self.addCleanup(scratch.unlink)
        output = self.copy / "rebuilt"
        again = run_tool(self.copy / "tools/build.py", "--out", output, cwd=self.temp.name)
        self.assertEqual(again.returncode, 0, again.stderr)
        after = (common.sha(output / common.INSTALL.name), common.sha(output / common.DEV.name))
        self.assertEqual(before, after)

    def test_version_bump_only_requires_editing_info(self):
        with tempfile.TemporaryDirectory() as temp:
            copy = Path(temp)
            copy_project(copy)
            info_path = copy / common.SOURCE.relative_to(ROOT) / "info.json"
            info = json.loads(info_path.read_bytes())
            version = "99.0.0"
            info_path.write_text(json.dumps({**info, "version": version}), encoding="utf8")
            result = run_tool(copy / "tools/build.py", cwd=temp)
            self.assertEqual(result.returncode, 0, result.stderr)
            root = f"{common.MOD}_{version}"
            package = copy / "dist" / common.MOD / version / f"{root}.zip"
            with zipfile.ZipFile(package) as archive:
                self.assertEqual(json.loads(archive.read(f"{root}/info.json"))["version"], version)

    def test_dev_zip_unpacks_and_rebuilds_identically(self):
        dev = self.copy / common.DEV.relative_to(ROOT)
        with tempfile.TemporaryDirectory() as clean:
            with zipfile.ZipFile(dev) as archive:
                archive.extractall(clean)
            project = next(Path(clean).iterdir())
            output = Path(clean) / "rebuilt"
            result = run_tool(project / "tools/build.py", "--out", output, cwd=clean)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(common.sha(output / common.INSTALL.name),
                             common.sha(self.copy / common.INSTALL.relative_to(ROOT)))
            self.assertEqual(common.sha(output / common.DEV.name), common.sha(dev))

    def test_manifest_matches_archives(self):
        manifest = json.loads((self.copy / common.EVIDENCE.relative_to(ROOT) / "manifest.json")
                              .read_text(encoding="utf8"))
        self.assertEqual(manifest["version"], common.VERSION)
        self.assertEqual(manifest["install_zip"]["sha256"],
                         common.sha(self.copy / common.INSTALL.relative_to(ROOT)))
        self.assertEqual(manifest["dev_zip"]["sha256"],
                         common.sha(self.copy / common.DEV.relative_to(ROOT)))
        upstream = json.loads((self.copy / common.SOURCE.relative_to(ROOT) / "UPSTREAM.json").read_bytes())
        self.assertEqual(manifest["upstream_sha256"], upstream["sha256"])

    def test_install_payload_matches_working_source(self):
        with zipfile.ZipFile(self.copy / common.INSTALL.relative_to(ROOT)) as archive:
            packaged = {name.removeprefix(common.PACKAGE + "/"): archive.read(name)
                        for name in archive.namelist()}
        self.assertEqual(packaged, {path.relative_to(common.SOURCE).as_posix(): path.read_bytes()
                                    for path in common.SOURCE.rglob("*") if path.is_file()})

    def test_mod_license_must_match_repository(self):
        with tempfile.TemporaryDirectory() as temp:
            copy = Path(temp)
            copy_project(copy)
            (copy / common.SOURCE.relative_to(ROOT) / "LICENSE").write_text("edited", encoding="utf8")
            result = run_tool(copy / "tools/build.py", cwd=temp)
            self.assertEqual(result.returncode, 1)
            self.assertIn("mod LICENSE differs from the repository LICENSE", result.stderr)

    def test_invalid_artwork_is_caught_before_packaging(self):
        with tempfile.TemporaryDirectory() as temp:
            copy = Path(temp)
            copy_project(copy)
            (copy / common.SOURCE.relative_to(ROOT) / "thumbnail.png").write_bytes(b"edited")
            result = run_tool(copy / "tools/build.py", cwd=temp)
            self.assertEqual(result.returncode, 1)
            self.assertIn("thumbnail.png must be a 144×144 RGBA PNG", result.stderr)


class ReleaseNotes(unittest.TestCase):
    def test_features_join_changes_before_other_nonempty_sections(self):
        entry = (f"{'-' * 99}\nVersion: 1.2.3\nDate: 2026-01-02\n"
                 "  Known limitations:\n    - Check the outlet.\n"
                 "  Features:\n    - Added a warning.\n      Keep the outlet clear.\n"
                 "  Bugfixes:\n    - Fixed a connection.\n"
                 "  Changes:\n    - Improved labels.\n"
                 "  Compatibility:\n    - Kept targets.\n")
        self.assertEqual(release_notes(entry, "1.2.3"),
                         "### Changes\n\n- Added a warning.\n  Keep the outlet clear.\n- Improved labels.\n\n"
                         "### Bugfixes\n\n- Fixed a connection.\n\n"
                         "### Compatibility\n\n- Kept targets.\n\n### Known limitations\n\n- Check the outlet.")
        for invalid in ("  Changes:\n", "  Changes:\n      Missing bullet.\n", "  Other:\n    - Unknown.\n"):
            with self.subTest(invalid=invalid), self.assertRaises(common.ToolError):
                release_notes(entry + invalid, "1.2.3")

    def test_short_feature_and_improvement_releases_use_changes(self):
        for category in ("Major Features", "Features", "Minor Features", "Improvements", "Optimizations"):
            with self.subTest(category=category):
                entry = f"{'-' * 99}\nVersion: 1.2.3\nDate: 2026-01-02\n  {category}:\n    - Improved routing."
                self.assertEqual(release_notes(entry, "1.2.3"), "### Changes\n\n- Improved routing.")

    def test_only_the_newest_entry_supplies_changes(self):
        separator = "-" * 99
        entry = (f"{separator}\nVersion: 1.2.3\nDate: 2026-01-02\n"
                 "  Bugfixes:\n    - Fixed an input.\n      Restart the job.\n"
                 "  Compatibility:\n    - Retained previous targets.\n")
        older = entry.replace("1.2.3", "1.2.2")
        self.assertEqual(release_notes((entry + older).replace("\n", "\r\n"), "1.2.3"),
                         "### Bugfixes\n\n- Fixed an input.\n  Restart the job.\n\n"
                         "### Compatibility\n\n- Retained previous targets.")
        for invalid in (older + entry, entry * 2, entry + "  Changes:\n", entry + "    Not a bullet\n",
                        entry.split("  Bugfixes:")[0], entry.replace("Date:", "Other:")):
            with self.subTest(invalid=invalid), self.assertRaises(common.ToolError):
                release_notes(invalid, "1.2.3")

    def test_overview_and_player_guide_link_the_current_release(self):
        info = json.loads((common.SOURCE / "info.json").read_bytes())
        releases = f"{info['homepage']}/releases"
        for path in (ROOT / "README.md", common.SOURCE / "README.md"):
            with self.subTest(path=path):
                text = path.read_text(encoding="utf8")
                self.assertIn(f"{releases}/tag/v{common.VERSION}", text)
                self.assertIn(f"{releases}/download/v{common.VERSION}/{common.INSTALL.name}", text)
        self.assertIn(f"v{common.VERSION}", (ROOT / "assets/release-badge.svg").read_text(encoding="utf8"))


if __name__ == "__main__":
    unittest.main()
