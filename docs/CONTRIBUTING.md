# Contributing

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
Put player instructions and limits in the [player guide](../src/aether-architect/README.md)
and testing steps in the [build guide](BUILD.md). Keep technical details that
help the reader make a decision.

Choose descriptive names for modules, functions, and variables. Keep identifiers
that saves, interfaces, or diagnostics rely on. Use comments to explain a
constraint or decision.

### Documentation and localization

- Maintain one version of the documentation in American English. Use one
  title per page, sentence case for headings, and descriptive links.
- Put the exact names of controls in **bold**. Keep dates, measurements,
  examples, and limits accurate when editing.
- For changes to in-game text, check the English and Russian strings,
  including exported blueprint names and descriptions. Update the affected
  guides, screenshots, and public descriptions.

### Public descriptions

Use the English `description` from [info.json](../src/aether-architect/info.json)
on GitHub and the Factorio Mod Portal.

Keep **From production goals to factory blueprints.** on the Mod Portal.
Introduce mining as an additional use. Distinguish the total target, target
per copy, estimated output per copy, and measured output.

Keep the portal overview focused on what the planner does and how to start.
Use the tagged guide and screenshots. Link to the [latest release](https://github.com/apextalyn/aether-architect/releases/latest)
and the portal's [Changelog](https://mods.factorio.com/mod/aether-architect/changelog)
for changes. The portal reads the changelog directly from the installation ZIP.

For each release, update the release badge and links to the ZIP and release
notes. In the player guide, link to the copy bundled with that version using
the release tag. Keep the logo, cover, and social preview current. Check the
README and badges in GitHub's light and dark themes at desktop and mobile
widths. Keep credits with the work they describe.

Use [the logo source](../assets/logo.svg) for the README, the 144 px mod
thumbnail, and the 64 px and 32 px planner shortcut icons.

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
2. Push the verified commit to `main` and wait for CI to pass. Use the version
   from `info.json` with a `v` prefix for both the tag and the GitHub title.
   Publish the [generated notes](#release-notes) and the verified installation ZIP.
3. Check that the tag points to the verified commit. Download the ZIP from
   GitHub and compare its SHA-256 with the verified file.
4. Upload the identical ZIP to the Factorio Mod Portal. Use the description,
   changelog, and screenshots from the tagged revision.
5. Check the version and public pages on both platforms. Download the ZIP
   from the portal and compare its SHA-256 with the GitHub download.

If the checksums differ, investigate before publishing another version.
Never replace a published ZIP with a different build of the same version.

### Release notes

Write changes once in [changelog.txt](../src/aether-architect/changelog.txt).
Cover player-visible changes since the previous public release, including
upgrade steps, compatibility limits and safety warnings specific to this
version. Lead with the most important changes. Give measurement conditions
and keep single-run results specific to the tested layout.

[Release verification](BUILD.md#verify-a-release) writes `release-notes.md`
beside the ZIP. Use it as the GitHub body. The generator groups features,
improvements, and other changes under `### Changes`, then includes **Bugfixes**,
**Compatibility**, and **Known limitations** in that order. It omits empty sections.

Review the rendered bullets, remote build warning, requirements, and distinction
between the mod ZIP and GitHub's source archives. Check the final line of links
to the tagged guide and the Mod Portal. Leave routine installation steps in the
guide and downloads in GitHub Assets. Correct the source and rerun verification
if needed. Compare the published body with the generated notes.

Keep generated notes outside the repository. The [GitHub and Mod Portal texts
for v0.6.0 through v0.8.0](https://github.com/apextalyn/aether-architect/tree/073879e725ad757460158862f5b34a1160e35782/docs/releases)
remain available in Git history.

### Factorio changelog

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
