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
- Derive production planning and blueprint generation from prototype data and game mechanics. Do not hardcode behavior for individual recipes, resources, machines, planets, or mods.
- Fix root causes with general solutions that work across equivalent production scenarios, including modded prototypes within supported mechanics. Avoid speculative abstractions.
- Use specific recipes as regression tests, not as special cases in production code. Verify that fixes generalize beyond the original failing scenario.

## Build and verification

Use Python 3.11+ from the repository root. Run `python tools/build.py --out ../aether-build` with a new output directory; the builder never replaces an existing directory. Run `python -m unittest discover -s tests` for offline checks in a temporary copy.

After Lua changes, [compare LuaLS diagnostics](docs/BUILD.md#check-lua) and run the relevant [Factorio test harnesses](docs/BUILD.md#test-in-factorio). Use standard in-game production and transport mechanics when [measuring output](docs/BUILD.md#external-supply-and-throughput).

Maintain one set of documentation in American English. Keep the
[player guide](src/aether-architect/README.md) usable inside the mod ZIP
and the English and Russian in-game localizations in sync. Update the
[package file list](tools/package-files.txt) when adding or removing files
from either archive.

GitHub is the source of truth for releases and public materials. For an
authorized release, commit and push the verified changes, publish the GitHub tag
and release with the installation ZIP, and verify the release before updating
the Factorio Mod Portal. Upload the identical ZIP and use the tagged repository's
descriptions, changelog, and screenshots. Verify both platforms after publishing.
Never replace a published ZIP with a different build of the same version.

Keep the interface visually balanced. Align corresponding controls and use
consistent spacing, typography, and emphasis in every locale. Check the
rendered layout in both English and Russian.

For published planner screenshots, show only the Aether Architect window. Crop
at the window's outer border and exclude the Factorio HUD, shortcut bar, minimap,
chat, and surrounding map. Capture English and Russian at the same scale and
size. Use fast transport belts and fast inserters for all public screenshots.
Factory examples may show the factory and its labels with the game HUD hidden.
Use the screenshot profile described in the build guide.

[CONTRIBUTING](docs/CONTRIBUTING.md) covers test isolation and editorial style. [changelog.txt](src/aether-architect/changelog.txt) tracks version history.
