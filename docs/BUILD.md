# Build and test

[Build](#build) · [Release](#verify-a-release) · [Factorio](#test-in-factorio) ·
[LuaLS](#check-lua) · [Timings](#compare-queue-timings) ·
[Throughput](#external-supply-and-throughput) · [Routing](#test-co-product-routing)

## Build

Run the commands from the repository root with Python 3.11 or later. The
examples use PowerShell unless marked otherwise. Choose a new output directory
under an existing directory. Even an empty destination will stop the build.

```powershell
$buildOut = Join-Path ([IO.Path]::GetTempPath()) "aether-build-$(New-Guid)"
python tools/build.py --out $buildOut
```

The builder writes the install ZIP, development ZIP, and `manifest.json`
to the directory specified by `--out`. The default is `dist/aether-architect/<version>/`.
Keep published ZIPs separate from development and test builds.

- The install ZIP includes only files under `src/aether-architect/` from the
  [package file list](../tools/package-files.txt).
- The development ZIP includes every listed file and the install ZIP. Update
  the list when adding or removing files from either archive.
- The manifest records both ZIP checksums and the version from
  [info.json](../src/aether-architect/info.json). It copies `sha256` from
  [UPSTREAM.json](../src/aether-architect/UPSTREAM.json) to `upstream_sha256`.
  The original archive is in Git at `v0.6.0:vendor/autoprint-fixed_0.2.2.zip`.

The builder compares the mod and repository licenses, checks the PNG icon
headers and dimensions, and validates both localizations. Run the offline
suite before testing in Factorio.

```powershell
python -m unittest discover -s tests -v
```

The suite builds the mod in a temporary copy, checks both ZIPs, and rebuilds
from the extracted development archive. It checks release notes, versioned
downloads, and local links and headings in both archives. It also checks
literal `require` calls under `scripts` for missing modules and cycles.
Dynamic imports and other mods are outside this check.

The syntax test runs `luac -p` on the mod and the Lua files in `tests/game/`.
It looks for `luac5.2`, `luac52`, or `luac` on the PATH and verifies the
[Lua 5.2 version used by Factorio](https://lua-api.factorio.com/latest/auxiliary/libraries.html).
Without a compatible compiler, this test is marked **skipped**. Set `LUAC`
to the compiler path to require it. A missing or incompatible explicit
compiler fails the suite. GitHub Actions installs Lua 5.2 and sets `LUAC`.

### Verify a release

Use a separate checkout at the approved revision. From its root, run the
PowerShell example to create `source.json` from the
[package file list](../tools/package-files.txt). For each file, the `tree`
array records the repository-relative `path` with `/` separators, `mode`
set to `"100644"`, the size in `bytes`, and a lowercase `sha256`. The file
uses UTF-8 without a BOM.

```powershell
$releaseWork = Join-Path ([IO.Path]::GetTempPath()) "aether-release-$(New-Guid)"
New-Item -ItemType Directory -Path $releaseWork -ErrorAction Stop | Out-Null
$sourceManifest = Join-Path $releaseWork 'source.json'
$paths = Get-Content -LiteralPath 'tools/package-files.txt' -Encoding UTF8 -ErrorAction Stop
$tree = @(
    foreach ($path in $paths) {
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        $hash = Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop
        [ordered]@{
            path = $path
            mode = '100644'
            bytes = $file.Length
            sha256 = $hash.Hash.ToLowerInvariant()
        }
    }
)
$json = [ordered]@{ tree = $tree } | ConvertTo-Json -Depth 4 -Compress
[IO.File]::WriteAllText($sourceManifest, $json, [Text.UTF8Encoding]::new($false))
$hash = Get-FileHash -LiteralPath $sourceManifest -Algorithm SHA256 -ErrorAction Stop
$manifestSha256 = $hash.Hash.ToLowerInvariant()
git rev-parse HEAD
$manifestSha256
```

Keep the revision and `$manifestSha256` with the build. Run the following
commands in the same shell and checkout. The version must match `info.json`
and the first entry in `changelog.txt`. Choose a new `--out` directory outside
the source tree under an existing directory.

```powershell
$info = Get-Content -Raw -LiteralPath 'src/aether-architect/info.json' | ConvertFrom-Json
$modVersion = $info.version
$releaseOut = Join-Path $releaseWork 'verified-install'
python tools/release_check.py --manifest $sourceManifest `
    --manifest-sha256 $manifestSha256 --version $modVersion --out $releaseOut
```

For a POSIX shell, set `SOURCE_MANIFEST` to the path to the same `source.json`,
`SOURCE_MANIFEST_SHA256` to its recorded hash, and `MOD_VERSION` to the
version in `info.json`.

```sh
python tools/release_check.py --manifest "$SOURCE_MANIFEST" \
    --manifest-sha256 "$SOURCE_MANIFEST_SHA256" \
    --version "$MOD_VERSION" --out ../verified-release
```

The tool checks source bytes before and after two independent builds. It
compares both ZIPs and the manifest byte for byte, then saves the install ZIP,
`manifest.json`, `reproducibility.json` and `release-notes.md` in `--out`.
The [GitHub notes](CONTRIBUTING.md#release-notes) use the newest entry in the
frozen [Factorio changelog](../src/aether-architect/changelog.txt), the remote
build warning from the player guide, and requirements from `info.json`.
Review the rendered notes and check the tagged links before publication.
Never replace a published ZIP with a different build of the same version.

## Test in Factorio

Aether Architect runs in Factorio 2.1 with or without Space Age. Use
Factorio 2.1.24 or later in the 2.1 series for the tests. Choose a harness
from the [test inventory](../tests/README.md).

| Harness in `tools/` | Mod under test | Space Age | JSON report |
| --- | --- | --- | --- |
| `stability_check.py` | Source or ZIP | Enabled | `stability-acceptance.json` |
| `blueprint_check.py` | Source or ZIP | Enabled | `blueprints-acceptance.json` or `gui-<locale>-acceptance.json` |
| `blueprint_check.py --recovery` | Source or ZIP | Enabled | `recovery-<blueprint or book>-<locale>.json` |
| `supply_check.py` | Source or ZIP | Enabled unless you pass `--base-only` | `supply-<options>.json` |
| `solver_material_check.py` | Source only | Disabled | `userdata/script-output/solver-material.json` |
| `material_routing_check.py` | ZIP only | Disabled | Required `--out` path |

After the offline suite, GitHub Actions runs the solver, stability, and
blueprint geometry checks from source on Linux x64. It downloads the
[free headless build with Space Age](https://factorio.com/download) for
[2.1.28](https://factorio.com/get-download/2.1.28/headless/linux64) and checks
the [published SHA-256](https://factorio.com/download/sha256sums/) before
extraction. If the download is unavailable or the checksum differs, setup
fails and the game tests do not run. Documentation-only changes skip the
headless job. Graphical Sandbox and throughput checks run separately.

### Set up an isolated profile

The harnesses look for `bin/x64/factorio.exe` under
`C:\Program Files (x86)\Steam\steamapps\common\Factorio` on Windows and
`bin/x64/factorio` under `/opt/factorio` on Linux. For another installation,
pass `--factorio <directory>` or set `FACTORIO_ROOT`. A headless installation
works for the command-line tests. The `--locale` checks need a graphical
client in Sandbox.

For benchmarks, the runner creates a new map with seed `74028` and records
`map_gen_seed` in the report. Graphical Sandbox checks load a scenario.

Each run creates an isolated `aa-*` profile under `aether-architect` in the
system temporary directory. To change the root, set `AETHER_RUNTIME` to an
absolute path. Keep your main profile, saves, and installed mods out of test
runs. Use a disposable profile for manual Sandbox and map editor checks too.

```powershell
$env:AETHER_RUNTIME = 'D:\Factorio-dev\aether-architect'
```

The harnesses print the report path. The table lists default paths relative
to the profile. For `--out <new-report.json>`, choose a new file under an
existing directory. The solver harness always writes to its own profile and
does not accept `--out`.

### Select the build

To test an install ZIP, pass `--package <path-to-zip>` and
`--package-sha256 <expected-sha256>` together. Take the hash from
`install_zip.sha256` in that build's `manifest.json`. Before creating a
profile, the harness checks the hash and verifies that the archive name and
embedded mod name and version match the checkout's `info.json`. Omit both
flags to test the current source where supported.

To retest a published release, use a separate checkout at its tag, the
original ZIP, and that build's manifest. Source bytes can differ even with the
same version number. Check the options for that revision with `--help`.
In `v0.7.1`, for example, the blueprint, stability, and supply harnesses used
`--package` without an argument to load the ZIP from
`dist/aether-architect/0.7.1/`. If a harness does not accept
`--package-sha256`, verify the ZIP checksum before running it.

Use `$buildOut` from the [build example](#build) or set it to the directory
containing the selected ZIP and manifest. For a verified release, use
`$buildOut = $releaseOut`. Keep `$packageArgs` in the same PowerShell session
for the remaining examples. The last command checks the solver from source.

```powershell
$manifestPath = Join-Path $buildOut 'manifest.json'
$manifest = Get-Content -Raw -LiteralPath $manifestPath -Encoding UTF8 | ConvertFrom-Json
$package = Join-Path $buildOut $manifest.install_zip.name
$packageArgs = @('--package', $package, '--package-sha256', $manifest.install_zip.sha256)

python tools/stability_check.py @packageArgs
python tools/blueprint_check.py @packageArgs
python tools/solver_material_check.py
```

The stability harness checks the 2,000-machine limit, staged builds of
factories and drill fields, blueprint books, cancellation, and cleanup after
failures. It also checks heating failures on Aquilo and Compact footprint
comparisons with and without export. For successful single-layout
[remote builds](../src/aether-architect/README.md#remote-builds), queued
Classic and Compact jobs return a summary with `blueprint_out=false`.
Setting `blueprint_out=true` adds the blueprint string and entity count.
The job log marks recognized routing refusals and unavailable heat pipes
as `refused`. Unexpected exceptions appear as `bug`.

The blueprint harness checks export, reimport, placement, input access, and
output labels. The solver harness uses test prototypes to check recipe and
machine selection, machine counts, and material flows.

### Check the planner and capture screenshots

Run the graphical checks in both languages. When testing a ZIP, the harness
unpacks it in the isolated profile and adds test hooks to that copy.

```powershell
python tools/blueprint_check.py @packageArgs --locale en
python tools/blueprint_check.py @packageArgs --locale ru
```

The checks exercise the planner's handlers for target entry, unit and machine
changes, external supply, segments, cancellation, diagnostics, and blueprint
delivery. They also check player removal and ownership of temporary surfaces.
The English run uses 1280 × 900 at 100% scale and the Russian run uses
1024 × 768 at 125%. Screenshots go to `userdata/script-output/` in the
profile named in the report.

For matching public screenshots from the current source, use the screenshot
profile in both languages.

```powershell
python tools/blueprint_check.py --locale en --screenshot-profile
python tools/blueprint_check.py --locale ru --screenshot-profile
```

The profile uses a 1100 × 1000 viewport at 100% scale, a fast transport belt,
and a fast inserter. Take these two screenshots from each language's profile.

- `02-plan-and-settings.png` — Crop to the planner's outer border. Exclude
  the HUD, shortcut bar, minimap, chat, and map.
- `factory-example.png` — The [circuit factory](../src/aether-architect/README.md#example-factory)
  uses assembling machine 2 and external plates. The HUD is already hidden.

Compare the planner ([English](../assets/screenshots/planner.png), [Russian](../assets/screenshots/planner-ru.png))
and factory ([English](../assets/screenshots/factory.png), [Russian](../assets/screenshots/factory-ru.png))
at the same scale before updating the [cover](../assets/cover.webp) and
[social preview](../assets/social-preview.jpg).

### Check delivery after a reload

Use the graphical client with Space Age. These commands create disposable
Sandbox profiles and restart Factorio automatically. To test the install ZIP,
add `@packageArgs` from [Select the build](#select-the-build).

```powershell
foreach ($locale in 'en', 'ru') {
    python tools/blueprint_check.py --locale $locale --recovery blueprint
    python tools/blueprint_check.py --locale $locale --recovery book
}
```

The [recovery scenarios](../tests/README.md#sandbox-recovery) fill the test
inventory and keep the cursor occupied. The runner reloads each pending item
from its own save, checks that the save stays unchanged, and includes the
save hashes and results from all stages in the final report. A
`checkpoint` report alone is incomplete.

### Verify an upgrade

Use separate copies of saves made with the published 0.7.4 ZIP to check the
upgrade to 0.8.0. Keep the originals unchanged. Reloading the same version
tests queue recovery.

1. Leave a generation job unfinished. After loading with the new ZIP, verify
   the version change and one-time cancellation. For a remote build, check
   that the build area on the disposable surface is clean. Confirm that the
   planner leaves older surfaces alone if it cannot verify ownership.
   Review the targets, settings, and manual recipe choices. Start generation
   again and check the blueprint.
2. Leave a finished blueprint waiting for delivery with a full inventory and
   an occupied cursor. After the upgrade, make room or clear the cursor, open
   the planner, and select **Take blueprint**. Repeat with a finished book
   and **Take blueprint book**. In each case, verify that delivery happens
   exactly once and is not offered again when reopening the planner or
   reloading the save.

## Check Lua

For a separate diagnostic comparison, use [LuaLS](https://luals.github.io/)
and a Factorio 2.1 library from [Factorio Mod Tool Kit](https://github.com/justarandomgeek/vscode-factoriomod-debug).
If you already have the library, pass its output directory directly to
`luals_check.py`. Otherwise, generate it once from the same installation's
runtime and prototype docs. This example uses `fmtk` 2.1.9 on the PATH,
Factorio 2.1.28 and LuaLS 3.19.2.

```powershell
$docs = 'C:\Program Files (x86)\Steam\steamapps\common\Factorio\doc-html'
$api = '.runtime/dev-tools/factorio-api-2.1.28'
fmtk luals-addon --docs "$docs/runtime-api.json" --protos "$docs/prototype-api.json" $api
python tools/luals_check.py $api --luals .runtime/dev-tools/luals/bin/lua-language-server.exe
```

Omit `--luals` if `lua-language-server` is on the PATH. The command checks
the API series, uses Lua 5.2 and prints a fresh log directory. It preserves
the LuaLS exit code, including 1 for warnings or errors. Compare `check.json`
with the starting revision using the same LuaLS and definitions.

## Compare queue timings

Compare two successful [supply runs](#external-supply-and-throughput) with
`--queued`, the same mod version, harness, cases, and conditions. Select
production cases explicitly, such as `--case chemical100`. Planet defaults
include expected refusals like `blocked-recipe` that have no build timings.

Run each build from a checkout whose Lua files match the tested mod byte for byte.
`perf_compare.py` accepts only reports with `"source_matches_tested_lua": true`.
Use `--out before.json` and `--out after.json` for the two runs or substitute
the paths to their reports.

```powershell
python tools/perf_compare.py before.json after.json --require-same-outcome
```

The tool compares the recorded engine and mod versions, active mods, map
seed, scenarios, targets, surface effects, segment counts, settings, and
measurement periods. It shows timing changes by scenario and stage without
launching Factorio. With `--require-same-outcome`, it also requires identical
blueprint checksums, routing work, and average production and delivery over
the full measurement window, including delivery of any requested co-product.
Without the flag, these differences appear in `outcome_changes`. Check the
exact engine build, harness version, accuracy settings, actual supply rates,
and five delivery intervals separately.

## External supply and throughput

Use `$packageArgs` from [Select the build](#select-the-build).
The harness reimports each blueprint, feeds raw materials through the marked
inputs, and measures production and delivery separately. Without
`--mode`, it tests both Classic and Compact. Repeat `--case` to select several
cases for the same surface. A case unavailable on that surface stops the run.
Check `scenarios` for each requested case and mode.

```powershell
python tools/supply_check.py @packageArgs --case battery-chain `
    --measure-minutes 16 --accuracy --require-target

python tools/supply_check.py @packageArgs --case chemical100 --mode classic `
    --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py @packageArgs --case chemical100 --mode compact `
    --queued --measure-minutes 16 --accuracy --require-target

python tools/supply_check.py @packageArgs --planet vulcanus `
    --case molten-copper-export --case molten-iron-export-reuse `
    --measure-minutes 40 --accuracy --require-target
```

With `--queued`, both modes use the planner's generation queue. For each stage,
the report shows the median (P50), 95th percentile (P95), and maximum slice duration.
`wait_ms` measures elapsed time from the start of planning until the harness
receives the blueprint. The graphical tests report GUI timings separately.

Use `--planet` to select cases for Nauvis, Vulcanus, Fulgora, Gleba, or Aquilo.
For `casting-lava-reuse` on Vulcanus, use `--measure-minutes 60` to measure
the additional target of one stone brick per minute. On Aquilo, heating
towers feed the marked heat inlets. The harness checks temperatures and
thawing and confirms that the verifier rejects a missing inlet.

### Test the base game and God Module

`--base-only` disables the expansion mods and checks `active_mods` for
unexpected entries. Confirm `"space_age": false` in the report. The first
command runs both modes through the queue. The second runs Classic directly
to compare the default and explicitly selected standard inserter at
300 copper cables per minute.

```powershell
python tools/supply_check.py @packageArgs --queued --base-only `
    --case circuits --case chemical100 --accuracy --require-target

python tools/supply_check.py @packageArgs --base-only --mode classic `
    --case cable-default --case cable-explicit `
    --warmup-minutes 5 --measure-minutes 10 --accuracy --require-target
```

Run God Module separately. `--base-only` cannot be combined with `--planet`
or `--god-module`. The God Module case requires the original recipes on the
lab surface. Substitute the path to your local God Module ZIP.

```powershell
python tools/supply_check.py @packageArgs --queued --case god-module `
    --god-module "D:\Factorio-dev\god-module_0.2.18.zip" `
    --warmup-minutes 50 --measure-minutes 16 --accuracy --require-target
```

The `four-input-module`, `five-input-armor`, and `five-input-silo` cases check
all item inputs on standard recipes.

For a full-size factory, run the following check on its own. The harness
generates the chunks covered by the imported blueprint and its connections,
checks that all 2,000 electric furnaces were placed, and measures iron plates
at a target of 75,000/min. A large import can briefly pause the game.

```powershell
python tools/supply_check.py @packageArgs --queued --case smelt-limit `
    --warmup-minutes 4 --measure-minutes 5 --accuracy --require-target
```

### Check transport limits and shared outputs

Use the same inputs and time windows for both layouts. The first run tests
a single lane with standard inserters and a small shared export at 25% surface
productivity. The second covers parallel belts, independent products, reserve,
and segments. The last two give slow recipes time to fill their buffers.

```powershell
python tools/supply_check.py @packageArgs --queued --base-only `
    --case cable-lane --case productive-cable `
    --warmup-minutes 15 --measure-minutes 20 --accuracy --require-target
python tools/supply_check.py @packageArgs --queued `
    --case parallel-cable --case parallel-circuits --case parallel-metals `
    --case reserve-auto --case reserve-segments `
    --warmup-minutes 25 --measure-minutes 20 --accuracy --require-target
python tools/supply_check.py @packageArgs --queued `
    --case shared-inputs --case shared-circuits --case slow-processors `
    --warmup-minutes 45 --measure-minutes 40 --accuracy --require-target
python tools/supply_check.py @packageArgs --queued --case five-input-silo `
    --warmup-minutes 60 --measure-minutes 60 --accuracy --require-target
```

### Interpret the measurements

Allow belts and machine buffers to fill before measuring. The defaults are
20 in-game minutes of warm-up and 10 minutes of measurement. Set
`--warmup-minutes` and `--measure-minutes` to 1–60 minutes each. Keep the
warm-up duration the same across builds. For a quick diagnostic run, use
`--quick` instead of custom durations for 5 minutes of warm-up and 2 minutes
of measurement. Use a longer run to check steady output.

Use `--accuracy` to check rates and `--require-target` to fail the command
if any scenario fails. Use both to enforce these limits.

| Measurement | Requirement with `--accuracy` |
| --- | --- |
| Main product | Average delivery within ±5% of target and production at or above 95%. Stock from warm-up cannot replace production. |
| Delivery by interval | Minimum delivery in each of five equal intervals, allowing one batch at the boundary. `battery-chain` also checks the minimum without this allowance. |
| Batch size | At most 5% of the expected total. At one item per minute in batches of one, measure at least 20 minutes after warm-up. |
| Additional target | Average delivery within ±5% of that target. |

The harness measures delivery at marked outlets. An unmarked output fails
the case. For a second item target, compare `coproduct_per_minute` with
`coproduct.rate`. An internal consumer can fill its input belt before a small
surplus reaches the outlet. Record warm-up and steady output separately.
The exported blueprint
strings go to `userdata/script-output/` in the profile named in the report.

An isolated underground pipe pair can bring a fluid inlet inside the factory
when the usual approach is blocked. After reimport, check the marker, two
clear approach tiles, both ends of the pair, and fluid isolation.
The `battery-chain` case also checks isolation. To test it under Nauvis
conditions in the base game, use `--queued --base-only`. If you need a
specific supply rate, limit and record actual supply separately in the test
profile. The standard harness does not throttle petroleum gas to the planned
rate.

## Test co-product routing

See the [material routing reference](MATERIAL_ROUTING.md) for planner modes,
limits, and report fields. Measure output separately from planned flows.
Limit total supply across all inlets of a material and keep both the main and
marked surplus outlets clear.

`tests/game/material_ports.lua` and `tools/material_routing_check.py` reimport
the exported blueprint, meter inputs by game tick, and measure delivery.
If the run times out, increase `--guard` (default 130 seconds) or split the cases.

Use `$packageArgs` from [Select the build](#select-the-build). In `item-full`,
the factory covers demand internally and exports the surplus. In `item-partial`,
an external inlet supplies the shortfall. These two cases and both oil
variants require `--fixture-data`.

```powershell
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-$(New-Guid).json"
python tools/material_routing_check.py @packageArgs --out $report `
    --fixture-data tests/game/solver_material_data.lua `
    --case item-full --case item-partial --case oil --case oil-variant
```

Use the same ZIP to test a shared fluid network, rotated connections, and an
alternative recipe for an intermediate product. These cases load their own
test prototypes.

```powershell
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-network-$(New-Guid).json"
python tools/material_routing_check.py @packageArgs --out $report `
    --case fluid-many --case fluid-many-rotated --case recipe-intermediate
```

Without `--mode`, the harness tests Classic and Compact. The report separates
planned supply from actual intake, consumption, production, and delivery in
units per second. The defaults are 20 in-game minutes of warm-up and 10
minutes of measurement in five intervals. Change them with `--warmup` and
`--measure` (1–60 minutes each). The harness withdraws fluid only from
external tanks downstream of pumps. See the [material routing reference](MATERIAL_ROUTING.md)
for supported networks. Keep the report and ZIP SHA-256 for the build you test.

## Acceptance

Record the tested revision or install ZIP SHA-256, which checks passed, and
what remains unverified. Keep the relevant reports. There is no need to rerun
valid checks to prepare a summary.

A separate report file or ZIP is optional. To share results outside the team,
you can bundle a short `report.md` with the relevant reports. Include the
installer, its manifest, and an attachment checksum list (`SHA256.json`) only
when the recipient needs them. Omit working profiles, caches, saves, and
duplicates.
