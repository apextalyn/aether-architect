# Contributing

**English** · [Русский](https://github.com/apextalyn/aether-architect/blob/main/docs/CONTRIBUTING_RU.md)

[Report a problem](#report-a-problem) · [Build and test](#build-and-test) ·
[Remote API](#remote-interface) · [Style](#editorial-style) · [Release](#prepare-a-release)

## Report a problem

[Open an issue](https://github.com/apextalyn/aether-architect/issues) for bugs and feature requests.
[Report security vulnerabilities privately](https://github.com/apextalyn/aether-architect/blob/main/docs/SECURITY.md).

For a planner bug, include the following details.

- Factorio and Aether Architect versions, enabled mods, and surface
- Target products and rates, steps to reproduce, expected and actual results
- If helpful, a short blueprint string or a [diagnostic report](https://github.com/apextalyn/aether-architect/blob/main/src/aether-architect/README.md#diagnostics)
  from **Settings → Save diagnostics**. Review attachments before sharing.

## Build and test

Keep each pull request focused on one change. Describe the checks you ran
and their results. The mod is in `src/aether-architect/`, the Python tools
in `tools/`, and the tests in `tests/`.

| Change | Checks |
| --- | --- |
| All changes | [Build the mod and run the offline suite](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#build) |
| Lua code | [Compare LuaLS diagnostics](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#check-lua) and run the relevant [harnesses](https://github.com/apextalyn/aether-architect/blob/main/tests/README.md) in [isolated Factorio profiles](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#test-in-factorio) |
| Generation speed or scheduling | [Compare queue timings](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#compare-queue-timings) |
| Production rates | [Measure output in a placed factory](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#external-supply-and-throughput) |

## Remote interface

> **Remote builds** require a separate, disposable `stamp_surface`. Factory builds
> copy properties from `plan_surface` to the entire `stamp_surface` and clear the
> build area. Never use a live game surface, even if the area is empty.

See [Remote builds](https://github.com/apextalyn/aether-architect/blob/main/src/aether-architect/README.md#remote-builds)
for arguments, job types, and result fields.

## Editorial style

Write in plain language. Tell the reader what happens and what they can do.
Put player instructions and limits in the user guides and testing steps in
the build guide. Keep technical details that help the reader make a decision.

Choose descriptive names for modules, functions, and variables. Keep identifiers
that saves, interfaces, or diagnostics rely on. Use comments to explain a
constraint or decision.

### English and Russian

- Update the English version first. Translate the same sections, facts, commands,
  examples, captions, links, and limits into Russian in the same order. Add new
  information to the English original before translating it.
- Use American English and sentence case for headings. In Russian guides,
  address the reader directly. Use neutral, impersonal wording in Russian
  change summaries. Preserve dates, measurements, and links.
- Use one page title and nest headings in order. Keep section names, list
  structure, and indentation consistent. Choose descriptive link text.
  Link to pages in the reader's language except for the language switch,
  shared English references, and release materials.
- Put the exact names of controls in **bold**. After a text change, check the
  affected strings in both languages, exported blueprint names and descriptions,
  and links. Update any affected guides, localization files, screenshots,
  and public descriptions.

### Public descriptions

Use the following English description on both platforms.

> Plan production in Factorio and generate factory blueprints from target rates.

Keep the English slogan **From production goals to factory blueprints.**
Introduce mining as an additional use. Distinguish the total target, target
per copy, estimated output per copy, and measured output.

Keep features, terms, and screenshots consistent across GitHub and the
Factorio Mod Portal. Use `docs/releases/X.Y.Z-mod-portal.md` for a brief
overview of the mod and the current version. Link to the release notes and
changelog for details. Keep installation steps easy to scan and let
paragraphs wrap naturally.

Keep the logo, social preview, and badge row. For each new release, update
the release badge, installation ZIP link, and version-specific guide link on
both landing pages. Check the pages and badges in GitHub's light and dark
themes. Keep credits with the work they describe.

### Screenshots

Use the [screenshot profile](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#check-the-planner-and-capture-screenshots)
with a fast transport belt and a fast inserter. Capture both languages at
the same scale and size. Check control alignment, spacing, typography, and
emphasis in both interfaces.

- Crop planner screenshots to the outer border of the Aether Architect
  window. Exclude the Factorio HUD, shortcut bar, minimap, chat, and map.
- Show the factory and its labels with the HUD hidden in factory examples.

Use real gameplay screenshots with descriptive alt text and short captions.
Replace screenshots when the interface or example changes.

## Prepare a release

Use the repository as the source for public materials. For an authorized release,
follow these steps.

1. [Verify the release](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#verify-a-release) and
   [test the upgrade](https://github.com/apextalyn/aether-architect/blob/main/docs/BUILD.md#verify-an-upgrade).
2. Push the verified commit to `main` and wait for CI to pass. Publish the
   tag and GitHub release with the release notes and installation ZIP.
3. Check that the tag points to the verified commit. Download the ZIP from
   GitHub and compare its SHA-256 with the verified file.
4. Upload the identical ZIP to the Factorio Mod Portal. Use the description,
   changelog, and screenshots from the tagged revision.
5. Check the version and public pages on both platforms. Download the ZIP
   from the portal and compare its SHA-256 with the GitHub download.

If the checksums differ, investigate before publishing another version.
Never replace a published ZIP with a different build of the same version.

### Release notes

Write changes once in the English [Factorio changelog](../src/aether-architect/changelog.txt).
Cover the changes since the previous public release. Lead with the improvements
that matter most to players. Give test conditions for any measurements and
keep single-run results specific to the tested layout.

- Use the matching changelog entry as the sole source for `docs/releases/X.Y.Z.md`.
  Start with `## What's changed` or, for the first public release,
  `## What's included`. Copy every category as a `###` heading and each
  entry as a Markdown bullet. Preserve wording, punctuation, and order.
  Omit the version and date lines. Skip any separate summary.
- Keep installation requirements, upgrade steps, safety warnings, and remote
  API instructions under **Install and update**. Link to that version's ZIP
  using the template below.
- Set the GitHub title to `Aether Architect X.Y.Z` and use the entire Markdown
  file as the release body. Check the published categories and entries against
  the changelog, compare the body with the file, and test the installer link.
  For authorized corrections to published notes, edit the existing release
  body in place. Keep the tag and assets intact.

```markdown
## Install and update

Requires Factorio 2.1. Space Age is optional.

To install this version manually, download the [vX.Y.Z mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/vX.Y.Z/aether-architect_X.Y.Z.zip), place it in your Factorio mods folder without extracting it, and enable **Aether Architect** in the Mods menu. Then open the planner from the shortcut bar.

For the latest published version, install or update Aether Architect through the in-game mod manager.
```

The Mod Portal's **Changelog** tab reflects the file in the published ZIP.
For later editorial corrections, update the repository and GitHub notes
together. Link the portal description to the current notes and changelog.
Leave the released installer unchanged.

### Factorio changelog

Use the English [changelog.txt](https://github.com/apextalyn/aether-architect/blob/main/src/aether-architect/changelog.txt)
as the single changelog for the repository, the game, and the Mod Portal.
Follow the [Factorio changelog format](https://lua-api.factorio.com/latest/auxiliary/changelog-format.html)
and date each entry as `YYYY-MM-DD`.

Include only the relevant categories, in this order.

1. **Features**
2. **Changes**
3. **Bugfixes**
4. **Compatibility**
5. **Known limitations**

Start each entry with a past-tense verb. Explain the effect on players and
retain significant limitations. Keep historical facts tied to their version.

```text
---------------------------------------------------------------------------------------------------
Version: 0.6.1
Date: 2026-12-07
  Changes:
    - Added markers for item and fluid outputs.
```
