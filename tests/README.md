# Factorio test harnesses

**English** · [Русский](README_RU.md)

Run commands from the repository root. See the [build and test guide](../docs/BUILD.md)
for isolated profiles, command examples, and report formats.

## Automated checks

- [Stability](game/stability.lua) checks startup, the 2,000-machine limit
  per copy, queued jobs, cancellation, and cleanup after failures. It also
  checks staged drill fields, heating, layout bounds, and individual belt and
  pipe connections. Run `python tools/stability_check.py` with Space Age.
- [Blueprint checks](game/blueprints.lua) cover export and reimport, input
  placement and access, and output labels. Run `python tools/blueprint_check.py`
  with Space Age. Add `--locale en` or `--locale ru` to exercise the planner
  in graphical Sandbox, including temporary surface ownership, player
  removal, and recipe choices.
- [External supply](game/external_supply.lua) measures production and delivery
  from placed blueprints with standard material feeds. The
  [supply harness](../tools/supply_check.py) supports Space Age planets and
  the base game. With `--base-only`, the `cable-default` and `cable-explicit`
  cases compare the default and explicitly selected standard inserter at a
  target of 300 copper cables per minute.
- [Production planning](game/solver_material.lua) checks recipe selection,
  machine counts, material flows, chains that cannot start on their own,
  and deposits with multiple products. Run `python tools/solver_material_check.py`
  to test the current source without Space Age using
  [test prototypes](game/solver_material_data.lua).
- [Co-product routing](game/material_ports.lua) checks supply and output
  after blueprint export and reimport. The [routing harness](../tools/material_routing_check.py)
  runs without Space Age. Supply the install ZIP, its SHA-256, at least one
  `--case`, and a new report path with `--out`.
  The [build guide](../docs/BUILD.md#test-co-product-routing) includes
  commands for shared fluid networks, rotated connections, and an alternative
  recipe.

To check both localizations separately, run `python tests/check_locales.py`.
The build and offline suite run the same check.

## Sandbox templates

These templates exercise reopening the planner and retrieving finished
blueprints and books. The repository has no standalone runner for them.
`blueprint_check.py --locale` uses its own Sandbox checks.

Replace the placeholders before appending a template to a disposable copy
of `control.lua`.

- [Planner and blueprint recovery](game/planner_ui.lua) uses `__LOCALE__`,
  `__EXPECT_RECOVERY__`, and `__CHECKPOINT_RELOAD__`. The mining recovery
  case still expects immediate delivery. In version 0.7.3, the test must
  wait for the queued drill field to finish before checking for a saved blueprint.
- [Mixed goals and blueprint books](game/planner_mixed.lua) uses
  `__MIXED_LOCALE__`, `__MIXED_RELOAD__`, and `__MIXED_AUTO_REPLAY__`.
  Setting `__MIXED_AUTO_REPLAY__` to `yes` also requires the
  [test recipes for automatic selection](game/material_network_data.lua).
