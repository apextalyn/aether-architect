"""Check blueprint geometry headlessly or exercise the localized planner in Sandbox."""
import argparse
import json
import re
import zipfile

from common import EVIDENCE, INSTALL, MOD, PACKAGE, ROOT, VERSION, check, display, run, sha
from factorio import add_factorio_option, fresh_profile, install_mod, run_harness

REPORT = "blueprints.json"


def run_check(install, package, locale):
    work, mods = fresh_profile(f"blueprints-{locale or 'geometry'}")
    if locale:
        folder = mods / PACKAGE
        if package:
            with zipfile.ZipFile(INSTALL) as archive:
                archive.extractall(mods)
        else:
            install_mod(mods, package=False)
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
remote.add_interface("aether-architect-gui-test", {
translations=function() return storage.gui_test_translations end,
create=function(player, target, rate, prefs, locale)
    local shortcut = assert(script.get_event_handler(defines.events.on_lua_shortcut))
    assert(prototypes.shortcut["aether-architect-planner"])
    assert(not player.gui.screen["aether-architect-frame"])
    shortcut{player_index=player.index, prototype_name="aether-architect-planner"}
    assert(player.gui.screen["aether-architect-frame"], "shortcut did not open planner")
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
            {"shortcut-name.aether-architect-planner"},
            {"mod-name.aether-architect"},
            {"mod-description.aether-architect"}
        })
        gui.open(player)
        for _,button in ipairs(player.gui.screen["aether-architect-frame"].buttons.children) do
            if button.tags.aether_action=="solve" then
                handler{player_index=player.index,element=button}
                break
            end
        end
    end
    storage.ui[player.index] = {targets={{name=target,rate=tostring(rate),kind="item"}},prefs=prefs}
    gui.open(player)
    if locale then
        for _,button in ipairs(player.gui.screen["aether-architect-frame"].buttons.children) do
            if button.tags.aether_action=="solve" then
                handler{player_index=player.index,element=button}
                break
            end
        end
        inspect(player.gui.screen["aether-architect-frame"])
    end
    for _,button in ipairs(player.gui.screen["aether-architect-frame"].buttons.children) do
        if button.tags.aether_action=="blueprint" then
            handler{player_index=player.index,element=button}
            local frame=player.gui.screen["aether-architect-frame"]
            if locale and frame then inspect(frame.buttons) end
            return
        end
    end
    error("Create blueprint button not found")
end})
''')
    else:
        install_mod(mods, package)
    test = (ROOT / "tests/game/blueprints.lua").read_text(encoding="utf8")
    report, engine_log, seconds, unchanged = run_harness(
        install, work, mods, harness_name="supply-tests",
        harness_title="External input geometry", harness_dependency=f"{MOD} = {VERSION}",
        test_source=test.replace("__MOD__", f"__{MOD}__").replace("__LOCALE__", json.dumps(locale) if locale else "nil"),
        report_name=REPORT, ticks=200000, timeout=120 if locale else 600, locale=locale)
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
        report["package_sha256"] = sha(INSTALL)
    report["mod"] = MOD
    report["version"] = VERSION
    report["profile"] = display(work)
    return report


def validate_gui_locale(report, locale):
    units, shortcut, fragments = {
        "ru": ({"/с", "/мин", "конвейеры"}, "Планировщик Aether Architect",
               ("чертёж готов", "шаг 0", "компоновку…", "добавьте хотя бы", "цикл./с", "— вход трубы")),
        "en": ({"/s", "/min", "belts"}, "Aether Architect planner",
               ("blueprint ready", "step 0", "compact layout…", "add at least", "crafts/s", "— pipe input")),
    }[locale]
    translated = {row["result"] for row in report.pop("translations")}
    check(units | {"Aether Architect", shortcut} <= translated,
          f"{locale}: missing unit labels or brand")
    for fragment in fragments:
        check(any(fragment in text for text in translated if isinstance(text, str)),
              f"{locale}: missing translated text: {fragment}")
    ready = "чертёж готов" if locale == "ru" else "blueprint ready"
    mining = "Выходов на востоке" if locale == "ru" else "East-side outputs"
    compact = "Компактная компоновка:" if locale == "ru" else "Compact layout:"
    for detail in (mining, compact):
        check(any(ready in text and detail in text and text.count("Aether Architect:") == 1
                  for text in translated), f"{locale}: missing combined notification: {detail}")
    for row in report["cases"]:
        label, description = row["label"], row["description"]
        check(label.startswith("Aether Architect:") and ("/мин" if locale == "ru" else "/min") in label,
              f"{locale}: unexpected blueprint label: {label}")
        check(description.startswith("Aether Architect: " + ("подведите" if locale == "ru" else "connect")),
              f"{locale}: unexpected blueprint description: {description}")
    report["translations"] = sorted(text for text in translated if isinstance(text, str))



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_factorio_option(parser)
    parser.add_argument("--package", action="store_true", help="test the built install ZIP")
    parser.add_argument("--locale", choices=("en", "ru"), help="exercise the planner in graphical Sandbox")
    args = parser.parse_args()
    report = run_check(args.factorio, args.package, args.locale)
    EVIDENCE.mkdir(parents=True, exist_ok=True)
    name = f"gui-{args.locale}-acceptance.json" if args.locale else "blueprints-acceptance.json"
    output = EVIDENCE / name
    output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf8")
    print(f"Blueprints ({args.locale or 'geometry'}): {report.get('status')} · "
          f"{len(report['cases'])} cases · {report['wall_seconds']:.2f} s")
    print(f"Report: {display(output)}")


if __name__ == "__main__":
    run(main)
