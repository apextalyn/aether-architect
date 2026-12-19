<p align="center">
  <img src="src/aether-architect/thumbnail.png" width="100" alt="Aether Architect logo">
</p>

<h1 align="center">Aether Architect</h1>

<p align="center"><em>From production goals to factory blueprints.</em></p>

<p align="center">Plan production in Factorio and generate factory blueprints from target rates.</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml"><img src="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml/badge.svg?branch=main&amp;event=push" alt="Offline CI on main"></a>
  <a href="https://github.com/apextalyn/aether-architect/releases/tag/v0.7.1"><img src="assets/release-badge.svg" alt="Release v0.7.1"></a>
  <a href="#install"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="Code license MIT"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Use</a> ·
  <a href="src/aether-architect/README.md">English guide</a> ·
  <a href="src/aether-architect/README_RU.md">Руководство на русском</a> ·
  <a href="src/aether-architect/changelog.txt">Changelog</a>
</p>

<p align="center">
  <img src="assets/screenshots/planner.png" width="610" alt="Planner for 120 electronic circuits per minute, with Settings open and Material routing set to Standard">
  <br>
  <em>Planner in Aether Architect 0.7.1 · <a href="assets/screenshots/planner-ru.png">Снимок на русском</a></em>
</p>

The planner uses the recipes and machines available on your current surface. Classic
builds the standard layout. Compact compares verified layouts and uses Classic if it
finds no practical improvement.

## Install

Requires **Factorio 2.1**. Space Age is optional.

In Factorio, open **Mods → Explore**, search for **Aether Architect**, and select
**Install**. You can also find it on the [Factorio Mod Portal](https://mods.factorio.com/mod/aether-architect).

For a manual install, download the
[v0.7.1 mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/v0.7.1/aether-architect_0.7.1.zip)
from GitHub and place it in your Factorio mods folder without extracting it.
Then enable **Aether Architect** in the Mods menu.

Before updating from v0.7.0, finish or cancel running builds. The update
cancels unfinished builds; restart them manually. Finished results already
waiting for delivery stay in the planner. See the
[install and update instructions](docs/releases/0.7.1.md#install-and-update).

For remote builds in v0.7.1, always use a separate, disposable `stamp_surface`.
An empty area on a live surface is not enough. See
[remote builds](src/aether-architect/README.md#remote-builds).

## Use

1. Open **Aether Architect planner** from the shortcut bar. Add a product and its target
   rate.
2. In **Settings**, choose belts and inserters or split the plan into segments.
   Select **Calculate** to review recipes, machines, and external inputs.
   If you change these settings, calculate again to see the updated plan.
3. Choose **Classic** or **Compact**, then select **Create blueprint**. After placing
   the blueprint, supply power, connect the marked inputs, and keep the marked outputs
   clear. Check the description for heat requirements.

For a shifted label, follow the tile counts and arrows from the label to the
connection. The directions are for the unrotated blueprint. If the planner
reports a partial blueprint, check its description for connections that need
attention before building.

For a segmented blueprint, the title shows the total target and how many identical
copies to place. The description shows the target and estimated output per copy
when available. The estimate is not a measurement from a placed factory.

For a single mining target, place its drill field over the deposit. For
multiple mining targets or a mix of mining and manufacturing, select
**Calculate**, then **Create blueprint book**. Place the layouts separately
and connect any marked factory inputs yourself. The book does not reserve
the drill fields' output for the factory.

Under **Settings → Material routing**, **Standard** is the default.
Choose **Use co-products** or **Auto** to try eligible internal supplies.
If a machine's ports cannot support the planned fluid connections, Auto
can try one compatible alternative to an automatically chosen recipe for
an intermediate fluid. It keeps manual recipe choices and target rates
without adding or increasing external inputs.

The planner is available in English and Russian.

### Example factory

<p align="center">
  <img src="assets/screenshots/factory.png" width="520" alt="Placed Classic factory for the electronic circuit plan above, with marked input and output belts">
  <br>
  <em>The same 120-circuit-per-minute target, placed as a Classic factory in Factorio Sandbox · <a href="assets/screenshots/factory-ru.png">Снимок на русском</a></em>
</p>

## Development

[Report a bug](https://github.com/apextalyn/aether-architect/issues) ·
[Contributing and tests](docs/CONTRIBUTING.md) ·
[Material routing details](docs/MATERIAL_ROUTING.md)

## License

Aether Architect is licensed under the [MIT License](LICENSE).

Maintained by [apextalyn](https://github.com/apextalyn). Aether Architect builds on
[AutoPrint](https://mods.factorio.com/mod/autoprint) by edm and
[AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss. Screenshots show
Factorio game assets by Wube Software.
