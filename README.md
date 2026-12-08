<p align="center">
  <img src="src/aether-architect/thumbnail.png" width="100" alt="Aether Architect logo">
</p>

<h1 align="center">Aether Architect</h1>

<p align="center"><em>From production goals to factory blueprints.</em></p>

<p align="center">Plan production in Factorio and generate factory blueprints from target rates.</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml"><img src="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml/badge.svg?branch=main&amp;event=push" alt="Offline CI on main"></a>
  <a href="https://github.com/apextalyn/aether-architect/releases/latest"><img src="assets/release-badge.svg" alt="Latest release"></a>
  <a href="#install"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="Code license MIT"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Use</a> ·
  <a href="src/aether-architect/changelog.txt">Changelog</a> ·
  <a href="docs/CONTRIBUTING.md">Contributing</a> ·
  <a href="#license">License</a>
</p>

<p align="center">
  <img src="assets/screenshots/planner.png" width="610" alt="Planner set to 120 electronic circuits per minute, showing recipes, machines, and external inputs">
</p>

The planner uses the recipes and machines available on your current surface. Classic
builds the standard layout. Compact compares verified layouts and uses Classic if it
finds no practical improvement.

## Install

Requires **Factorio 2.1**. Space Age is optional.

In Factorio, open **Mods → Explore**, search for **Aether Architect**, and select
**Install**. You can also find it on the [Factorio Mod Portal](https://mods.factorio.com/mod/aether-architect).

To install manually, put the ZIP from the
[latest GitHub release](https://github.com/apextalyn/aether-architect/releases/latest)
in your Factorio mods folder without extracting it. Then enable **Aether Architect**
in the Mods menu.

When updating from 0.6.0 through 0.6.2, restart any unfinished builds. Planner
targets and settings carry over.

## Use

1. Open **Aether Architect planner** from the shortcut bar. Add a product and its target
   rate.
2. Select **Calculate** to review recipes, machines, and external inputs. Use
   **Settings** to choose belts and inserters or split the plan into segments.
3. Choose **Classic** or **Compact**, then select **Create blueprint**. After placing
   the blueprint, supply power, connect the marked inputs, and keep the marked outputs
   clear. Check the description for heat requirements.

If the planner reports a partial blueprint, check its description for connections
that need attention before building.

For a segmented blueprint, the title shows the total target and how many identical
copies to place. The description shows the target per copy and an output estimate when
available.

You can also create mining blueprints. The planner is available in English and Russian.

[English guide](src/aether-architect/README.md) · [Руководство на русском](src/aether-architect/README_RU.md)

### Example factory

<p align="center">
  <img src="assets/screenshots/factory.png" width="520" alt="A placed Compact factory with four assembling machines and marked input and output belts">
  <br>
  <em>Compact factory for a target of 45 automation science packs per minute, placed in Factorio Sandbox.</em>
</p>

## Development

[Contributing and tests](docs/CONTRIBUTING.md) · [История разработки](HISTORY_RU.md)

## License

Aether Architect is licensed under the [MIT License](LICENSE).

Maintained by [apextalyn](https://github.com/apextalyn). Aether Architect builds on
[AutoPrint](https://mods.factorio.com/mod/autoprint) by edm and
[AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss. Screenshots show
Factorio game assets by Wube Software.
