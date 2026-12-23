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
  <a href="https://github.com/apextalyn/aether-architect/releases/tag/v0.7.3"><img src="assets/release-badge.svg" alt="Release v0.7.3"></a>
  <a href="#install"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="Code license MIT"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Play</a> ·
  <a href="#development">Development &amp; API</a>
</p>

<p align="center">
  <img src="assets/screenshots/planner.png" width="610" alt="Planner for 120 electronic circuits per minute, with Settings open and Material routing set to Standard">
  <br>
  <em>In-game planner</em>
</p>

The planner uses unlocked recipes and prefers machines you can build on your
current surface. It warns you if a plan needs a machine you cannot craft yet. Classic
builds the standard layout. Compact compares verified layouts and uses Classic
if it finds no practical improvement. The planner supports English and Russian.

## Install

Requires **Factorio 2.1**. Space Age is optional.

- **In game:** Open **Mods → Explore**, search for **Aether Architect**, and select
  **Install**. See the [Factorio Mod Portal](https://mods.factorio.com/mod/aether-architect).
- **Manually:** Download the [v0.7.3 mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/v0.7.3/aether-architect_0.7.3.zip),
  place it in your Factorio mods folder without extracting it, and enable the mod.

Before updating to v0.7.3, finish or cancel running builds. The update cancels
unfinished builds without restarting them. Goals, compatible settings, and finished
blueprints and books waiting for delivery stay available.

[v0.7.3 release notes](docs/releases/0.7.3.md) ·
[Guide for v0.7.3](https://github.com/apextalyn/aether-architect/blob/v0.7.3/src/aether-architect/README.md) ·
[Mod changelog](src/aether-architect/changelog.txt)

For remote builds in v0.7.3, always use a separate, disposable `stamp_surface`.
An empty area on a live surface is not enough. See the
[API guide](src/aether-architect/README.md#remote-builds).

## Use

1. Open **Aether Architect planner** from the shortcut bar. Add a product and
   its target rate.
2. In **Settings**, choose belts, inserters, or the number of segments. Select
   **Calculate** to review the plan. Recalculate if you change these settings.
3. Choose **Classic** or **Compact** and select **Create blueprint**. Place it,
   supply power, connect the marked inputs, and keep the outputs clear.

For several drill fields or mixed mining and manufacturing, select **Calculate**
and then **Create blueprint book**. Place the layouts separately and connect
the factory's marked inputs yourself. The planner builds drill fields over
several ticks. Exporting a large blueprint can still briefly pause the game.

The [player guide on `main`](src/aether-architect/README.md) covers placement,
shifted labels, and segmented plans. See [material routing details](docs/MATERIAL_ROUTING.md)
for routing modes and their limits.

### Example factory

<p align="center">
  <img src="assets/screenshots/factory.png" width="520" alt="Classic factory with marked input and output belts">
  <br>
  <em>Classic factory in Factorio Sandbox with a target of 120 electronic circuits per minute</em>
</p>

## Development

- [Contributing](docs/CONTRIBUTING.md) · [Build and test](docs/BUILD.md)
- [Remote builds API](src/aether-architect/README.md#remote-builds)
- [Report a bug](https://github.com/apextalyn/aether-architect/issues) · [Report a security issue](docs/SECURITY.md)

## License

Aether Architect is licensed under the [MIT License](LICENSE).

Maintained by [apextalyn](https://github.com/apextalyn). Aether Architect builds on
[AutoPrint](https://mods.factorio.com/mod/autoprint) by edm and
[AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss.
Screenshots show Factorio game assets by Wube Software.
