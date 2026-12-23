# Build and test

**English** · [Русский](BUILD_RU.md)

## Build

Run the build from the repository root with Python 3.11 or later. Choose a new
output directory. Command examples use PowerShell unless marked otherwise.

```powershell
$buildOut = Join-Path ([IO.Path]::GetTempPath()) "aether-build-$(New-Guid)"
python tools/build.py --out $buildOut
```

The builder checks that the mod license matches the repository license,
validates the icon PNG headers and dimensions, and checks both localizations.
It takes the version from `src/aether-architect/info.json` and the
`upstream_sha256` manifest field from
[UPSTREAM.json](../src/aether-architect/UPSTREAM.json). The original AutoPrint
Fixed archive is in Git history at `v0.6.0:vendor/autoprint-fixed_0.2.2.zip`.

The install ZIP, development ZIP, and checksum manifest go to `--out`, or
`dist/aether-architect/<version>/` if you omit it. The destination must not
exist, even if it is empty; if you use `--out`, its parent must exist. The
install ZIP contains only the files under the mod directory from the
[package file list](../tools/package-files.txt). The development archive
contains the full list and the install ZIP. Update the list when adding or
removing a file that belongs in an archive. Keep published installers out of
developer and test build directories.

Run the offline suite before starting Factorio checks:

```powershell
python -m unittest discover -s tests
```

It builds the mod in a temporary copy, checks the ZIP contents, and rebuilds
from the extracted development archive.

### Verify a release

From the root of a separate checkout at the approved revision, record the
exact files and bytes for the build. The PowerShell example creates
`source.json` from the [package file list](../tools/package-files.txt).
The `tree` array records each repository-relative `path` with forward slashes,
`mode` as `"100644"`, the byte count in `bytes`, and a lowercase `sha256`.
The file uses UTF-8 without a BOM.

```powershell
$releaseWork = Join-Path ([IO.Path]::GetTempPath()) "aether-release-$(New-Guid)"
New-Item -ItemType Directory -Path $releaseWork -ErrorAction Stop | Out-Null
$sourceManifest = Join-Path $releaseWork 'source.json'
$tree = @(
    foreach ($path in (Get-Content -LiteralPath 'tools/package-files.txt' -Encoding UTF8 -ErrorAction Stop)) {
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        [ordered]@{
            path = $path
            mode = '100644'
            bytes = $file.Length
            sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        }
    }
)
$json = [ordered]@{ tree = $tree } | ConvertTo-Json -Depth 4 -Compress
[IO.File]::WriteAllText($sourceManifest, $json, [Text.UTF8Encoding]::new($false))
$manifestSha256 = (Get-FileHash -LiteralPath $sourceManifest -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
git rev-parse HEAD
$manifestSha256
```

Keep the revision and `$manifestSha256` with the build. Run the next command
in the same shell and checkout. The version must match `info.json` and the
first entry in `changelog.txt`. Choose a new `--out` directory outside the
source tree with an existing parent.

```powershell
$modVersion = (Get-Content -Raw -LiteralPath 'src/aether-architect/info.json' | ConvertFrom-Json).version
$releaseOut = Join-Path $releaseWork 'verified-install'
python tools/release_check.py --manifest $sourceManifest --manifest-sha256 $manifestSha256 --version $modVersion --out $releaseOut
```

In a POSIX shell, set `SOURCE_MANIFEST_SHA256` to the recorded hash and
`MOD_VERSION` to the version in `info.json`. Point the command at the same
manifest:

```sh
python tools/release_check.py --manifest ../source.json --manifest-sha256 "$SOURCE_MANIFEST_SHA256" --version "$MOD_VERSION" --out ../verified-release
```

The tool checks source bytes before and after two independent builds. It
compares both archives and retains the install ZIP, `manifest.json`, and
`reproducibility.json` in `--out`. Do not replace a published ZIP with a new
build of the same version. Use the English [Factorio changelog](../src/aether-architect/changelog.txt)
for the repository, the game, and the Mod Portal. Prepare separate
[GitHub release notes](CONTRIBUTING.md#release-notes) from each entry.

## Test in Factorio

Aether Architect runs in Factorio 2.1 with or without Space Age. Use
Factorio 2.1.24 or later in the 2.1 series for the harnesses. The blueprint
and stability harnesses enable Space Age. The supply harness also enables it
unless you pass `supply_check.py --base-only`. The solver and co-product
harnesses always run without Space Age.

For a nondefault installation, pass `--factorio <directory>` or set
`FACTORIO_ROOT`. The harnesses use `bin/x64/factorio.exe` on Windows and
`bin/x64/factorio` on Linux. On Linux, the default root is `/opt/factorio`;
you can extract the official headless archive there. The
`blueprint_check.py --locale` check uses a graphical client in Sandbox.

To test an install ZIP with the current blueprint, stability, supply, or
co-product harness, pass `--package <path-to-zip>` and
`--package-sha256 <expected-sha256>` from that exact build's
`install_zip.sha256` in `manifest.json`. The archive name and embedded version
must match the checkout's `info.json`. A mismatch stops the check before it
creates a game profile. Without these flags, the blueprint, stability, and
supply harnesses use the current source; the co-product harness requires a ZIP.

To retest a published release, use a separate checkout at its tag, the
original ZIP, and that build's manifest. Source bytes can differ even when
the version number is the same. Use the harness options from that revision
(`--help`). For example, in `v0.7.1`, `--package` took no argument and
loaded the ZIP from `dist/aether-architect/0.7.1/` in the blueprint,
stability, and supply harnesses. When a harness does not accept
`--package-sha256`, verify the ZIP checksum before running it.

Each run creates a separate `aa-*` profile with its own mods, settings, and
save. Keep your main profile, saves, and installed mods out of test runs.
Use a disposable profile for manual Sandbox or map editor checks too. The
default root is `aether-architect` in the system temporary directory. To
change it, set `AETHER_RUNTIME` to an absolute path. The report records the
profile path. The blueprint, stability, and supply harnesses save their
report there unless you pass `--out <new-report.json>`. The co-product
harness requires `--out`. Use a new file under an existing directory; an
existing report is never replaced.

```powershell
$env:AETHER_RUNTIME = 'D:\Factorio-dev\aether-architect'
```

Use `$buildOut` from the build example, or point it at the directory
containing the selected ZIP and manifest:

```powershell
$manifest = Get-Content -Raw -LiteralPath (Join-Path $buildOut 'manifest.json') -Encoding UTF8 | ConvertFrom-Json
$package = Join-Path $buildOut $manifest.install_zip.name
$packageSha256 = $manifest.install_zip.sha256
python tools/stability_check.py --package $package --package-sha256 $packageSha256
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256 --locale ru
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256 --locale en
```

The stability harness checks the size limit, staged builds, cancellation,
and cleanup after failures. Queued Classic and Compact runs with
`blueprint_out=false` call the completion handler with a summary but no
blueprint string or entity count. With `blueprint_out=true`, the result
includes the exported blueprint. Expected routing rejections are reported as
`refused`; unexpected exceptions are reported as `bug`.

The blueprint harness checks export and reimport, placement, input access,
and output labels. Graphical runs use the real planner handlers in Sandbox.
They check goal entry, unit and machine changes, external supply, segments,
cancellation, diagnostics, and blueprint delivery. The English run uses
1280 × 900 at 100% scale, and the Russian run uses 1024 × 768 at 125%.
Screenshots go to `userdata/script-output/` under the profile in the report.
For matching public screenshots, run
`python tools/blueprint_check.py --locale en --screenshot-profile` and repeat with
`--locale ru`. The profile uses a 1100 × 1000 viewport at 100% scale, a fast
transport belt, and a fast inserter. The electronic-circuit example uses
assembling machine 2 and writes `factory-example.png` with the game HUD hidden.
Crop planner captures to the outer border of the Aether Architect window before
publishing. Exclude the Factorio HUD and surrounding map.
See the [test harness inventory](../tests/README.md) for the other checks.

### Verify an upgrade

Use separate copies of saves made with the published 0.7.2 ZIP to check the
upgrade to 0.7.3.

1. Leave a generation job unfinished. After loading with the new ZIP, check
   the version change and one-time cancellation. Check that the remote
   build area is clean and that the planner leaves older surfaces alone
   when it cannot verify ownership. Check the goals, settings, and manual
   recipe choices. Start generation again and check the blueprint.
2. Leave a finished blueprint waiting for delivery with a full inventory and
   an occupied cursor. After the upgrade, make room or clear the cursor, open
   the planner, and select **Take blueprint**. Repeat with a finished book
   and **Take blueprint book**. In each case, verify that delivery happens
   exactly once and is not offered again when reopening the planner or
   reloading the save.

Do not change the original saves. Reloading without a version change checks
queue recovery, not an upgrade.

## Check Lua

This example is for Windows. LuaLS and the API definitions are not included
in a fresh checkout. Set them up under `dev-tools/` inside `AETHER_RUNTIME`,
or under `aether-architect` in the system temporary directory if the variable
is unset. The example uses Lua 5.2, `dev-tools/luals/bin/lua-language-server.exe`,
and the Factorio 2.1.24 API definitions in `dev-tools/factorio-api-2.1.24/`.
Use the same LuaLS and definitions for both revisions. From the repository
root:

```powershell
$aetherRuntime = if ($env:AETHER_RUNTIME) { $env:AETHER_RUNTIME } else {
    Join-Path ([IO.Path]::GetTempPath()) 'aether-architect'
}
$dev = (Resolve-Path -LiteralPath (Join-Path $aetherRuntime 'dev-tools')).Path
$mod = (Resolve-Path -LiteralPath 'src/aether-architect').Path
$api = (Resolve-Path -LiteralPath (Join-Path $dev 'factorio-api-2.1.24')).Path
$log = Join-Path $dev 'luals-log'
New-Item -ItemType Directory -Force -Path $log | Out-Null
$config = Join-Path $log 'check-config.json'
$luaConfig = @{ 'runtime.version' = 'Lua 5.2'; 'workspace.library' = @($api); 'workspace.checkThirdParty' = $false } |
    ConvertTo-Json
[IO.File]::WriteAllText($config, $luaConfig, [Text.UTF8Encoding]::new($false))
& "$dev/luals/bin/lua-language-server.exe" "--check=$mod" "--configpath=$config" "--logpath=$log" "--metapath=$dev/luals-meta" --checklevel=Warning --check_format=json
```

LuaLS writes `check.json` in `dev-tools/luals-log/` and exits with status 1
when it reports diagnostics at the selected threshold. Compare the diagnostics
against the starting revision of the affected Lua code. The command resolves
the library paths at run time, so you can rerun it after moving the directory.

## Compare queue timings

To measure a change without changing the blueprint, compare two successful
`--queued` [supply runs](#external-supply-and-throughput) of the same mod
version with the same harness, cases, and conditions. Run each candidate from
a checkout whose Lua files match the tested mod byte for byte. This matters
even for different builds with the same version number.
`perf_compare.py` only accepts reports with `"source_matches_tested_lua": true`.
Check the engine build, input rates, harness settings, and accuracy checks
separately:

```powershell
python tools/perf_compare.py before.json after.json --require-same-outcome
```

The flag checks the exported blueprint, routing work, and average production
and delivery over the full measurement window. It does not compare the five
delivery intervals or the actual input rates. Check the underlying reports if
they matter for the conclusion. Without the flag, differences in those
checked fields appear in `outcome_changes`. This command does not launch
Factorio.

## External supply and throughput

To test the ZIP, use `$package` and `$packageSha256` from the
[Factorio test example](#test-in-factorio).

```powershell
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case battery-chain --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case chemical100 --mode classic --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case chemical100 --mode compact --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --planet vulcanus --case molten-copper-export --case molten-iron-export-reuse --measure-minutes 40 --accuracy --require-target
```

Without `--package` and `--package-sha256`, the harness runs the current
source. Without `--mode`, it checks Classic and Compact. Use `--planet` to run
the cases on the selected planet. Cases are available for Nauvis, Vulcanus,
Fulgora, Gleba, and Aquilo. Use `--measure-minutes 60` to measure the
co-produced stone bricks on Vulcanus.

With `--queued`, both modes use the planner's generation queue. The report
gives queue wait and work-slice durations, including median (P50), P95, and
maximum by stage. This run is headless; the graphical harness reports slice
durations separately. `--base-only --case circuits` checks the base game.
With `--case god-module --god-module <ZIP>`, the harness checks the original
God Module recipes in a new profile. Use `--warmup-minutes 50 --measure-minutes 16`
for that chain. The `four-input-module`, `five-input-armor`, and
`five-input-silo` cases check every item input on standard recipes.

To test an install ZIP in both queued modes without expansions and with God
Module, run the following. Substitute the path to your local God Module ZIP.

```powershell
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --queued --base-only --case circuits --case chemical100 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --base-only --case cable-default --case cable-explicit --mode classic --warmup-minutes 5 --measure-minutes 10 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --queued --case god-module --god-module "D:\Factorio-dev\god-module_0.2.18.zip" --warmup-minutes 50 --measure-minutes 16 --accuracy --require-target
```

With `--base-only`, the harness disables the expansion mods explicitly and
checks the expected `active_mods` set. The report must show `"space_age": false`.

Raw materials enter through the marked inputs, and output is measured at the
normal outlets. After warm-up, the report shows output over five equal
intervals. Warm-up defaults to 20 in-game minutes. Complex factories may
need longer while belts and machine buffers fill. Use `--warmup-minutes` to
measure steady output and compare builds using the same warm-up duration.

`--accuracy` requires actual delivery within ±5% of the target and production
at or above 95% of the target: stock accumulated before measurement does not
replace production. The harness also checks all five delivery intervals, with
allowance for one batch at an interval boundary. Extend the measurement if one
batch exceeds 5% of the expected total. For one item per minute in batches of
one, measure at least 20 minutes after warm-up.

`--quick` is useful for diagnosis but does not replace a steady-output check.
`--require-target` makes the command fail if any case fails.
The `battery-chain` case also checks fluid-network isolation. On Aquilo, heat
enters through marked heat inputs, and the harness checks temperature,
thawing, and the response to a missing input. The exported blueprint strings
go to `userdata/script-output/` under the profile in the report.

An external fluid inlet need not be at the factory boundary. If the normal
approach is blocked, an isolated underground pair can bring the inlet inside
the footprint. After reimport, check the marker, two clear approach tiles,
both ends of the underground pair, and fluid isolation. For `battery-chain` on
Nauvis, check both modes with `--queued --base-only`. If the test requires
a particular input rate, limit and record actual supply separately in the
test profile. The standard harness reproduces connections and output, but
does not throttle petroleum gas to the planned rate.

## Test co-product routing

See the [material routing reference](MATERIAL_ROUTING.md) for planner modes,
limits, and report fields. Planned material flows are not measured output.
Limit total supply across all inlets of a material and keep both the main and
marked surplus outlets clear.

`tests/game/material_ports.lua` and `tools/material_routing_check.py` reimport
the exported blueprint, meter inputs by game tick, and measure external
withdrawal. Set the path to the install ZIP and manifest directory for the
build under test, following the [ZIP rules](#test-in-factorio):

```powershell
$releaseDir = 'D:\Factorio-dev\verified-install'
$manifest = Get-Content -Raw -LiteralPath (Join-Path $releaseDir 'manifest.json') -Encoding UTF8 | ConvertFrom-Json
$package = Join-Path $releaseDir $manifest.install_zip.name
$packageSha256 = $manifest.install_zip.sha256
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-$(New-Guid).json"
python tools/material_routing_check.py --package $package --package-sha256 $packageSha256 --fixture-data tests/game/solver_material_data.lua --out $report --case item-full --case item-partial --case oil --case oil-variant
```

This run covers full and partial item supply and two fluid variants. To test
a shared fluid network, rotated connections, and an alternative intermediate
recipe, run the following cases with the same ZIP. They do not need an
external test prototype file:

```powershell
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-network-$(New-Guid).json"
python tools/material_routing_check.py --package $package --package-sha256 $packageSha256 --out $report --case fluid-many --case fluid-many-rotated --case recipe-intermediate
```

Without `--mode`, the harness tests Classic and Compact. The report separates
planned and actual supply, production, and delivery. Defaults are 20 in-game
minutes of warm-up and 10 minutes of measurement in five intervals. Fluid is
withdrawn only from external tanks downstream of pumps. Historical results
in the [material routing reference](MATERIAL_ROUTING.md) describe the builds
tested at the time, not the current ZIP. Keep the report and ZIP SHA-256 for
the candidate you test.

## Acceptance

Record the tested revision or install ZIP SHA-256, which checks passed, and
what remains unverified. Keep the relevant reports and do not repeat valid
checks just to package the results.

Ordinary acceptance does not require a separate report file or ZIP. If the
results need to be sent outside the team, you can bundle a short `report.md`
with the relevant reports. Include the installer, its manifest, and an
attachment checksum list (`SHA256.json`) only when the recipient needs
them. Omit working profiles, caches, saves, and duplicates.
