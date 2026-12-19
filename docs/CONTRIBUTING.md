# Contributing

Open an [issue](https://github.com/apextalyn/aether-architect/issues) for a bug or feature request. For a planner bug, include the mod and Factorio versions, enabled mods, the surface, and the target products and rates. A small blueprint string or the report from **Settings → Save diagnostics** helps when it illustrates the problem. Review attachments before sharing. Send security reports [privately](SECURITY.md).

Keep pull requests focused and include the checks you ran. The Factorio mod lives in `src/aether-architect/`, the Python tooling in `tools/`, and the tests in `tests/`.

## Build and test

From the repository root with Python 3.11 or later:

```sh
python tools/build.py --out ../aether-build
python -m unittest discover -s tests
```

The build writes the install ZIP, development ZIP, and checksum manifest to
`--out`, or to `dist/aether-architect/<version>/` if you omit it. In either
case the destination must not exist, even if it is empty; with `--out`, its
parent must already exist. Choose a new name for each build. To test an install
ZIP, pass `--package <path-to-zip> --package-sha256 <expected-sha256>` to the game
check. Use `install_zip.sha256` from that exact build's `manifest.json`. The
archive name and embedded version must match the checkout's `info.json`. A
mismatch stops the check before it creates a game profile. To retest a
published release, use a separate checkout at its tag and the original ZIP
and build manifest. Current source can differ even when the version is the
same. Use the harness options from the release checkout (`--help`) rather
than assuming it accepts the flags above. If it does not take a SHA-256
argument, compare the ZIP's checksum to the original manifest before running
it. In the current checkout, omitting the ZIP and SHA-256 flags makes the
blueprint, stability, and supply checks use the current source; the co-product
check requires a ZIP.

The build packages only source inputs listed in
[`tools/package-files.txt`](../tools/package-files.txt). Update the list when
adding or removing a file that belongs in an archive. The offline suite
builds in a temporary copy without Factorio.

For release verification, freeze the inputs in an approved checkout. See the
[PowerShell manifest example](BUILD_RU.md#проверка-релиза). The UTF-8 JSON
manifest must have no BOM and contain a `tree` array. Each entry gives the
repository-relative `path` with forward slashes, `mode` as `"100644"`, the byte
count in `bytes`, and the lowercase `sha256` of that file. Use the approved
lowercase SHA-256 of the manifest itself. The version must match `info.json`
and the first version in `changelog.txt`:

```sh
python tools/release_check.py --manifest ../source.json --manifest-sha256 "$APPROVED_SOURCE_SHA256" --version "$MOD_VERSION" --out ../verified-release
```

Set `APPROVED_SOURCE_SHA256` and `MOD_VERSION` before running the command.
The destination must be new, outside the source tree, and have an existing
parent. The command builds twice and retains one verified install ZIP,
`manifest.json`, and `reproducibility.json`. Keep published installers out of
developer and test build directories.

The build checks that the mod and repository licenses match. The manifest
reads the original archive checksum from [UPSTREAM.json](../src/aether-architect/UPSTREAM.json).
Retrieve the original AutoPrint Fixed archive from
`v0.6.0:vendor/autoprint-fixed_0.2.2.zip` in Git history.

Run all in-game checks in a separate Factorio profile. Use Sandbox or the
map editor for visual checks and the supplied harnesses for automated checks.
Keep the main profile, saves, and installed mods out of test runs. Game
reports default to the run's disposable profile. Use `--out <new-report.json>`
on the blueprint, stability, or supply harness to keep evidence elsewhere.
An existing report is never replaced. After Lua
changes, compare LuaLS diagnostics with the starting version of the affected
code. Use the in-game checks that cover the changed behavior. For queue timing
comparisons, test each candidate from its corresponding source checkout:
`perf_compare.py` rejects reports unless the tested Lua matches that checkout
byte for byte. Commands are in the [build and testing guide](BUILD_RU.md).

## Remote interface

See [the interface in control.lua](../src/aether-architect/control.lua) for
arguments and result fields. Use a separate, disposable `stamp_surface`, not a
live game surface. Factory builds copy surface-wide properties from
`plan_surface`, and generation clears the build area. Use `job_start_bundle`
for mixed placement. Queued calls return
a job ID first. Set `blueprint_out = false` for results without an exported
blueprint or book string. The job summary and any applicable bundle manifest
remain available to the completion callback.

## Editorial style

Use plain, natural language in English and Russian. Say what happens and
what the reader can do. Keep technical detail where it helps the reader.
Use descriptive names for modules, functions, and variables. Keep identifiers
that saves, interfaces, or diagnostics rely on. Use comments to explain a
constraint or decision.

Use the repository as the source of truth for all public materials. Keep
GitHub and the Factorio Mod Portal consistent in descriptions, features,
terminology, screenshots, and release information. Adapt content to each
platform without changing its meaning. Publish the same installation ZIP on
both platforms. Keep shared sections in the same order. On the Mod Portal,
let paragraphs wrap naturally.

Use this sentence as the main public description.

> Plan production in Factorio and generate factory blueprints from target rates.

Keep the slogan **From production goals to factory blueprints.** Introduce
mining as an additional use. Use American English, sentence-case headings,
and consistent terms. Distinguish the total target, target per copy,
estimated output per copy, and measured output.

Use one page title and nest headings in order. Use the same section names,
list grammar, and indentation for the same kind of content. Match section
order in both guides and add sections only when they help the reader.

In Russian lists of changes, describe the result
in neutral terms. Use forms such as **Добавлено**, **Исправлено**,
**Улучшено**, **Уточнены**, and **Обновлена**. Keep the facts, dates,
measurements, and links. Write user guides as natural instructions.

Keep install, use, and example sections easy to scan. Use descriptive link
text and bold for visible controls. Keep the logo, social preview, and
existing badge row. Update the release badge when publishing a new version.
Use real gameplay screenshots with useful alt text and short captions. Update
images when what they show changes. Check rendered pages and badges in
GitHub's light and dark themes. Keep credits and upstream attribution with
the work they describe.

Put player instructions and limits in the user guides and testing steps in the
build guide. Match both locales for meaning
and use the exact button labels in the guides. After a text change, check the
affected EN/RU strings, exported blueprint names and descriptions, and links.
Update the guides, localization, screenshots, and public copy where the
change affects them.

### Release notes

Prepare each GitHub release separately from the corresponding changelog entry.
Use the title `Aether Architect X.Y.Z`. Start with one sentence about the
player benefit, then use **What's changed** and **Install and update**.
Use **What's included** for a first release. Start every bullet in either
section with a past-tense verb, such as **Added**, **Fixed**, or **Updated**.
Under **Install and update**, use the shared compatibility and install copy.
Add update steps only for the versions they affect.
Keep the title in the release title field. Use the notes to highlight what
matters to players and the changelog to keep the detailed record.

```markdown
This update makes factory connections easier to identify.

## What's changed

- Added markers for item and fluid outputs.

## Install and update

Requires Factorio 2.1. Space Age is optional.

To install this version manually, place the release ZIP in your Factorio mods folder without extracting it. Enable Aether Architect in the Mods menu and open the planner from the shortcut bar.

For the latest version, install or update Aether Architect through the in-game mod manager.
```

### Factorio changelog

Use [changelog.txt](../src/aether-architect/changelog.txt) as the single
changelog for the repository, the game, and the Mod Portal.
Follow the [Factorio changelog format](https://lua-api.factorio.com/latest/auxiliary/changelog-format.html)
and date each entry as `YYYY-MM-DD`. Keep the order **Features**, **Changes**,
**Bugfixes**, **Compatibility**, **Known limitations**. Include only relevant
categories. Start every entry with a past-tense verb. Explain player-facing
effects and retain significant limitations. Keep historical
facts tied to their version.

```text
---------------------------------------------------------------------------------------------------
Version: 0.6.1
Date: 2026-12-07
  Changes:
    - Added markers for item and fluid outputs.
```
