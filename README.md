<p align="center">
  <img src="src/aether-architect/thumbnail.png" width="100" alt="Aether Architect logo">
</p>

<h1 align="center">Aether Architect</h1>

<p align="center">
  <strong>English</strong> · <a href="README_RU.md">Русский</a>
</p>

<p align="center">
  <em>From production goals to factory blueprints.</em>
</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/releases/tag/v0.8.0"><img src="assets/release-badge.svg" alt="Release v0.8.0"></a>
  <a href="#install"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="Code license MIT"></a>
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

Plan production in Factorio and generate factory blueprints from target rates.
Choose one or more products. The planner uses unlocked recipes for your
surface, calculates machine counts and input rates, and flags equipment
you can't craft yet. You can also plan drill fields. The interface supports
English and Russian.

## Install

Requires **Factorio 2.1**. Space Age is optional.

- **In game** — Open **Mods → Explore**, find [Aether Architect](https://mods.factorio.com/mod/aether-architect), and select **Install**.
- **Manual install** — Put the [v0.8.0 mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/v0.8.0/aether-architect_0.8.0.zip) in your Factorio mods folder without extracting it. Enable **Aether Architect** in **Mods → Manage**.
- **Update** — In **Mods → Updates**, select **Aether Architect** and choose **Update selected**.

> **Updating from v0.7.4** — Finish any builds you want to keep. The update
> cancels unfinished jobs and keeps your targets, compatible settings, and
> blueprints or books awaiting delivery. Select **Calculate** and create a
> new blueprint or book to use the updated layouts. Existing factories stay
> as they are.

[Release notes](docs/releases/0.8.0.md) ·
[Guide bundled with v0.8.0](https://github.com/apextalyn/aether-architect/blob/v0.8.0/src/aether-architect/README.md) ·
[Changelog](src/aether-architect/changelog.txt)

## Use

1. Open **Aether Architect planner** from the shortcut bar. Choose a unit,
   select **Add product**, choose a normal-quality item or a fluid, and
   enter a positive rate.
2. Choose equipment in **Settings** and select **Calculate**. Review recipes
   and machines. Mark ingredients you'll supply yourself as **External**.
3. Choose a **Layout** and select **Create blueprint**. Check the description
   for warnings and copy counts. Connect each copy to power and supply the
   marked inputs. Keep the outputs clear.

**Classic** builds the standard layout. **Compact** compares factory layouts
by footprint, shape, equipment, and connections. If no verified alternative
improves on **Classic**, the planner uses the standard layout when available.
Measure output after the belts and machines fill.

For multiple drill fields or a mix of mining and manufacturing, select
**Create blueprint book**. Place each field over its deposit. Place the
factory separately and connect the layouts yourself.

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

**Measured output** — After blueprint reimport, the factory produced and
delivered 120 electronic circuits/min in Factorio 2.1.28 with and without
Space Age. Each test ran for 10 in-game minutes after a 20-minute warm-up.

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
