# Factorio test harnesses

**English** · [Русский](README_RU.md)

See the [build and test guide](../docs/BUILD.md) for commands and report formats.

- `game/stability.lua` checks startup, the size limit, job lifecycle,
  failure cleanup, staged drill fields, heating, layout bounds, and individual
  belt and fluid connections.
- `game/blueprints.lua` checks reimport, input placement and access, and
  output labels. The Sandbox harness exercises the planner in English and
  Russian, including temporary surface ownership, player removal, and recipe choices.
- `game/external_supply.lua` measures output from placed blueprints with
  standard material feeds, including on Space Age planets. In the base game,
  `cable-default` and `cable-explicit` compare the default and explicitly
  selected standard inserter at 300 copper cables per minute.
- `python tools/solver_material_check.py` checks recipe selection, machine
  counts, and material flows using test prototypes without Space Age.
- `tools/material_routing_check.py` checks supply and output after blueprint
  export and reimport. The [build guide](../docs/BUILD.md#test-co-product-routing)
  lists the commands for a verified ZIP, a shared fluid network, rotated
  connections, and an alternative recipe.
- `game/planner_ui.lua` and `game/planner_mixed.lua` are templates for reopening
  the planner and retrieving finished blueprints and books. The first needs
  `__EXPECT_RECOVERY__` and `__CHECKPOINT_RELOAD__`; the second needs
  `__MIXED_LOCALE__`, `__MIXED_RELOAD__`, and `__MIXED_AUTO_REPLAY__`.
  Appending a template to `control.lua` leaves those parameters unset.
  `blueprint_check.py --locale` does not run these templates, and the
  repository has no separate command for them.

To check both localizations on their own, run `python tests/check_locales.py`
from the repository root. The build and offline suite run the same check.
