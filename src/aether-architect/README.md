# Aether Architect

Generate factory blueprints from target production rates in Factorio 2.1. Space Age is optional.

Place the ZIP in the Factorio mods folder without extracting it and enable the mod.

## Planning

1. Open **Aether Architect planner** from the shortcut bar. Add a product and
   its target rate. The planner uses normal quality.
2. Select **Calculate** to review recipes, machines and external inputs. Use
   the tree to change a selection or supply an intermediate from outside.
   **Settings** holds the belt, inserter, reserve and segment count.
3. Choose **Classic** or **Compact**, then select **Create blueprint**.
   Compact compares verified layouts by size, shape, equipment and connections.
   It keeps Classic when the alternatives offer no practical improvement.
   You can cancel a factory build while it runs.

Rates use units per second, units per minute or full belts of the selected
tier. In belt mode, fluid rates use units per second. The planner uses the
surface you are on. Plan each mined resource separately.

## Using the blueprint

The blueprint goes into your cursor or inventory. For a factory, supply
power, connect the marked inputs and keep the marked outputs clear, including
spoilage and excess by-products. On Aquilo, supply heat as specified in the
blueprint description. For mining, place the blueprint on a deposit.

Place the number of copies shown for a segmented design. If the description
lists connections to check, review them before placing the blueprint.
Allow belts and machines to fill before measuring output. Measure small
batches and probabilistic recipes over several cycles. The blueprint description
explains when a production estimate is unavailable.

When updating the mod, restart any builds that were still running. Planner
targets and settings are kept in the save.

**Settings → Save diagnostics** writes a report and, when available, a
blueprint string to `script-output/aether-architect-debug.txt`.

## Credits and license

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
