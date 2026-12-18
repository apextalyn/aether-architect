# Contributing

Open an [issue](https://github.com/apextalyn/aether-architect/issues) for a bug or feature request. For a planner bug, include the mod and Factorio versions, enabled mods, the surface, and the target products and rates. A small blueprint string or the report from **Settings → Save diagnostics** helps when it illustrates the problem. Review attachments before sharing. Send security reports [privately](SECURITY.md).

Keep pull requests focused and include the checks you ran. The Factorio mod lives in `src/aether-architect/`, the Python tooling in `tools/`, and the tests in `tests/`.

## Build and test

From the repository root with Python 3.11 or later:

```sh
python tools/build.py
python -m unittest discover -s tests
```

The build writes the install ZIP, development ZIP, and checksum manifest under
`dist/aether-architect/<version>/`. It reads only
[`tools/package-files.txt`](../tools/package-files.txt). Update the list when
adding or removing a file that belongs in an archive. Unlisted local files
are not packaged. The offline suite builds in a temporary copy without Factorio.

For a release, pin an approved source manifest and its SHA-256. Run
`python tools/release_check.py --manifest <source.json> --manifest-sha256 <sha256>
--version <version> --out <new-directory>` to verify the source and build
twice. The output retains one verified install ZIP and its manifests.
Keep published installers out of developer and test build directories.

The build checks that the mod and repository licenses match. The manifest
reads the original archive checksum from [UPSTREAM.json](../src/aether-architect/UPSTREAM.json).
The original AutoPrint Fixed archive is available in Git history.

Run all in-game checks in a separate Factorio profile. Use Sandbox or the
map editor for visual checks and the supplied harnesses for automated checks.
Keep the main profile, saves, and installed mods out of test runs. Game
reports default to the run's disposable profile. Use `--out <new-report.json>`
on the blueprint, stability, or supply harness to keep evidence elsewhere.
An existing report is never replaced. After Lua
changes, compare LuaLS diagnostics with the starting version of the affected
code. Use the in-game checks that cover the changed behavior. Commands are
in the [build and testing guide](BUILD_RU.md).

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
