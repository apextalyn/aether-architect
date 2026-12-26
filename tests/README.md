# Factorio test harnesses

**English** · [Русский](README_RU.md)

Run commands from the repository root in an [isolated profile](../docs/BUILD.md#set-up-an-isolated-profile).
See the [build guide](../docs/BUILD.md#test-in-factorio) for commands, ZIP checks, and reports.

## Automated checks

| Check | Script in `tools/` | Coverage |
| --- | --- | --- |
| [Stability](game/stability.lua) | [`stability_check.py`](../tools/stability_check.py) | Remote argument checks, 2,000-machine limit, queue ownership, drill fields, cancellation, cleanup, heating, layout bounds, power, belts, and pipes |
| [Blueprints](game/blueprints.lua) | [`blueprint_check.py`](../tools/blueprint_check.py) | Export, reimport, input access, output labels, and optional planner checks |
| [External supply](game/external_supply.lua) | [`supply_check.py`](../tools/supply_check.py) | Production and delivery from placed blueprints in the base game and on Space Age planets |
| [Production planning](game/solver_material.lua) | [`solver_material_check.py`](../tools/solver_material_check.py) | Recipe choices, machine and surface effects, fluid boxes, fuel, returned ingredients, starter batches, and deposits with several products |
| [Co-product routing](game/material_ports.lua) | [`material_routing_check.py`](../tools/material_routing_check.py) | External supply and output after export and reimport |

- **Space Age** is required for stability and blueprint checks. Add `--locale en`
  or `--locale ru` to the blueprint check for graphical Sandbox tests of the
  planner, temporary surface ownership, player removal, and recipe choices.
- **Base game.** For supply checks, `--base-only` disables Space Age. Compare
  `cable-default` and `cable-explicit` at 300 copper cables/min to check the
  default and explicitly selected standard inserter.
- **Transport and shared outputs.** The [throughput cases](../docs/BUILD.md#check-transport-limits-and-shared-outputs)
  measure placed blueprints, including independent output belts and a small
  export from a production step that also feeds another target.
- **Test prototypes.** Planning tests use the current source and
  [test recipes](game/solver_material_data.lua). [Routing tests](../docs/BUILD.md#test-co-product-routing)
  require an install ZIP, its SHA-256, at least one `--case`, and a new `--out`
  path. For `item-full`, `item-partial`, `oil`, and `oil-variant`, also pass
  `--fixture-data tests/game/solver_material_data.lua`. Both checks run without Space Age.

Run `python tests/check_locales.py` to check both languages. The build and
offline suite include this check.

## Sandbox recovery

Run the [delivery checks](../docs/BUILD.md#check-delivery-after-a-reload)
with `blueprint_check.py` and `--locale en` or `--locale ru`. The runner
prepares a temporary mod copy and uses only the new profile's saves.

- [`--recovery blueprint`](game/planner_ui.lua) checks cancellation after
  reopening the planner. It waits for the factory and drill field jobs to
  finish and verifies exact, one-time delivery after each reload.
- [`--recovery book`](game/planner_mixed.lua) loads the
  [automatic selection recipes](game/material_network_data.lua), checks
  cancellation and retry, and verifies book contents, order, and planner
  settings after reloading.
