# Factorio test harnesses

**English** · [Русский](README_RU.md)

Run commands from the repository root in an [isolated profile](../docs/BUILD.md#set-up-an-isolated-profile).
See the [build guide](../docs/BUILD.md#test-in-factorio) for commands, ZIP checks, and reports.

## Automated checks

| Check | Script in `tools/` | Coverage |
| --- | --- | --- |
| [Stability](game/stability.lua) | [`stability_check.py`](../tools/stability_check.py) | Startup, 2,000-machine limit, queued jobs, drill fields, cancellation, cleanup, heating, layout bounds, belts, and pipes |
| [Blueprints](game/blueprints.lua) | [`blueprint_check.py`](../tools/blueprint_check.py) | Export, reimport, input access, output labels, and optional planner checks |
| [External supply](game/external_supply.lua) | [`supply_check.py`](../tools/supply_check.py) | Production and delivery from placed blueprints in the base game and on Space Age planets |
| [Production planning](game/solver_material.lua) | [`solver_material_check.py`](../tools/solver_material_check.py) | Recipe choices, machine counts, flows, startup dependencies, and deposits with several products |
| [Co-product routing](game/material_ports.lua) | [`material_routing_check.py`](../tools/material_routing_check.py) | External supply and output after export and reimport |

- **Space Age** is required for stability and blueprint checks. Add `--locale en`
  or `--locale ru` to the blueprint check for graphical Sandbox tests of the
  planner, temporary surface ownership, player removal, and recipe choices.
- **Base game.** For supply checks, `--base-only` disables Space Age. Compare
  `cable-default` and `cable-explicit` at 300 copper cables/min to check the
  default and explicitly selected standard inserter.
- **Test prototypes.** Planning tests use the current source and
  [test recipes](game/solver_material_data.lua). [Routing tests](../docs/BUILD.md#test-co-product-routing)
  require an install ZIP, its SHA-256, at least one `--case`, and a new `--out`
  path. For `item-full`, `item-partial`, `oil`, and `oil-variant`, also pass
  `--fixture-data tests/game/solver_material_data.lua`. Both checks run without Space Age.

Run `python tests/check_locales.py` to check both languages. The build and
offline suite include this check.

## Sandbox templates

> Use a disposable save and profile. Both templates clear the player's
> inventory and replace planner data.

Replace the placeholders before appending one template to a temporary copy
of `control.lua`. Use `en` or `ru` for the locale and `true` or `false` for
recovery and reload flags. There is no standalone runner. The graphical
blueprint check has its own Sandbox tests.

- [Blueprint recovery](game/planner_ui.lua) uses `__LOCALE__`,
  `__EXPECT_RECOVERY__`, and `__CHECKPOINT_RELOAD__`. The mining case assumes
  immediate delivery. For 0.7.3 and later, move its saved-blueprint assertion
  to a later tick after the drill field job finishes in the test copy.
- [Mixed goals and blueprint books](game/planner_mixed.lua) uses
  `__MIXED_LOCALE__`, `__MIXED_RELOAD__`, and `__MIXED_AUTO_REPLAY__`.
  Set the last value to `yes` or `no`. For `yes`, include the
  [automatic selection recipes](game/material_network_data.lua).
