# Contributing

**English** · [Русский](https://github.com/apextalyn/aether-architect/blob/main/docs/CONTRIBUTING_RU.md)

Open an [issue](https://github.com/apextalyn/aether-architect/issues) for a
bug or feature request. For a planner bug, include the mod and Factorio
versions, enabled mods, the surface, and the target products and rates.
A small blueprint string or the report from **Settings → Save diagnostics**
helps when it illustrates the problem. Review attachments before sharing.
Send security reports [privately](https://github.com/apextalyn/aether-architect/blob/main/docs/SECURITY.md).

Keep pull requests focused and include the checks you ran. The Factorio
mod lives in `src/aether-architect/`, the Python tooling in `tools/`, and
the tests in `tests/`.

## Build and test

Start with the [build guide](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#build) and run its offline checks.
It also covers [release verification](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#verify-a-release),
[isolated Factorio profiles](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#test-in-factorio),
[LuaLS diagnostics](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#check-lua), and
[queue timing comparisons](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#compare-queue-timings). Use the
[test harness inventory](https://github.com/apextalyn/aether-architect/blob/main/tests/README.md) to choose checks for the
behavior you changed.

## Remote interface

See [Remote builds](https://github.com/apextalyn/aether-architect/blob/main/src/aether-architect/README.md#remote-builds)
for arguments, job types, and result fields. Always use a separate,
disposable `stamp_surface`. Factory builds copy properties from
`plan_surface` to the whole `stamp_surface` and clear the build area. Do not
pass a live game surface, even if the build area is empty.

## Editorial style

Use plain, natural language. Say what happens and what the reader can do.
Keep technical detail where it helps the reader. Use descriptive names for
modules, functions, and variables. Keep identifiers that saves, interfaces,
or diagnostics rely on. Use comments to explain a constraint or decision.

English is the source of truth for all documentation. Update the English page
first, then translate it into Russian. Keep the same sections, facts, commands,
examples, links, captions, and limits. Do not add information absent from the
English version. Link to pages in the same language except for the language
switch or shared English-language references and publication artifacts.

Use the repository as the source of truth for public materials. Keep GitHub
and the Factorio Mod Portal consistent in descriptions, features, terminology,
screenshots, and release information. Adapt content to each platform without
changing its meaning. Publish the same installation ZIP on both platforms.
For an authorized release, publish the commit, tag, release notes, and verified
ZIP on GitHub first. Verify the tag and downloadable ZIP, then update the Mod
Portal from that release using the same ZIP, descriptions, and screenshots.
Verify the portal version and ZIP checksum against GitHub after publication.
If the checksums differ, investigate before publishing another version. Never
replace a published ZIP with a different build of the same version.
Keep shared sections in the same order. On the Mod Portal, let paragraphs
wrap naturally.

Use this sentence as the main English public description.

> Plan production in Factorio and generate factory blueprints from target rates.

Keep the English slogan **From production goals to factory blueprints.**
Introduce mining as an additional use. Use American English, sentence-case
headings, and consistent terms. Distinguish the total target, target per copy,
estimated output per copy, and measured output.

Use one page title and nest headings in order. Use the same section names,
list grammar, and indentation for the same kind of content. Match section
order in both guides and add sections only when they help the reader. Use
neutral, impersonal wording in Russian change summaries. Keep facts, dates,
measurements, and links. Write user guides as natural instructions.

Keep install, use, and example sections easy to scan. Use descriptive link
text and bold for visible controls. Keep the logo, social preview, and
existing badge row. When publishing a new version, update the release badge,
the pinned ZIP link, and the guide link for that version on both landing pages.
Use real gameplay screenshots with useful alt text and short captions. Crop
planner screenshots to the outer border of the Aether Architect window. Exclude
the Factorio HUD, shortcut bar, minimap, chat, and surrounding map. Factory
examples can show the factory and its labels with the game HUD hidden. Capture
both languages at the same scale and use a fast transport belt and fast
inserter. The screenshot profile is documented in the build guide. Keep
controls aligned and use consistent spacing, typography, and emphasis. Check
both English and Russian layouts. Update images when what they show changes. Check rendered pages and badges in
GitHub's light and dark themes. Keep credits and upstream attribution with
the work they describe.

Put player instructions and limits in the user guides and testing steps in the
build guide. Match both locales for meaning and use the exact button labels
in the guides. After a text change, check the affected EN/RU strings, exported
blueprint names and descriptions, and links. Update the guides, localization,
screenshots, and public copy where the change affects them.

### Release notes

Write the GitHub release notes in English, separately from the corresponding
changelog entry. Use the title `Aether Architect X.Y.Z`. Start with one
sentence about the player benefit, then use **What's changed** and
**Install and update**. Use **What's included** for a first release. Start
every bullet in the change or inclusion list with a past-tense verb, such as **Added**,
**Fixed**, or **Updated**. Under **Install and update**, use the shared
compatibility and install copy. Add update steps only for the versions they
affect. Link the ZIP attached to that release. Place version-specific update
notes after the shared install copy, followed by any remote API cautions.
Keep the title in the release title field. Use the notes to highlight what
matters to players and the changelog to keep the detailed record.

```markdown
This update makes factory connections easier to identify.

## What's changed

- Added markers for item and fluid outputs.

## Install and update

Requires Factorio 2.1. Space Age is optional.

To install this version manually, download the [vX.Y.Z mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/vX.Y.Z/aether-architect_X.Y.Z.zip), place it in your Factorio mods folder without extracting it, and enable **Aether Architect** in the Mods menu. Then open the planner from the shortcut bar.

For the latest published version, install or update Aether Architect through the in-game mod manager.
```

### Factorio changelog

Use the English [changelog.txt](https://github.com/apextalyn/aether-architect/blob/main/src/aether-architect/changelog.txt) as the
single changelog for the repository, the game, and the Mod Portal. Follow the
[Factorio changelog format](https://lua-api.factorio.com/latest/auxiliary/changelog-format.html)
and date each entry as `YYYY-MM-DD`. Keep the order **Features**, **Changes**,
**Bugfixes**, **Compatibility**, **Known limitations**. Include only relevant
categories. Start every entry with a past-tense verb. Explain player-facing
effects and retain significant limitations. Keep historical facts tied to
their version.

```text
---------------------------------------------------------------------------------------------------
Version: 0.6.1
Date: 2026-12-07
  Changes:
    - Added markers for item and fluid outputs.
```
