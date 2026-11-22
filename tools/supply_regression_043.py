"""Check exported input geometry in Factorio using the 0.4.3 regression fixtures."""
import argparse
import base64
from collections import Counter
import json
import re
import shutil
import zipfile
import zlib

from common import DIST, EVIDENCE, INSTALL, MOD, ROOT, SOURCE, VERSION, check, run, sha
from factorio import add_factorio_option, fresh_profile, run_harness

REPORT = "supply-regression.json"
BASELINE = DIST / f"{MOD}_0.4.2.zip"
BASELINE_047 = DIST / f"{MOD}_0.4.7.zip"


def run_case(install, version, package=None, gui=False, locale=None):
    work, mods = fresh_profile(f"aa-display-{VERSION}-{version}" + (f"-gui-{locale}" if locale else "-gui" if gui else ""))
    if gui:
        folder = mods / SOURCE.name
        if package:
            with zipfile.ZipFile(package) as archive:
                archive.extractall(mods)
        else:
            shutil.copytree(SOURCE, folder)
        # The real GUI handlers need their own mod's storage and job owners.
        gui_file = folder / "scripts/gui.lua"
        text = gui_file.read_text(encoding="utf8").replace('player.print(', 'test_print(player, ')
        gui_file.write_text('''local function test_print(p, msg)
    log(serpent.line(msg))
    if storage.gui_test_locale then p.request_translation(msg) end
    p.print(msg)
end
''' + text, encoding="utf8")
        with (folder / "control.lua").open("a", encoding="utf8") as stream:
            stream.write('''
script.on_event(defines.events.on_string_translated, function(event)
    if storage.gui_test_locale then
        storage.gui_test_translations[#storage.gui_test_translations+1] = {
            result=event.result, translated=event.translated
        }
    end
end)
remote.add_interface("supply-gui-test", {
translations=function() return storage.gui_test_translations end,
create=function(player, target, rate, prefs, locale)
    local function inspect(el)
        if el.type=="label" or el.type=="button" or el.type=="checkbox" then
            player.request_translation(el.caption)
        end
        if el.type=="drop-down" then player.request_translations(el.items) end
        if el.tooltip and el.tooltip ~= "" then player.request_translation(el.tooltip) end
        for _,child in ipairs(el.children) do inspect(child) end
    end
    local handler = assert(script.get_event_handler(defines.events.on_gui_click))
    if locale and not storage.gui_test_locale then
        storage.gui_test_locale = locale
        storage.gui_test_translations = {}
        player.request_translations({
            {"shortcut-name.aether-autoprint-planner"},
            {"mod-name.aether-architect-autoprint"},
            {"mod-description.aether-architect-autoprint"}
        })
        gui.open(player)
        for _,button in ipairs(player.gui.screen["autoprint-frame"].buttons.children) do
            if button.tags.af=="solve" then
                handler{player_index=player.index,element=button}
                break
            end
        end
    end
    storage.ui[player.index] = {targets={{name=target,rate=tostring(rate),kind="item"}},prefs=prefs}
    gui.open(player)
    if locale then
        for _,button in ipairs(player.gui.screen["autoprint-frame"].buttons.children) do
            if button.tags.af=="solve" then
                handler{player_index=player.index,element=button}
                break
            end
        end
        inspect(player.gui.screen["autoprint-frame"])
    end
    for _,button in ipairs(player.gui.screen["autoprint-frame"].buttons.children) do
        if button.tags.af=="blueprint" then
            handler{player_index=player.index,element=button}
            local frame=player.gui.screen["autoprint-frame"]
            if locale and frame then inspect(frame.buttons) end
            return
        end
    end
    error("Create blueprint button not found")
end})
''')
    elif package:
        shutil.copy2(package, mods / package.name)
    else:
        shutil.copytree(SOURCE, mods / SOURCE.name)
    test = (ROOT / "tests/game/supply_regression_043.lua").read_text(encoding="utf8")
    report, engine_log, seconds, unchanged = run_harness(
        install, work, mods, mod_name=MOD, harness_name="supply-tests",
        harness_title="External input geometry", harness_dependency=f"{MOD} = {version}",
        test_source=test.replace("__MOD__", f"__{MOD}__").replace("__GUI__", str(gui).lower())
                        .replace("__LOCALE__", json.dumps(locale) if locale else "nil"),
        report_name=REPORT, ticks=200000, timeout=120 if locale else 600, graphical=gui, locale=locale)
    print(version, report.get("status"), round(seconds, 2), "seconds", flush=True)
    check(report.get("status") == "passed", report.get("error", repr(report)))
    check(unchanged, "disposable save was modified")
    report["wall_seconds"] = round(seconds, 2)
    if locale:
        report["scenario"] = "base/sandbox"
        validate_gui_locale(report, locale)
    else:
        report["source_save_unchanged"] = unchanged
    for row in report["cases"]:
        timing = re.search(rf'AA-GENERATION {row["name"]} Duration: ([\d.]+)ms', engine_log)
        if timing:
            row["generation_ms"] = float(timing[1])
    if package:
        report["package_sha256"] = sha(package)
    return report, work / "userdata/script-output"


def validate_gui_locale(report, locale):
    units, shortcut, fragments = {
        "ru": ({"/с", "/мин", "конвейеры"}, "Планировщик Aether Architect",
               ("чертёж готов", "шаг 0", "компоновку…", "добавьте хотя бы", "цикл./с")),
        "en": ({"/s", "/min", "belts"}, "Aether Architect planner",
               ("blueprint ready", "step 0", "compact layout…", "add at least", "crafts/s")),
    }[locale]
    translated = {row["result"] for row in report.pop("translations")}
    check(units | {"Aether Architect", shortcut} <= translated,
          f"{locale}: missing unit labels or brand")
    for fragment in fragments:
        check(any(fragment in text for text in translated if isinstance(text, str)),
              f"{locale}: missing translated text: {fragment}")
    for row in report["cases"]:
        label, description = row["label"], row["description"]
        check(label.startswith("Aether Architect:") and ("/мин" if locale == "ru" else "/min") in label,
              f"{locale}: unexpected blueprint label: {label}")
        check(description.startswith("Aether Architect: " + ("подведите" if locale == "ru" else "connect")),
              f"{locale}: unexpected blueprint description: {description}")
    report["translations"] = sorted(text for text in translated if isinstance(text, str))


def production(path):
    """Normalize the translation and entity numbers that move with the panels."""
    blueprint = json.loads(zlib.decompress(base64.b64decode(path.read_text()[1:])))["blueprint"]
    entities = [e for e in blueprint["entities"] if e["name"] != "display-panel"]
    x0 = min(e["position"]["x"] for e in entities)
    y0 = min(e["position"]["y"] for e in entities)
    locations = {e["entity_number"]: (e["name"], e["position"]["x"] - x0,
                                     e["position"]["y"] - y0) for e in entities}
    for e in entities:
        e["position"]["x"] -= x0
        e["position"]["y"] -= y0
        e.pop("entity_number")
        for port in e.get("tags", {}).get("aether_supplies", []):
            port.pop("display")
    wires = Counter(tuple(sorted(((locations[a], ac), (locations[b], bc))))
                    for a, ac, b, bc in blueprint.get("wires", []))
    return Counter(json.dumps(e, sort_keys=True) for e in entities), wires


def compare(current, files, previous, old_files):
    check(current["engine"] == previous["engine"], "engine version differs")
    check(sum(len(case["geometry_errors"]) for case in previous["cases"]) > 0,
          "geometry checks failed to reject the 0.4.2 display positions")
    by_name = {row["name"]: row for row in current["cases"]}
    for row in previous["cases"]:
        name = row["name"]
        now = by_name[name]
        bp = name + ".txt"
        check(production(files / bp) == production(old_files / bp),
              f"production entities or routes changed: {name}")
        for field in ("objects", "machines", "routing", "extensions_verified"):
            check(now[field] == row[field], f"{name}: {field} changed")
        now["production_identical_to_042"] = True
    current["baseline"] = previous
    for case in current["cases"]:
        print(case["name"], len(case["ports"]), "ports,", case["fallbacks"], "fallbacks")
    EVIDENCE.mkdir(exist_ok=True)
    (EVIDENCE / "supply-regression-043.json").write_text(
        json.dumps(current, indent=2, ensure_ascii=False), encoding="utf8")


def compare_047(current, files, previous, old_files):
    check(current["engine"] == previous["engine"], "engine version differs")
    names = {row["name"] for row in current["cases"]}
    check(names == {row["name"] for row in previous["cases"]}, "blueprint cases differ")
    hashes = {}
    for name in sorted(names):
        blueprint = f"{name}.txt"
        digest = sha(files / blueprint)
        check(digest == sha(old_files / blueprint), f"blueprint differs from 0.4.7: {name}")
        hashes[name] = digest
    print(f"{len(hashes)} blueprint exports are byte-identical to 0.4.7")
    return {"status": "passed", "engine": current["engine"], "space_age": current["space_age"],
            "current_sha256": current["package_sha256"],
            "baseline_sha256": previous["package_sha256"], "blueprints": hashes}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_factorio_option(parser)
    parser.add_argument("--package", action="store_true", help="test the built install ZIP")
    gui_options = parser.add_mutually_exclusive_group()
    gui_options.add_argument("--gui", action="store_true", help="also exercise GUI delivery in a disposable graphical game")
    gui_options.add_argument("--gui-only", action="store_true", help="run only the graphical GUI check")
    parser.add_argument("--compare-047", action="store_true",
                        help="compare the packaged exports byte for byte with 0.4.7")
    parser.add_argument("--locale", choices=("en", "ru"), help="run the GUI in Sandbox with this locale")
    args = parser.parse_args()
    if args.locale and not args.gui_only:
        parser.error("--locale requires --gui-only")
    if args.compare_047 and (not args.package or args.gui or args.gui_only):
        parser.error("--compare-047 requires --package and runs headless")
    package = INSTALL if args.package else None
    if args.gui or args.gui_only:
        gui, _ = run_case(args.factorio, VERSION, package, gui=True, locale=args.locale)
        EVIDENCE.mkdir(exist_ok=True)
        name = f"gui-{args.locale}-acceptance.json" if args.locale else "supply-gui.json"
        (EVIDENCE / name).write_text(json.dumps(gui, indent=2, ensure_ascii=False), encoding="utf8")
        if args.gui_only:
            return
    current, files = run_case(args.factorio, VERSION, package)
    if args.compare_047:
        previous, old_files = run_case(args.factorio, "0.4.7", BASELINE_047)
        report = compare_047(current, files, previous, old_files)
        EVIDENCE.mkdir(exist_ok=True)
        (EVIDENCE / "blueprints-acceptance.json").write_text(
            json.dumps(report, indent=2) + "\n", encoding="utf8")
    EVIDENCE.mkdir(exist_ok=True)
    (EVIDENCE / "supply-geometry.json").write_text(json.dumps(current, indent=2), encoding="utf8")


if __name__ == "__main__":
    run(main)
