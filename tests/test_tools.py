"""Offline tests for the Python tools. Run: python -m unittest discover tests

Standard library only; no Factorio. The build test runs in a temporary copy
of the project so the real dist/ is never touched.
"""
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
from factorio import find_executable, fresh_profile  # noqa: E402


def run_tool(*args, cwd=None):
    return subprocess.run([PYTHON, *map(str, args)], cwd=cwd, text=True,
                          capture_output=True, encoding="utf8")



def copy_project(destination):
    for name in ("README.md", "LICENSE", "HISTORY_RU.md", ".gitignore", ".gitattributes"):
        shutil.copy2(ROOT / name, destination / name)
    for folder in ("src", "tools", "tests", "docs", "vendor", "assets"):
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
                if path in (TOOLS / "common.py", TOOLS / "build.py"):
                    text = text.replace("autoprint-fixed", "")
                with self.subTest(path=path):
                    self.assertIsNone(old.search(text))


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
        for tool in ("stability_check.py", "supply_check.py", "blueprint_check.py"):
            with tempfile.TemporaryDirectory() as elsewhere:
                result = run_tool(TOOLS / tool, "--help", cwd=elsewhere)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("--factorio", result.stdout)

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
            (copy / "vendor/autoprint-fixed_0.2.2.zip").unlink()
            result = run_tool(copy / "tools/build.py", cwd=temp)
            self.assertEqual(result.returncode, 1)
            self.assertIn("error: missing: vendor/autoprint-fixed_0.2.2.zip", result.stderr)
            self.assertNotIn("Traceback", result.stderr)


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
            for asset, target in (("AA-logo.png", "thumbnail.png"),
                                  ("AA-shortcut.png", "graphics/shortcut.png"),
                                  ("AA-shortcut-small.png", "graphics/shortcut-small.png")):
                self.assertEqual(archive.read(common.PACKAGE + "/" + target),
                                 (ROOT / "assets" / asset).read_bytes())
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
                         "tests/test_tools.py", "vendor/autoprint-fixed_0.2.2.zip",
                         "assets/AA-logo.png", "assets/AA-shortcut.png", "assets/AA-shortcut-small.png",
                         common.INSTALL.relative_to(ROOT).as_posix()):
            self.assertIn(required, names)
        self.assertNotIn("AGENTS.md", names)
        self.assertFalse([n for n in names
                          if n.startswith((".runtime/", "data/", "archive/", ".git/", "dist/0."))
                          or "__pycache__" in n])

    def test_dev_zip_markdown_links_resolve(self):
        with zipfile.ZipFile(self.copy / common.DEV.relative_to(ROOT)) as archive:
            names = set(archive.namelist())
            for document in sorted(name for name in names if name.endswith(".md")):
                text = archive.read(document).decode("utf8")
                for link in re.findall(r"\]\(([^)]+)\)", text):
                    if "://" in link or link.startswith("#"):
                        continue
                    target = posixpath.normpath(posixpath.join(posixpath.dirname(document),
                                                              link.partition("#")[0]))
                    self.assertIn(target, names, f"{document}: {link}")

    def test_build_is_deterministic(self):
        before = (common.sha(self.copy / common.INSTALL.relative_to(ROOT)),
                  common.sha(self.copy / common.DEV.relative_to(ROOT)))
        local_instructions = self.copy / "AGENTS.md"
        local_instructions.write_text("Local instructions\n", encoding="utf8")
        self.addCleanup(local_instructions.unlink)
        again = run_tool(self.copy / "tools/build.py", cwd=self.temp.name)
        self.assertEqual(again.returncode, 0, again.stderr)
        after = (common.sha(self.copy / common.INSTALL.relative_to(ROOT)),
                 common.sha(self.copy / common.DEV.relative_to(ROOT)))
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
            result = run_tool(project / "tools/build.py", cwd=clean)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(common.sha(project / common.INSTALL.relative_to(ROOT)),
                             common.sha(self.copy / common.INSTALL.relative_to(ROOT)))
            self.assertEqual(common.sha(project / common.DEV.relative_to(ROOT)), common.sha(dev))

    def test_manifest_matches_archives(self):
        manifest = json.loads((self.copy / common.EVIDENCE.relative_to(ROOT) / "manifest.json")
                              .read_text(encoding="utf8"))
        self.assertEqual(manifest["version"], common.VERSION)
        self.assertEqual(manifest["install_zip"]["sha256"],
                         common.sha(self.copy / common.INSTALL.relative_to(ROOT)))
        self.assertEqual(manifest["dev_zip"]["sha256"],
                         common.sha(self.copy / common.DEV.relative_to(ROOT)))

    def test_install_payload_matches_working_source(self):
        with zipfile.ZipFile(self.copy / common.INSTALL.relative_to(ROOT)) as archive:
            packaged = {name.removeprefix(common.PACKAGE + "/"): archive.read(name)
                        for name in archive.namelist()}
        self.assertEqual(packaged, {path.relative_to(common.SOURCE).as_posix(): path.read_bytes()
                                    for path in common.SOURCE.rglob("*") if path.is_file()})

    def test_artwork_change_is_caught_before_packaging(self):
        with tempfile.TemporaryDirectory() as temp:
            copy = Path(temp)
            copy_project(copy)
            (copy / common.SOURCE.relative_to(ROOT) / "thumbnail.png").write_bytes(b"edited")
            result = run_tool(copy / "tools/build.py", cwd=temp)
            self.assertEqual(result.returncode, 1)
            self.assertIn("thumbnail.png differs from assets/AA-logo.png", result.stderr)


if __name__ == "__main__":
    unittest.main()
