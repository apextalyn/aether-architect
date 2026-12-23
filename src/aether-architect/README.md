# Aether Architect

**English** · [Русский](README_RU.md)

Plan production in Factorio and generate factory blueprints from target rates.
See the [project overview on GitHub](https://github.com/apextalyn/aether-architect).

[Install](#install) · [Plan production](#plan-production) ·
[Use a blueprint](#using-the-blueprint) · [Material routing](#material-routing) ·
[Remote builds](#remote-builds) · [Diagnostics](#diagnostics)

## Install

Requires Factorio 2.1. Space Age is optional.

Place the ZIP in your Factorio mods folder without extracting it, then enable
**Aether Architect** in the Mods menu.

Before updating to v0.7.3, finish or cancel any running builds. The update
cancels unfinished builds and does not restart them. Reopen the planner, review
your targets and settings, then start any build you still need. A finished
blueprint or book already waiting in the planner stays available to take once,
without regenerating it. The planner leaves older temporary surfaces and
their contents untouched if it cannot verify ownership.

## Plan production

1. Open **Aether Architect planner** from the shortcut bar. Add a product and
   its target rate. The planner uses normal quality.
2. In **Settings**, choose the belt, inserter, reserve, and number of segments.
   Select **Calculate** to review recipes, machines, and external inputs.
   If you change these settings, calculate again to see the updated plan.
   In the production tree, you can choose a recipe or machine or mark a resource
   as **External**. Choosing a specific recipe clears **External** for that
   resource; marking it **External** clears the recipe choice.
3. Under **Layout**, choose **Classic** or **Compact**, then select **Create blueprint**.
   Compact compares verified layouts by footprint, shape, equipment, and
   connections. If it finds no practical improvement, it uses Classic.
   You can cancel generation of a factory, drill field, or book while it runs.

Enter rates in units per second, units per minute, or full belts of the
selected tier. Changing the unit keeps the number you entered but changes
what it means: switching 120/min to /s makes the target 120/s, not 2/s.
In belt mode, enter fluid rates in units per second. The planner uses unlocked recipes that work on your current surface.
It prefers machines you can craft. If no such machine can run a recipe, the
planner warns you and uses a compatible machine so you can plan ahead.

### Material flows

**Material flows** shows planned rates per copy in units per second, including
recipe demand, external supply, and surplus. It stays expanded or collapsed
after **Calculate**, and the rates update. Point at a material to see its
dependencies and, when available, planned allocations and supply through the
layout inputs. Point at a recipe to see why it was chosen, when the planner
reports a reason. The plan and connection checks do not measure the output
of a placed factory.

## Using the blueprint

The blueprint goes into your cursor or inventory. If neither can hold it,
free a slot or clear your cursor, then choose **Take blueprint** in the
planner. You can reopen the planner without losing the saved blueprint.
If the blueprint cannot be restored, the planner offers **Discard saved
blueprint** so you can create another.

### Place and connect the factory

For a factory, supply power, connect the marked inputs, and keep the outputs
clear. Use separate outlets for spoilage and surplus when present. On Aquilo,
supply heat as specified in the blueprint description.

If a label is offset, start at the label with the matching resource icon and
follow the tile counts and arrows to the connection. The directions are for
the unrotated blueprint.

Classic uses icons for up to four distinct target products in order. A
Compact layout uses up to three followed by the C signal. The Compact
percentage is its footprint as a share of Classic's, not the percentage
saved. Both footprints use width × height and include connection labels.

If the planner reports a partial blueprint, check its description for
connections that need attention before building. Some recipes with several
fluid connections or heat requirements may need manual work. You can also
try a different recipe or machine, or supply an intermediate product from outside.

For a segmented blueprint, the title shows the total target and how many
identical copies to place. The description shows the target and estimated
output for one copy, or explains why the estimate is unavailable. Supply
each copy and check the description for connection warnings.

Let belts and machines fill before measuring output. Measure over several
complete cycles and use a longer window for low rates, large batches, or
random yields.

### Mining and blueprint books

For a single mining target, place its drill field over a deposit. If the
deposit yields several items, the estimate counts only the requested item.
Keep all products moving on the output belts.

The planner builds drill fields over several ticks. Exporting a large
blueprint can still briefly pause the game because Factorio captures the
blueprint and converts it to a string synchronously.

For several mining targets, or mining and manufacturing together, select
**Calculate**, review the separate layouts, then select
**Create blueprint book**. Place each drill field on its deposit and the
factory separately.
Connect the marked external inputs yourself. Including a field in the book
does not reserve its output for the factory. If the plan is segmented, place
the indicated number of copies of each layout. The book is delivered only
when every layout is assembled. The titles and icons identify the goals.
Each part keeps its copy instructions when taken out of the book. Check the
description if the factory needs manual connections or the planner used
Classic instead of Compact.

If you cannot hold the finished book, reopen the planner after freeing an
inventory slot or clearing your cursor and choose **Take blueprint book**.
If the saved book cannot be restored, the planner offers **Discard saved
book** so you can create another.

## Material routing

Open **Settings → Material routing** and select **Calculate** after choosing
a mode:

- **Standard** is the default and uses the usual routing.
- **Use co-products** plans eligible internal supplies. It can skip an
  unsuitable fluid recipe while planning, but it does not try another recipe
  if the chosen recipe's routing fails.
- **Auto** can try one compatible alternative to an automatically chosen
  recipe for an intermediate fluid if the machine's ports cannot support the
  planned connections. It keeps manual recipe choices and target rates
  without adding or increasing external inputs.

The preview says when it uses Standard or selects another recipe. Eligible
co-products can feed multiple recipes. If you mark a resource **External**,
the planner keeps that demand on external supply. In supported layouts, that
supply can cover the entire demand while the unused co-product leaves through
a separate outlet.

A balanced shared fluid segment must stay internal: it cannot take an outside
feed or send surplus to an outlet. If the requested routing is unsupported,
the planner explains why and does not create that blueprint. If the error
identifies a recipe you chose manually, you can clear that choice. You can also
change the targets or select **Standard** under **Settings → Material routing**.

For implementation details in the current repository, see
[Material routing on `main`](https://github.com/apextalyn/aether-architect/blob/main/docs/MATERIAL_ROUTING.md).

## Remote builds

The build, `job_start`, and `job_start_bundle` interfaces require distinct
`plan_surface` and `stamp_surface` values. Queued jobs sharing a stamp surface
wait for exclusive access. A synchronous `build` returns `stamp-surface-busy`
while that surface is in use. Build modes are `classic` and `compact`.
Jobs involving `keep = true` require their own surface reservation.
Plans that did not converge return `plan-unconverged`.

When solving remote requests, omitting `prefs.inserter` selects the standard
inserter. Omitting `prefs.belt` selects the fastest belt you can craft, or
the basic belt if none is available. The same choices apply to rate
calculations and construction. A step with `machine_unavailable = true`
requires a machine with no unlocked crafting recipe.

Use a separate, disposable `stamp_surface` for remote builds. Factory builds
copy properties from `plan_surface` across that surface, and generation clears
the build area. Do not pass a live game surface, even if the area is empty.

For remote calls that solve their own targets, pass `material_routing = true`
for **Use co-products** or `material_routing = "auto"` for **Auto**.
The same limits apply as in the planner. Omit the option for **Standard**.
If you already called `solve`, reuse its result unchanged.

Enabled plans report `result.material_routing == "enabled"` and include
planned input rates per copy in `result.material_external` (units per
second). The optional `result.material_reason` explains when Auto uses
Standard or selects a different recipe. An unsupported request returns
`material-routing-unsupported`. When `presentation.material_verified == true`,
the material connections passed structural checks. This is not a measurement
of output.

Use `job_start` for a queued single layout and `job_start_bundle` for a book.
With `blueprint_out = true`, the successful callback result includes
`blueprint` for a single layout or `blueprint_book` for a book. Omit the option
or set it to `false` for a summary without an exported string. See the
[remote interface in `control.lua`](control.lua)
for the arguments and results.

In one Factorio 2.1.28 test with 2,000 drills, the longest queue handler
took 270.4 ms with the blueprint string and 18.1 ms for a summary alone.
Timings depend on the layout and system load.

## Diagnostics

**Settings → Save diagnostics** writes a report to
`script-output/aether-architect-debug.txt`. It includes a test blueprint
string when available. For plans that need a blueprint book or factory plans
with more than 200 machines per copy, it writes only the report.
The report can contain your surface name, targets, and settings. Review it
before sharing.

## License and credits

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
