<p align="center">
  <img src="src/aether-architect/thumbnail.png" width="100" alt="Aether Architect logo">
</p>

<h1 align="center">Aether Architect</h1>

<p align="center">
  <strong>English</strong> · <a href="README_RU.md">Русский</a>
</p>

<p align="center">
  <em>From production goals to factory blueprints.</em><br>
  Plan production in Factorio and generate factory blueprints from target rates.
</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml"><img src="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml/badge.svg?branch=main&amp;event=push" alt="Offline CI on main"></a>
  <a href="https://github.com/apextalyn/aether-architect/releases/tag/v0.7.4"><img src="assets/release-badge.svg" alt="Release v0.7.4"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="Code license MIT"></a>
  <a href="#install"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Quick start</a> ·
  <a href="#example-factory">Example</a> ·
  <a href="src/aether-architect/README.md">Guide</a> ·
  <a href="src/aether-architect/README.md#remote-builds">API</a>
</p>

<p align="center">
  <a href="assets/screenshots/planner.png"><img src="assets/screenshots/planner.png" width="63%" alt="Planner set to 120 electronic circuits per minute with external copper and iron plates"></a>
  <a href="assets/screenshots/factory.png"><img src="assets/screenshots/factory.png" width="35%" alt="Copper cable assemblers above electronic circuit assemblers, with both plate inputs on the left"></a>
  <br>
  <em>120 electronic circuits per minute · Classic layout in Factorio Sandbox</em>
</p>

The planner uses unlocked recipes for your surface and prefers machines you
can craft. It warns you if a machine is unavailable. You can also plan drill
fields. The interface supports English and Russian.

## Install

Requires **Factorio 2.1**. Space Age is optional.

- **In game** — Open **Mods → Explore**, find [Aether Architect](https://mods.factorio.com/mod/aether-architect), and select **Install**.
- **Manual install** — Put the [v0.7.4 mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/v0.7.4/aether-architect_0.7.4.zip) in your Factorio mods folder without extracting it. Enable **Aether Architect** in **Mods → Manage**.
- **Update** — In **Mods → Updates**, select **Aether Architect** and choose **Update selected**.

> **Before updating from v0.7.3**, finish or cancel running builds. The update
> cancels unfinished jobs without restarting them. It keeps your targets,
> compatible settings, and any blueprints or books waiting for delivery.

[Release notes](docs/releases/0.7.4.md) ·
[Guide for v0.7.4](https://github.com/apextalyn/aether-architect/blob/v0.7.4/src/aether-architect/README.md) ·
[Changelog](src/aether-architect/changelog.txt)

## Use

1. Open **Aether Architect planner** from the shortcut bar. Choose a unit,
   select **Add product**, choose a product, and enter a target rate.
2. Choose equipment in **Settings** and select **Calculate**. Review recipes
   and machines. Mark ingredients you'll supply yourself as **External**.
3. Choose a **Layout** and select **Create blueprint**. Check the description
   for warnings and copy counts. Connect power and inputs, and keep outputs clear.

**Classic** builds the standard layout. **Compact** compares verified layouts.
If none offers a practical improvement, it uses **Classic** when available.

For multiple drill fields or a mix of mining and manufacturing, select
**Create blueprint book**. Place each field over its deposit and the factory
separately. Connect the layouts yourself.

[Placement and delivery](src/aether-architect/README.md#using-the-blueprint) ·
[Material routing](docs/MATERIAL_ROUTING.md) ·
[Diagnostics](src/aether-architect/README.md#diagnostics)

### Example factory

Use these settings to reproduce the screenshots.

| Setting | Value |
| --- | --- |
| Product | **Electronic circuit** · 120/min |
| Layout | **Classic** · **1 segment** · **Reserve** set to **Off** |
| Material routing | **Standard** |
| Equipment | **Fast transport belt** and **Fast inserter** |
| Machine | **Assembling machine 2** for copper cable and electronic circuits |
| External inputs | 3 copper plates/s at the upper input, 2 iron plates/s at the lower input |

Select **Calculate**, mark both plate types as **External**, and choose the
machines. Create and place the blueprint. The upper pair makes cable for
the circuit assemblers below.

**Measured output** — 120 circuits/min in Factorio 2.1.28 with and without
Space Age. After reimport and 20 in-game minutes of warm-up, production and
delivery matched the target over a 10-minute test.

## Development

[Contributing](docs/CONTRIBUTING.md) · [Build and test](docs/BUILD.md) ·
[Test harnesses](tests/README.md) · [Remote API](src/aether-architect/README.md#remote-builds)

> **Remote builds** require a separate, disposable `stamp_surface`. Factory builds
> copy properties from `plan_surface` to the entire `stamp_surface` and clear the
> build area. Never use a live game surface, even if the area is empty.

[Report a bug](https://github.com/apextalyn/aether-architect/issues) ·
[Report a security issue privately](docs/SECURITY.md)

## License

[MIT License](LICENSE) · Maintained by [apextalyn](https://github.com/apextalyn).

Based on [AutoPrint](https://mods.factorio.com/mod/autoprint) by edm and
[AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss.
Screenshots show Factorio game assets by Wube Software.
