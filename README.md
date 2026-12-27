<h1 align="center">
  <img src="src/aether-architect/thumbnail.png" width="84" alt="Aether Architect logo"><br>
  Aether Architect
</h1>

<p align="center">
  Plan production in Factorio and generate factory blueprints from target rates.
</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/releases/tag/v0.8.0"><img src="assets/release-badge.svg" alt="Release v0.8.0"></a>
  <a href="src/aether-architect/README.md#install"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="MIT License"></a>
</p>

<p align="center">
  <a href="assets/cover.webp"><img src="assets/cover.webp" width="100%" alt="Planner set to 120 electronic circuits per minute beside the factory it generated, with copper cable assemblers above the circuit assemblers"></a>
  <br>
  <em><a href="src/aether-architect/README.md#example-factory">120 circuits/min</a> · Classic layout</em>
</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/releases/download/v0.8.0/aether-architect_0.8.0.zip"><img src="assets/download.svg" width="244" alt="Download the mod ZIP"></a><br>
  <a href="https://mods.factorio.com/mod/aether-architect">Mod Portal</a> ·
  <a href="src/aether-architect/README.md#install">Install and update</a>
</p>

In **Factorio 2.1**, open **Mods → Explore** and search for **Aether Architect**.
For manual installation, put the ZIP in your mods folder without extracting it.
Space Age is optional. The planner supports English and Russian.

> **Updating from v0.7.4?** Finish any builds you want to keep. The update
> cancels unfinished jobs.

## Highlights

- Set production targets and see which recipes, machines and inputs you need on your surface.
- Choose **Classic** or let **Compact** compare layouts. Split large plans into copies of up to 2,000 machines each.
- Supply ingredients yourself or [route co-products](docs/MATERIAL_ROUTING.md) to other recipes.
- Group drill fields and a factory in one [blueprint book](src/aether-architect/README.md#mining-and-blueprint-books). Place and connect the layouts yourself.

<p align="center">
  <a href="assets/layouts.webp"><img src="assets/layouts.webp" width="640" alt="Two layouts with 10 assemblers each, shown at the same scale. Classic spans 34 by 30 tiles. Compact spans 19 by 36 tiles."></a>
  <br>
  <em>Target of 45 advanced circuits/min</em>
</p>

## Links

[Planner guide](src/aether-architect/README.md) · [Changelog](src/aether-architect/changelog.txt) ·
[Build](docs/BUILD.md) · [Contributing](docs/CONTRIBUTING.md) ·
[Issues](https://github.com/apextalyn/aether-architect/issues) · [Security](docs/SECURITY.md)

[Remote builds](src/aether-architect/README.md#remote-builds) require a disposable `stamp_surface`.
The generator copies properties to the entire temporary surface and clears the build area.
Never use a live surface.

[MIT License](LICENSE) · Based on [AutoPrint](https://mods.factorio.com/mod/autoprint) by edm
and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss.
Factorio game assets by Wube Software.
