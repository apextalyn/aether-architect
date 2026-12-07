<p align="center">
  <img src="assets/AA-logo.png" width="100" alt="Aether Architect logo">
</p>

<h1 align="center">Aether Architect</h1>

<p align="center"><em>From production goals to factory blueprints.</em></p>

<p align="center">Plan production in Factorio and generate factory blueprints from target rates.</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml"><img src="https://img.shields.io/github/actions/workflow/status/apextalyn/aether-architect/offline.yml?branch=main&amp;event=push&amp;label=CI&amp;style=flat-square" alt="Offline CI on main"></a>
  <a href="https://github.com/apextalyn/aether-architect/releases/latest"><img src="https://img.shields.io/github/v/release/apextalyn/aether-architect?label=Release&amp;color=285d91&amp;style=flat-square" alt="Latest release"></a>
  <a href="#install"><img src="https://img.shields.io/badge/Factorio-2.1-386b62?style=flat-square" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/Code%20license-MIT-596274?style=flat-square" alt="Code license MIT"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Use</a> ·
  <a href="src/aether-architect/changelog.txt">Changelog</a> ·
  <a href="docs/CONTRIBUTING.md">Contributing</a> ·
  <a href="#license">License</a>
</p>

<p align="center">
  <img src="assets/screenshots/planner.png" width="610" alt="The Aether Architect planner showing a production target of 120 electronic circuits per minute, with recipes, machines, and external inputs">
</p>

The planner uses the recipes and machines available on your current surface. Classic builds the standard layout. Compact compares verified layouts and uses Classic if it finds no practical improvement. [See a generated factory](#example-factory).

## Install

In Factorio, open **Mods → Explore**, search for **Aether Architect**, and select **Install**. You can also find it on the [Factorio Mod Portal](https://mods.factorio.com/mod/aether-architect).

For manual installation, download the ZIP from the [latest GitHub release](https://github.com/apextalyn/aether-architect/releases/latest). Put the ZIP in your Factorio mods folder without extracting it and enable **Aether Architect** in the Mods menu.

Requires **Factorio 2.1**. Space Age is optional.

## Use

1. Open **Aether Architect planner** from the shortcut bar. Add a product and its target rate.
2. Select **Calculate**. Review the machines, recipes, and external inputs. Use **Settings** to choose belts and inserters or split the plan into segments.
3. Select **Classic** or **Compact**, then **Create blueprint**. After placing the blueprint, supply power, connect the marked inputs, and keep the marked outputs clear. Check the blueprint description for connection warnings and heat requirements.

[User guide](src/aether-architect/README.md) · [Руководство на русском](src/aether-architect/README_RU.md)

### Example factory

<p align="center">
  <img src="assets/screenshots/factory.png" width="520" alt="A placed Compact factory with four assembling machines and marked input and output belts">
  <br>
  <em>Compact factory designed for 45 automation science packs per minute, placed in Factorio Sandbox.</em>
</p>

## Development

[Contributing and tests](docs/CONTRIBUTING.md) · [История разработки](HISTORY_RU.md)

## License

Aether Architect is licensed under the [MIT License](LICENSE).

Maintained by [apextalyn](https://github.com/apextalyn). Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint) by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss. Factorio gameplay images depict game assets by Wube Software.
