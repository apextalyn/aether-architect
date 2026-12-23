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
  <a href="#install"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="Code license MIT"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use">Use</a> ·
  <a href="#development">Development &amp; API</a>
</p>

<p align="center">
  <img src="assets/screenshots/planner.png" width="610" alt="Planner for 120 electronic circuits per minute, with Settings open and Material routing set to Standard">
  <br>
  <em>Planning 120 electronic circuits per minute</em>
</p>

Choose a product and a target rate. The planner uses unlocked recipes that
work on your current surface. It prefers machines you can craft and warns
you if the plan needs a machine you cannot craft yet. You can still plan
ahead. The interface is available in English and Russian.

## Install

Requires **Factorio 2.1**. Space Age is optional.

- In **Mods → Explore**, search for **Aether Architect** and select **Install**.
  You can also find the mod on the [Factorio Mod Portal](https://mods.factorio.com/mod/aether-architect).
- To install manually, download the [v0.7.4 mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/v0.7.4/aether-architect_0.7.4.zip),
  place it in your Factorio mods folder without extracting it, and enable
  **Aether Architect** in **Mods → Manage**.

Before updating from v0.7.3 to v0.7.4, finish or cancel running builds.
The update cancels unfinished builds without restarting them. Your targets,
compatible settings, and finished blueprints and books waiting for delivery
carry over.

To update in game, open **Mods → Updates**, select **Aether Architect**, and
choose **Update selected**.

[v0.7.4 release notes](docs/releases/0.7.4.md) ·
[Guide for v0.7.4](https://github.com/apextalyn/aether-architect/blob/v0.7.4/src/aether-architect/README.md) ·
[Changelog](src/aether-architect/changelog.txt)

## Use

1. Open **Aether Architect planner** from the shortcut bar. Select **Add product**,
   choose a product, and enter the target rate.
2. In **Settings**, choose the belt, inserter, reserve, and number of segments.
   Select **Calculate** to review recipes, machines, and external inputs.
   Recalculate after changing these settings.
3. Under **Layout**, choose **Classic** or **Compact** and select **Create blueprint**.
   Place the blueprint, supply power, connect the marked inputs, and keep the
   outputs clear.

With **Reserve** set to **Off**, the planner sizes each step for the full
target. To apply the corrected rates to an older design, calculate the plan
again and create a new blueprint.

**Classic** builds the standard layout. **Compact** compares verified layouts
and uses Classic if none offers a practical improvement.

For multiple drill fields or a mix of mining and manufacturing, select
**Calculate**, then **Create blueprint book**. Place each drill field over
its deposit. Place the factory separately and connect its inputs yourself.

The planner builds drill fields over several ticks, so you can cancel generation
while it runs. Exporting a large blueprint can still briefly pause the game.

The [player guide on `main`](src/aether-architect/README.md) covers placement,
offset labels, and segmented plans. The [material routing guide](docs/MATERIAL_ROUTING.md)
explains when you can reuse co-products.

### Example factory

The example in the planner targets 120 electronic circuits per minute.
Supply 3 copper plates and 2 iron plates per second at the marked inputs.
The upper machines make copper cable and the lower machines make circuits.
To check the actual output, let the factory warm up and count circuits over
several production cycles.

<p align="center">
  <img src="assets/screenshots/factory.png" width="520" alt="Copper and iron plates enter on the left. Electronic circuits leave at the lower right.">
  <br>
  <em>Classic layout in Factorio Sandbox</em>
</p>

## Development

For remote builds, use a separate, disposable `stamp_surface`. Factory builds
copy properties from `plan_surface` to the entire `stamp_surface` and clear
the build area. Never use a live game surface, even if the area is empty.

- [Contributing](docs/CONTRIBUTING.md) · [Build and test](docs/BUILD.md)
- [Remote builds API](src/aether-architect/README.md#remote-builds)
- [Report a bug](https://github.com/apextalyn/aether-architect/issues) · [Report a security issue](docs/SECURITY.md)

## License

Aether Architect is licensed under the [MIT License](LICENSE).

Maintained by [apextalyn](https://github.com/apextalyn). Aether Architect builds on
[AutoPrint](https://mods.factorio.com/mod/autoprint) by edm and
[AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) by AikoKiss.
Screenshots show Factorio game assets by Wube Software.
