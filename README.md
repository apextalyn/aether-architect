<p align="center">
  <img src="assets/AA-logo.png" width="88" alt="Aether Architect logo">
</p>

<h1 align="center">Aether Architect</h1>

<p align="center">Generate factory blueprints from target production rates in Factorio.</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/releases/latest"><img src="https://img.shields.io/github/v/release/apextalyn/aether-architect?label=Release&amp;color=285d91&amp;style=flat-square" alt="Latest release"></a>
  <a href="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml"><img src="https://img.shields.io/github/actions/workflow/status/apextalyn/aether-architect/offline.yml?branch=main&amp;event=push&amp;label=CI&amp;style=flat-square" alt="Offline CI on main"></a>
  <a href="#install"><img src="https://img.shields.io/badge/Factorio-2.1-9c4c24?style=flat-square" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-596274?style=flat-square" alt="MIT License"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Use</a> ·
  <a href="src/aether-architect/changelog.txt">Changelog</a> ·
  <a href="docs/CONTRIBUTING.md">Contributing</a> ·
  <a href="#license">License</a>
</p>

<p align="center">
  <img src="assets/screenshots/planner.png" width="686" alt="The Aether Architect planner showing a production target of 120 electronic circuits per minute, with recipes, machines, and external inputs">
</p>

The planner works on the current surface and accounts for its recipes and machines. Choose a Classic layout or let Compact search for a smaller one. [See a generated factory](#example-factory).

## Install

1. Download the install ZIP from the [latest GitHub release](https://github.com/apextalyn/aether-architect/releases/latest).
2. Put the ZIP in your Factorio mods folder without extracting it and enable **Aether Architect** in the Mods menu.

Requires **Factorio 2.1**. Space Age is optional.

## Use

1. Open **Aether Architect planner** from the shortcut bar. Add a product and its target rate.
2. Select **Calculate**. Review the machines, recipes, and external inputs. Use **Settings** to choose belts and inserters or split the plan into segments.
3. Select **Classic** or **Compact**, then **Create blueprint**. Supply power, connect the marked inputs, and keep the outputs clear.

[User guide](src/aether-architect/README.md) · [Руководство на русском](src/aether-architect/README_RU.md)

### Example factory

<p align="center">
  <img src="assets/screenshots/factory.png" width="520" alt="A placed Compact factory with four assembling machines, belts, inserters, and power poles">
  <br>
  <em>Compact layout for 45 automation science packs per minute, placed in Factorio Sandbox.</em>
</p>

## Development

[Contributing and offline tests](docs/CONTRIBUTING.md) · [История разработки](HISTORY_RU.md)

## License

Maintained by [apextalyn](https://github.com/apextalyn). Aether Architect is licensed under the [MIT License](LICENSE) and builds on [AutoPrint](https://mods.factorio.com/mod/autoprint) by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss. Factorio gameplay images depict game assets by Wube Software.
