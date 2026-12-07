# Aether Architect

Design factory and mining blueprints from target production rates in Factorio 2.1.
Space Age is optional.

[English guide](src/aether-architect/README.md) · [Руководство на русском](src/aether-architect/README_RU.md)

![Aether Architect planner with equipment settings, recipes, and external inputs](assets/screenshots/planner.png)

## Install and use

1. Download the ZIP from [Releases](https://github.com/apextalyn/aether-architect/releases) and place it in your Factorio mods folder. Enable **Aether Architect**.
2. Open the planner from the shortcut bar. Add products and rates, then calculate the plan to review recipes, machines, and external inputs.
3. Choose **Classic** or **Compact** and create the blueprint. Place it, connect the marked inputs, supply power, and keep the outputs clear.

[Compact search in Russian](assets/screenshots/compact-search-ru.png) · [Placed factory](assets/screenshots/factory.png)

## Development

Build with Python 3.11+ using `python tools/build.py`. Run the offline tests with
`python -m unittest discover -s tests`. See the [build and test guide](docs/BUILD_RU.md)
and [development history](HISTORY_RU.md) for details.

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint) by edm
and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss.
Licensed under the [MIT License](LICENSE).
