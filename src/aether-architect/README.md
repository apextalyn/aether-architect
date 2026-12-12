# Aether Architect

Plan production in Factorio and generate factory blueprints from target rates.

## Install

Requires Factorio 2.1. Space Age is optional.

Place the ZIP in your Factorio mods folder without extracting it, then enable
**Aether Architect** in the Mods menu.

When updating from 0.6.0 through 0.6.3, restart any unfinished builds. Planner
targets and settings carry over.

## Plan production

1. Open **Aether Architect planner** from the shortcut bar. Add a product and
   its target rate. The planner uses normal quality.
2. Select **Calculate** to review recipes, machines, and external inputs. In
   the production tree, choose a recipe or machine, or supply a resource from
   outside. Use **Settings** to choose the belt, inserter, reserve, and number
   of segments.
3. Under **Layout**, choose **Classic** or **Compact**, then select **Create blueprint**.
   Compact compares verified layouts by footprint, shape, equipment, and
   connections. If it finds no practical improvement, it uses Classic.
   You can cancel factory generation while it runs.

Enter rates in units per second, units per minute, or full belts of the
selected tier. In belt mode, enter fluid rates in units per second. The
planner uses the recipes and machines available on your current surface.

## Using the blueprint

The blueprint goes into your cursor or inventory. For a factory, supply
power, connect the marked inputs, and keep the outputs clear. Use the
separate spoilage and surplus outlets when present. On Aquilo, supply heat
as specified in the blueprint description.

The icons show up to four distinct target products in order. Compact uses
up to three products followed by the C signal. The percentage compares
the two layouts’ width × height, including connection labels.

If the planner reports a partial blueprint, check its description for
connections that need attention before building. Some recipes with several
fluid connections or heat requirements may need manual work. You can also
try a different recipe or machine, or supply an intermediate product from outside.

For a segmented blueprint, the title shows the total target and how many
identical copies to place. The description shows the target and estimated
output for one copy, or explains why the estimate is unavailable. Supply
each copy and check the description for connection warnings.

Let belts and machines fill before measuring output. Measure small batches
and recipes with random results over several cycles.

For mining, plan each resource separately and place the blueprint on a deposit.

## Diagnostics

**Settings → Save diagnostics** writes a report and, when available, a
blueprint string to `script-output/aether-architect-debug.txt`.

## License and credits

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
