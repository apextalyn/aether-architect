# Aether Architect

Plan production in Factorio and generate factory blueprints from target rates.

## Install

Requires Factorio 2.1. Space Age is optional.

Place the ZIP in your Factorio mods folder without extracting it, then enable
**Aether Architect** in the Mods menu.

When upgrading to v0.7.0 from v0.6.4, unfinished builds are canceled, not
restarted automatically. Reopen the planner to continue with your existing
targets and preferences. If selected equipment is unavailable, the planner
uses available equipment instead. A finished result already waiting in the
planner can still be taken after updating from a build that supports recovery.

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

The blueprint goes into your cursor or inventory. If neither can hold it,
free a slot or clear your cursor, then choose **Take blueprint** in the
planner. You can reopen the planner without losing the saved blueprint.
If the blueprint cannot be restored, the planner offers **Discard saved
blueprint** so you can create another.

For a factory, supply power, connect the marked inputs, and keep the outputs
clear. Use the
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

For a mining target, place its drill field over a deposit. For mining and
manufacturing targets together, select **Calculate**, review the separate
layouts, then select **Create blueprint book**. Place each drill field on
its deposit and the factory separately. Connect the marked external inputs
yourself: including a field in the book does not reserve its output for the
factory. If the plan is segmented, place the indicated number of copies of
each layout. The book is delivered only when every layout is assembled. The
titles and icons identify the goals. Each part keeps its copy instructions
when taken out of the book. Check the description if the factory needs
manual connections or the planner used Classic instead of Compact.

**Material flows** shows planned rates per copy, including recipe demand,
external supply and surplus. Point at a material to see its dependencies and,
when available, planned allocations and supply through the layout inputs.
Point at a recipe in the tree to see how it was picked when the planner
reports a reason. Connection checks do not measure a placed factory’s output.

If you cannot hold the finished book, reopen the planner after freeing an
inventory slot or clearing your cursor and choose **Take blueprint book**.
If the saved book cannot be restored, the planner offers **Discard saved
book** so you can create another.

## Material routing

Open **Settings → Material routing** and select **Calculate** after choosing
a mode:

- **Standard** is the default and uses the usual routing.
- **Use co-products** plans eligible internal supplies without trying an
  alternative recipe. The previous enabled setting keeps this behavior.
- **Auto** may try a compatible alternative to an automatically chosen
  recipe. It keeps manual recipe choices, targets, and required input limits.

The preview says when it uses Standard or selects another recipe.
Eligible co-products can feed multiple recipes. An exactly balanced shared
fluid segment must stay internal; it does not accept an outside feed or
drain surplus from that segment. If the
requested routing is unsupported, the planner explains what needs to
change and does not create that blueprint. When the error identifies a
single manual recipe, you can explicitly clear that choice. You can also
change the targets or choose Standard yourself.

For remote calls that solve their own targets, pass `material_routing = true`
for explicit routing, or `material_routing = "auto"` to opt in to automatic
routing selection. Auto may try one alternative to an automatically chosen
recipe if it can keep the requested targets without adding or increasing
external inputs. It does not replace manually selected recipes. Omit the
option for standard routing. If you already called `solve`, reuse that
result unchanged.

Enabled plans report `result.material_routing == "enabled"` and planned
input rates per copy in `result.material_external`. The optional
`result.material_reason` explains when Auto uses standard routing or
selects a different recipe. An unsupported request returns
`material-routing-unsupported`. A build’s optional
`presentation.material_verified` indicates structural verification, not
measured output.

## Diagnostics

**Settings → Save diagnostics** writes a report and, when available, a
blueprint string to `script-output/aether-architect-debug.txt`.

## License and credits

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
