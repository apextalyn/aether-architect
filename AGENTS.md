# Aether Architect

This Factorio mod plans production chains for target output rates and generates blueprints. See the [README](README.md) for features. The mod source is in [src/aether-architect/](src/aether-architect/). [info.json](src/aether-architect/info.json) defines the version.

## Code map

`data.lua` registers the planner shortcut. `control.lua` connects game events and the remote interface to the generator. The remaining modules are in [scripts/](src/aether-architect/scripts/).

- `gui.lua` stores per-player settings and delivers blueprints. `jobs.lua` manages the queue and handles job cancellation. `book_presentation.lua` labels the finished book and its parts with goals, copies, and layout warnings.
- `pipeline.lua` handles planning (`solve`) and construction (`build`) for both the GUI and remote callers. `miner.lua` builds mining drill fields.
- `solver.lua` selects recipes and calculates machine counts and external input requirements. `material.lua` translates eligible planned co-product flows into physical item and fluid connections. `anatomy.lua` models item flows within a production block. `protos.lua` provides prototype data.
- `layout.lua` places rows and defines connection points. `router.lua` routes belts, `piper.lua` routes pipes, and `heat.lua` handles heating.
- `supply.lua` and `supply_belts.lua` set up external connections. `rate.lua` regulates output and reports limiting factors.
- `compact.lua` searches for alternative layouts. `verify.lua` checks each candidate after construction. `metrics.lua` evaluates layout geometry and routing.

## Generator invariants

- Enforce the same `pipeline.MAX_PLAN_MACHINES` limit for the GUI and for both direct and queued remote calls.
- Read production conditions from `plan_surface`. Use a separate, disposable `stamp_surface`: factory builds copy surface-wide properties to it, and the generator clears the build area.
- Advance one job per tick with a deterministic work budget. Preserve the queue in `storage.compact_jobs` across saves and loads. Remove the temporary build on cancellation or failure.
- Compact rebuilds and verifies the winning layout before export. If no candidate improves on Classic or final verification fails, fall back to the Classic reference layout if it is usable.
- Derive planning and generation from prototype data and game mechanics. Avoid special cases for individual recipes, resources, machines, planets, or mods. Use the failing recipe as a regression test and verify equivalent cases, including supported modded prototypes.

## Build and verification

Use Python 3.11+ from the repository root. Run `python tools/build.py --out ../aether-build` with a new output directory and `python -m unittest discover -s tests` for offline checks. The [build guide](docs/BUILD.md#build) covers output paths and test isolation.

After Lua changes, [compare LuaLS diagnostics](docs/BUILD.md#check-lua) and run the relevant [Factorio test harnesses](docs/BUILD.md#test-in-factorio). Use standard in-game production and transport mechanics when [measuring output](docs/BUILD.md#external-supply-and-throughput).

Maintain one set of documentation in American English. Keep the
[player guide](src/aether-architect/README.md) usable inside the mod ZIP
and the English and Russian in-game localizations in sync. Update the
[package file list](tools/package-files.txt) when adding or removing files
from either archive.

Check the rendered interface in both languages for alignment, spacing,
typography, and emphasis. Follow the [editorial style](docs/CONTRIBUTING.md#editorial-style)
and [screenshot rules](docs/CONTRIBUTING.md#screenshots) for public materials.

Use GitHub as the source for public materials. Write changes once in
[changelog.txt](src/aether-architect/changelog.txt). Generate GitHub notes
with [release verification](docs/BUILD.md#verify-a-release) outside the source tree.
[Publish](docs/CONTRIBUTING.md#prepare-a-release) only with approval.
Verify GitHub before uploading the same ZIP to the Mod Portal.
Never replace a published ZIP.
