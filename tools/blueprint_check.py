"""Check blueprint geometry headlessly or exercise the localized planner in Sandbox."""
import argparse
import io
import json
import re
import zipfile

from common import INSTALL, MOD, PACKAGE, ROOT, VERSION, check, display, run, sha, sha_bytes
from factorio import (add_factorio_option, add_package_options, add_report_option, fresh_profile,
                      install_mod, read_package, run_harness, run_profile, write_report)
from supply_check import timing_stats

REPORT = "blueprints.json"


def gui_slice_stats(engine_log, name):
    samples = re.findall(rf'AETHER-ARCHITECT-TIMING {re.escape(name)}#s\d+-\S+ '
                         r'(?:Duration|Длительность): ([\d.]+)(?:ms|мс)', engine_log)
    return timing_stats([float(ms) for ms in samples]) if samples else None


def check_recovery(install, work, mods, locale, recovery):
    fixtures = ROOT / "tests/game"
    folder = mods / PACKAGE
    if recovery == "book":
        script, report_name = "planner_mixed.lua", "planner-mixed-ui.json"
        checkpoints = ("aether-mixed-book",)
        with (folder / "data.lua").open("ab") as stream:
            stream.write(b"\n" + (fixtures / "material_network_data.lua").read_bytes())
    else:
        script, report_name = "planner_ui.lua", "planner-ui.json"
        checkpoints = ("aether-pending-recovery", "aether-pending-mine")
    with (folder / "control.lua").open("a", encoding="utf8") as stream:
        stream.write("\n" + (fixtures / script).read_text(encoding="utf8").replace("__LOCALE__", locale))
    return run_profile(
        install, work, mods, report_name=report_name, timeout=120, locale=locale, checkpoints=checkpoints)


def check_blueprints(install, work, mods, locale, screenshot_profile):
    if locale:
        folder = mods / PACKAGE
        # The real GUI handlers need their own mod's storage and job owners.
        gui_file = folder / "scripts/gui.lua"
        text = gui_file.read_text(encoding="utf8").replace('player.print(', 'test_print(player, ')
        gui_file.write_text('''local function test_print(p, msg)
    log(serpent.line(msg))
    if storage.gui_test_locale then p.request_translation(msg) end
    if storage.gui_test_messages then
        storage.gui_test_messages[#storage.gui_test_messages+1] = msg[1] == "" and msg[2][1] or msg[1]
    end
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
local screenshot_profile=__SCREENSHOT_PROFILE__
local function frame_of(player)
    return player.gui.screen["aether-architect-frame"]
end
local function find_action(el, action, item)
    if el.tags.aether_action==action and (not item or el.tags.item==item) then return el end
    for _,child in ipairs(el.children) do
        local found=find_action(child,action,item)
        if found then return found end
    end
end
local function fire(player, action, event, value, item)
    local element=assert(find_action(frame_of(player),action,item),action)
    event=event or "on_gui_click"
    if value then element[value[1]]=value[2] end
    script.get_event_handler(defines.events[event]){player_index=player.index,element=element}
end
local function inspect(player, el)
    if (el.type=="label" or el.type=="button" or el.type=="checkbox") and el.caption ~= "" then
        player.request_translation(el.caption)
    end
    if el.type=="drop-down" then player.request_translations(el.items) end
    if el.tooltip and el.tooltip ~= "" then player.request_translation(el.tooltip) end
    for _,child in ipairs(el.children) do inspect(player, child) end
end
local function shot(player, name)
    game.take_screenshot{player=player,show_gui=true,force_render=true,path=name..".png"}
end
local function sentinel(player,name)
    local other=game.create_surface(name)
    other.generate_with_lab_tiles=true
    other.request_to_generate_chunks({0,0},1)
    other.force_generate_chunk_requests()
    return assert(other.create_entity{name="constant-combinator",position={2,2},force=player.force})
end
local function check_coal_recipe(player,st)
    local key="item/coal"
    local recipes=player.force.recipes
    local external=st.prefs.external
    st.prefs.external={["item/carbon"]=true,["item/sulfur"]=true,["fluid/water"]=true}
    fire(player,"target-elem","on_gui_elem_changed",{"elem_value",{type="item",name="coal"}})
    fire(player,"solve")
    local choice=assert(find_action(frame_of(player),"tree-recipe",key),"missing alternative to mining")
    assert(st.result.steps[1].kind=="mine" and #choice.tags.names==1 and choice.tags.names[1]=="coal-synthesis")
    recipes["chemical-plant"].enabled=false
    recipes["cryogenic-plant"].enabled=false
    fire(player,"tree-recipe","on_gui_selection_state_changed",{"selected_index",2},key)
    local step=st.result.steps[1]
    assert(step.recipe=="coal-synthesis" and step.machine_unavailable,"expected an unavailable fallback machine")
    local warning=frame_of(player)["planner-scroll"].children[1].results.children[1]
    assert(warning.caption[1]=="aether-architect.unavailable-machines"
        and warning.caption[2]=="[entity="..step.machine.."]","machine warning missing from preview")
    inspect(player,warning)
    storage.gui_test_messages={}
    fire(player,"blueprint")
    assert(storage.gui_test_messages[1]=="aether-architect.unavailable-machines","creation did not warn")
    storage.gui_test_messages=nil
    local owned=storage.scratch_surfaces[player.index]
    assert(jobs.of_player(player.index).args.stamp_surface==owned.index
        and owned~=storage.gui_test_collision.surface,"reused a foreign surface by name")
    fire(player,"compact-cancel")
    storage.gui_test_replaced=owned.name
    assert(game.delete_surface(owned))
    recipes["chemical-plant"].enabled=true
    recipes["cryogenic-plant"].enabled=true
    fire(player,"tree-recipe","on_gui_selection_state_changed",{"selected_index",1},key)
    assert(not st.prefs.recipe_for[key] and st.result.steps[1].kind=="mine","could not restore mining")
    st.prefs.external=external
end
local finished = jobs.owners.gui.finished
jobs.owners.gui.finished = function(job, built, bp, args)
    if storage.gui_test_messages then built.plan.routing_issues.belts = 1 end
    finished(job, built, bp, args)
end
remote.add_interface("aether-architect-gui-test", {
translations=function() return storage.gui_test_translations end,
messages=function()
    local messages = storage.gui_test_messages
    storage.gui_test_messages = nil
    return messages
end,
exercise=function(player, stage)
    if stage==1 then
        storage.gui_test_locale = player.locale
        storage.gui_test_translations = {}
        local removed=player.index+64
        storage.gui_test_sentinel=sentinel(player,"aether-architect-scratch-"..removed)
        storage.gui_test_collision=sentinel(player,"aether-architect-scratch-"..player.index)
        local pending={data="saved item"}
        storage.ui[removed]={pending_delivery=pending,prefs={unit="belt"}}
        script.get_event_handler(defines.events.on_player_left_game){player_index=removed}
        assert(storage.ui[removed].pending_delivery==pending,"disconnect lost saved item")
        script.get_event_handler(defines.events.on_player_removed){player_index=removed}
        assert(not storage.ui[removed],"removed player left planner state")
        storage.ui[removed]={targets={{kind="item",name="coal",rate="1"}}}
        script.get_event_handler(defines.events.on_player_created){player_index=removed}
        assert(not storage.ui[removed],"reused player index inherited old targets")
        player.request_translations({
            {"shortcut-name.aether-architect-planner"},
            {"mod-name.aether-architect"},
            {"mod-description.aether-architect"},
            {"aether-architect.segments-note", 2},
            {"aether-architect.debug-too-big", 10},
            {"aether-architect.rate-outlets-note", 1}
        })
        script.get_event_handler(defines.events.on_lua_shortcut){
            player_index=player.index,prototype_name="aether-architect-planner"}
        assert(frame_of(player), "shortcut did not open planner")
        inspect(player,frame_of(player))
        shot(player,"01-empty")
    elseif stage==2 then
        fire(player,"blueprint")
        local results=frame_of(player)["planner-scroll"].children[1].results
        assert(results.children[1].caption[1]=="aether-architect.err-no-targets","validation missing")
        inspect(player,results)
        fire(player,"target-add")
        fire(player,"target-add")
        fire(player,"target-remove")
        fire(player,"target-elem","on_gui_elem_changed",{"elem_value",{type="fluid",name="water"}})
        fire(player,"pref-unit","on_gui_selection_state_changed",{"selected_index",3})
        fire(player,"target-elem","on_gui_elem_changed",{"elem_value",{type="fluid",name="water"}})
        local rate=find_action(frame_of(player),"target-rate")
        assert(rate.parent["target-unit-1"].caption[1]=="aether-architect.unit-second")
        fire(player,"pref-unit","on_gui_selection_state_changed",{"selected_index",2})
        fire(player,"target-elem","on_gui_elem_changed",{"elem_value",{type="item",name="electronic-circuit"}})
        fire(player,"target-rate","on_gui_text_changed",{"text","0"})
        fire(player,"solve")
        assert(storage.ui[player.index].solve_error[1]=="aether-architect.err-invalid-target-rate")
        inspect(player,frame_of(player)["planner-scroll"].children[1].results)
        fire(player,"blueprint")
        assert(#remote.call("aether-architect","jobs")==0,"invalid goal enqueued")
        fire(player,"target-rate","on_gui_text_changed",{"text","120"})
        fire(player,"solve")
        local machine=assert(find_action(frame_of(player),"tree-machine"),"no machine choice")
        local recipe=machine.tags.recipe
        local machine_name=machine.tags.names[2] or machine.tags.names[1]
        local choice=machine.tags.names[2] and 3 or 2
        fire(player,"tree-machine","on_gui_selection_state_changed",{"selected_index",choice})
        local st=storage.ui[player.index]
        assert(st.prefs.machine_for[recipe]==machine_name and st.result,"machine override did not re-solve")
        local picker=assert(find_action(frame_of(player),"tree-recipe"),"no recipe choice")
        local key=picker.tags.item
        local chosen
        for _,step in ipairs(st.result.steps) do
            if step.item==key then chosen=step.recipe; break end
        end
        for i,name in ipairs(picker.tags.names) do
            if name==chosen then
                fire(player,"tree-recipe","on_gui_selection_state_changed",{"selected_index",i+1},key)
                break
            end
        end
        assert(chosen and st.prefs.recipe_for[key]==chosen and st.result,"recipe override did not re-solve")
        fire(player,"tree-recipe","on_gui_selection_state_changed",{"selected_index",1},key)
        local item=assert(find_action(frame_of(player),"tree-external"),"no external override").tags.item
        fire(player,"tree-external","on_gui_checked_state_changed",{"state",true},item)
        assert(st.prefs.external[item] and st.result.missing[item],"external input not reflected in plan")
        fire(player,"tree-external","on_gui_checked_state_changed",{"state",false},item)
        assert(not st.prefs.external[item] and not st.result.missing[item],"production not restored")
        fire(player,"target-elem","on_gui_elem_changed",{"elem_value",{type="item",name="battery"}})
        fire(player,"solve")
        local acid="fluid/sulfuric-acid"
        local acid_picker=assert(find_action(frame_of(player),"tree-recipe",acid),"no acid recipe choice")
        for i,name in ipairs(acid_picker.tags.names) do
            if name=="sulfuric-acid" then
                fire(player,"tree-recipe","on_gui_selection_state_changed",{"selected_index",i+1},acid)
                break
            end
        end
        assert(not st.result.missing[acid],"acid recipe did not restore production")
        fire(player,"tree-external","on_gui_checked_state_changed",{"state",true},acid)
        assert(st.prefs.external[acid] and st.result.missing[acid],"external fluid not reflected in plan")
        fire(player,"tree-external","on_gui_checked_state_changed",{"state",false},acid)
        assert(not st.prefs.external[acid],"fluid override could not be cleared")
        check_coal_recipe(player,st)
        fire(player,"target-elem","on_gui_elem_changed",{"elem_value",{type="item",name="electronic-circuit"}})
        fire(player,"settings")
        local settings=find_action(frame_of(player),"debug").parent
        assert(settings.visible,"settings did not open")
        local slot=settings["settings-groups"]
        if slot then -- older release ZIPs use a flat settings pane
            local groups=assert(slot.children[1],"no settings groups")
            local equipment=assert(groups.equipment,"no Equipment group")
            local plan=assert(groups["plan-options"],"no Plan options group")
            assert(find_action(equipment,"pref-belt") and find_action(equipment,"pref-inserter"),
                "missing equipment fields")
            assert(find_action(plan,"material-routing") and find_action(plan,"pref-segments")
                and find_action(plan,"pref-surplus"),"missing plan fields")
            assert(not find_action(frame_of(player),"settings").toggled,"settings should not be highlighted")
        end
        fire(player,"settings")
        assert(not settings.visible,"settings did not close")
        fire(player,"settings")
        assert(settings.visible,"settings did not reopen")
        fire(player,"pref-segments","on_gui_selection_state_changed",{"selected_index",2})
        assert(st.prefs.segments==2 and st.result==nil)
        assert(find_action(frame_of(player),"pref-segments").selected_index==2
            and find_action(frame_of(player),"debug").parent.visible,"settings changed across refresh")
        fire(player,"pref-segments","on_gui_selection_state_changed",{"selected_index",1})
        fire(player,"solve")
        assert(st.result,"preview missing before invalidation")
        script.get_event_handler(defines.events.on_player_changed_surface){player_index=player.index}
        assert(not st.result and st.preview_stale,"surface change kept a stale preview")
        fire(player,"solve")
        script.get_event_handler(defines.events.on_research_finished){research=player.force.technologies["automation"]}
        assert(not st.result and st.preview_stale,"research kept a stale preview")
        fire(player,"solve")
        st.preview_surface=-1
        gui.open(player)
        assert(not st.result and st.preview_stale,"reopened a preview for another surface")
        fire(player,"solve")
        storage.gui_test_messages={}
        jobs.owners.gui.cancelled({player_index=player.index},"configuration")
        assert(storage.gui_test_messages[1]=="aether-architect.build-cancelled-configuration"
            and not st.cancel_notice,"configuration cancellation was not reported")
        storage.gui_test_messages=nil
        if screenshot_profile then
            st.prefs.recipe_for={}
            st.prefs.machine_for={["electronic-circuit"]="assembling-machine-2",["copper-cable"]="assembling-machine-2"}
            st.prefs.external={["item/iron-plate"]=true,["item/copper-plate"]=true}
        end
        st.prefs.belt,st.prefs.inserter="fast-transport-belt","fast-inserter"
        gui.open(player)
        fire(player,"solve")
        assert(st.prefs.belt=="fast-transport-belt" and st.prefs.inserter=="fast-inserter")
        inspect(player,frame_of(player))
        shot(player,"02-plan-and-settings")
    elseif stage==3 then
        if game.surfaces[storage.gui_test_replaced] then return false end
        storage.gui_test_replacement=sentinel(player,storage.gui_test_replaced)
        fire(player,"settings")
        fire(player,"pref-layout","on_gui_selection_state_changed",{"selected_index",2})
        fire(player,"blueprint")
        local owned=storage.scratch_surfaces[player.index]
        assert(owned.valid and owned~=storage.gui_test_replacement.surface
            and owned~=storage.gui_test_collision.surface,"reclaimed a replaced or foreign surface")
        assert(not find_action(frame_of(player),"solve") and not find_action(frame_of(player),"blueprint"),
            "primary actions still visible while busy")
        assert(find_action(frame_of(player),"compact-cancel"),"missing compact cancellation")
        assert(not find_action(frame_of(player),"debug").enabled,"diagnostics enabled while busy")
        inspect(player,frame_of(player).buttons)
        shot(player,"03-compact-progress")
    elseif stage==4 then
        fire(player,"compact-cancel")
        for _,field in ipairs{"gui_test_sentinel","gui_test_collision","gui_test_replacement"} do
            assert(storage[field].valid,"foreign surface damaged: "..field)
            game.delete_surface(storage[field].surface)
            storage[field]=nil
        end
        assert(#remote.call("aether-architect","jobs")==0 and find_action(frame_of(player),"blueprint"),
            "cancel did not restore planner")
        fire(player,"pref-layout","on_gui_selection_state_changed",{"selected_index",1})
        fire(player,"settings")
        assert(find_action(frame_of(player),"debug").enabled,"diagnostics not restored after cancel")
        fire(player,"debug")
        assert(#remote.call("aether-architect","jobs")==1,"no diagnostic job")
    elseif stage==5 then
        if #remote.call("aether-architect","jobs")>0 then return false end
        storage.gui_test_owned=storage.scratch_surfaces[player.index]
        gui.remove_scratch(player.index)
        assert(frame_of(player) and not player.cursor_stack.valid_for_read,"diagnostics changed cursor")
        fire(player,"settings")
        for _=1,18 do fire(player,"target-add") end
        local pane=frame_of(player)["planner-scroll"]
        assert(pane.style.maximal_height<player.display_resolution.height/player.display_scale,
            "planner does not fit configured display height")
        shot(player,"04-long-list")
    else
        assert(not storage.scratch_surfaces[player.index] and not storage.gui_test_owned.valid,
            "owned scratch did not get removed")
        fire(player,"close")
    end
    return true
end,
create=function(player, name, target, rate, prefs, locale)
    local shortcut = assert(script.get_event_handler(defines.events.on_lua_shortcut))
    assert(prototypes.shortcut["aether-architect-planner"])
    assert(not player.gui.screen["aether-architect-frame"])
    shortcut{player_index=player.index, prototype_name="aether-architect-planner"}
    assert(player.gui.screen["aether-architect-frame"], "shortcut did not open planner")
    storage.ui[player.index] = {targets={{name=target,rate=tostring(rate),kind="item"}},prefs=prefs}
    gui.open(player)
    if locale then
        fire(player,"solve")
        inspect(player,frame_of(player))
    end
    if name=="partial" then storage.gui_test_messages = {} end
    fire(player,"blueprint")
    local job=jobs.of_player(player.index)
    if job then job.profile="gui-"..name end
    if locale and frame_of(player) then inspect(player,frame_of(player).buttons) end
end})
'''.replace("__SCREENSHOT_PROFILE__", "true" if screenshot_profile else "false"))
    test = (ROOT / "tests/game/blueprints.lua").read_text(encoding="utf8")
    return run_harness(
        install, work, mods, harness_name="supply-tests",
        harness_title="Blueprint geometry checks", harness_dependency=f"{MOD} = {VERSION}",
        test_source=(test.replace("__MOD__", f"__{MOD}__")
                     .replace("__LOCALE__", json.dumps(locale) if locale else "nil")
                     .replace("__SCREENSHOT_PROFILE__", "true" if screenshot_profile else "false")
                     .replace("__UI_SCALE__", "1" if screenshot_profile or locale != "ru" else "1.25")),
        report_name=REPORT, ticks=200000, timeout=120 if locale else 600, locale=locale,
        display=("1100x1000", 1) if screenshot_profile else None)


def run_check(install, package, locale, screenshot_profile=False, recovery=None):
    work, mods = fresh_profile(f"blueprints-{locale or 'geometry'}")
    if locale and package is not None:
        with zipfile.ZipFile(io.BytesIO(package)) as archive:
            archive.extractall(mods)
    else:
        install_mod(mods, package)
    if recovery:
        report, engine_log, seconds, unchanged = check_recovery(install, work, mods, locale, recovery)
    else:
        report, engine_log, seconds, unchanged = check_blueprints(install, work, mods, locale, screenshot_profile)
    check(report.get("status") == "passed", report.get("error", repr(report)))
    check(unchanged, "disposable save was modified")
    report.update(mod=MOD, version=VERSION, profile=display(work), wall_seconds=round(seconds, 2))
    if package is not None:
        report["package_sha256"] = sha_bytes(package) if locale else sha(mods / INSTALL.name)
    if locale:
        report["scenario"] = "base/sandbox"
    if not locale or recovery:
        report["source_save_unchanged"] = unchanged
    if recovery:
        return work, report
    if locale:
        validate_gui_locale(report, locale)
        output = work / "userdata/script-output"
        screens = ("01-empty", "02-plan-and-settings", "03-compact-progress", "04-long-list",
                   "planner-progress", "05-blueprint", "07-chemical-classic", "icons-classic", "icons-compact")
        if screenshot_profile:
            screens += ("factory-example",)
        for screenshot in screens:
            check((output / f"{screenshot}.png").stat().st_size > 1024, f"missing screenshot: {screenshot}")
        check((output / "aether-architect-debug.txt").stat().st_size > 1024, "missing diagnostic output")
        report["screenshots"] = [f"{name}.png" for name in screens]
    for row in report["cases"]:
        timing = re.search(rf'AA-GENERATION {row["name"]} Duration: ([\d.]+)ms', engine_log)
        if timing:
            row["generation_ms"] = float(timing[1])
        if locale:
            slices = gui_slice_stats(engine_log, row["name"])
            check(slices, f"missing GUI generation timings: {row['name']}")
            row["gui_generation_slices"] = slices
    return work, report


def validate_gui_locale(report, locale):
    units, shortcut, fragments = {
        "ru": ({"/с", "/мин", "конвейеры"}, "Планировщик Aether Architect",
               ("чертёж готов", "частичный чертёж", "Размещение машин", "Проверка вариантов…", "Добавьте продукт", "целевой выпуск больше нуля",
                "цикл./с", "· труба", "Ресурс и расход", "Число копий для общей цели: 2",
                ("лимит пробной сборки на копию фабрики: 10 машин", "предел для диагностики — 10"),
                "нет открытого рецепта", "Предупреждений о выходах: 1", "генерация отменена", "диагностика сохранена")),
        "en": ({"/s", "/min", "belts"}, "Aether Architect planner",
               ("blueprint ready", "partial blueprint", "Placing machines", "Testing layouts…", "Add a product", "positive target rate",
                "crafts/s", "· pipe", "Resource and consumption", "Copies for the total target: 2",
                ("test blueprints are limited to 10", "diagnostics are limited to 10"),
                "No crafting recipe is unlocked", "Outlet warnings: 1", "generation canceled", "diagnostics saved")),
    }[locale]
    translated = {row["result"] for row in report.pop("translations")}
    check(units | {"Aether Architect", shortcut} <= translated,
          f"{locale}: missing unit labels or brand")
    for fragment in fragments:
        alternatives = fragment if isinstance(fragment, tuple) else (fragment,)
        check(any(any(part in text for part in alternatives) for text in translated if isinstance(text, str)),
              f"{locale}: missing translated text: {fragment}")
    ready = "чертёж готов" if locale == "ru" else "blueprint ready"
    mining = (("Выходов на восточной стороне", "Выходов на востоке") if locale == "ru"
              else ("Outputs on the east edge", "East-side outputs"))
    compact = (("Площадь компактной схемы составляет", "Компактная компоновка занимает") if locale == "ru"
               else ("Compact footprint:", "Compact uses"))
    percent = r"\d+,\d %" if locale == "ru" else r"\d+\.\d%"
    check(any(any(prefix in text for prefix in compact) and re.search(percent, text) and text.count("×") == 2
              for text in translated if isinstance(text, str)), f"{locale}: missing layout comparison")
    for detail in (mining, compact):
        check(any(ready in text and any(part in text for part in detail) and text.count("Aether Architect:") == 1
                  for text in translated if isinstance(text, str)), f"{locale}: missing combined notification: {detail}")
    for row in report["cases"]:
        label, description = row["label"], row["description"]
        check(label.startswith("Aether Architect:") and ("/мин" if locale == "ru" else "/min") in label,
              f"{locale}: unexpected blueprint label: {label}")
        opening = (("Разместите",) if locale == "ru" else ("Place",)) if row["name"] == "gui-mining" else (
            ("Подведите", "Подключите") if locale == "ru" else ("Connect",))
        check(description.startswith(opening), f"{locale}: unexpected blueprint description: {description}")
        if row["name"] != "gui-mining":
            outputs = ("держите выходы свободными",) if locale == "ru" else ("keep the outputs clear", "keep outputs clear")
            check(any(text in description for text in outputs), f"{locale}: output instructions missing")
        if row["name"] == "gui-chemical-classic":
            total, copies, targets, estimates, instruction = {
                "ru": ("Общая цель 200/мин", "(копий: 2)",
                       ("Цель на одну копию: 100/мин.", "На копию: цель 100/мин."),
                       ("Оценка на одну копию:", "Оценка 100/мин."), "Число копий для общей цели: 2."),
                "en": ("Total target 200/min", "(place 2 copies)",
                       ("Target per copy: 100/min.", "Per copy: target 100/min."),
                       ("Estimated per copy:", "Estimated 100/min."), "Place 2 copies for the total target."),
            }[locale]
            check(total in label and copies in label, f"{locale}: unexpected segment title: {label}")
            check(any(text in description for text in targets) and any(text in description for text in estimates)
                  and instruction in description, f"{locale}: incomplete segment description: {description}")
    report["translations"] = sorted(text for text in translated if isinstance(text, str))



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_factorio_option(parser)
    add_report_option(parser)
    add_package_options(parser)
    parser.add_argument("--locale", choices=("en", "ru"), help="exercise the planner in graphical Sandbox")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--screenshot-profile", action="store_true",
                      help="capture matching 100 percent EN/RU layouts with fast belts and inserters")
    mode.add_argument("--recovery", choices=("blueprint", "book"),
                      help="test pending delivery across real Sandbox saves and reloads (requires --locale)")
    args = parser.parse_args()
    if args.screenshot_profile and not args.locale:
        parser.error("--screenshot-profile requires --locale")
    if args.recovery and not args.locale:
        parser.error("--recovery requires --locale")
    package = read_package(parser, args)
    work, report = run_check(args.factorio, package, args.locale, args.screenshot_profile, args.recovery)
    name = f"gui-{args.locale}-acceptance.json" if args.locale else "blueprints-acceptance.json"
    if args.recovery:
        name = f"recovery-{args.recovery}-{args.locale}.json"
    output = args.out or work / name
    write_report(output, report)
    print(f"Blueprints ({args.locale or 'geometry'}): {report.get('status')} · "
          f"{len(report['cases'])} cases · {report['wall_seconds']:.2f} s")
    print(f"Report: {display(output)}")


if __name__ == "__main__":
    run(main)
