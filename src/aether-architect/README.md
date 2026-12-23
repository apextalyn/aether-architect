# Aether Architect

**English** · [Русский](README_RU.md)

Plan production in Factorio and generate factory blueprints from target rates.
See the [project overview on GitHub](https://github.com/apextalyn/aether-architect).

[Install](#install) · [Plan production](#plan-production) ·
[Using the blueprint](#using-the-blueprint) · [Material routing](#material-routing) ·
[Remote builds](#remote-builds) · [Diagnostics](#diagnostics)

## Install

Requires **Factorio 2.1**. Space Age is optional.

- In **Mods → Explore**, search for **Aether Architect** and select **Install**.
- To install manually, download the [v0.7.4 mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/v0.7.4/aether-architect_0.7.4.zip),
  place it in your Factorio mods folder without extracting it, and enable
  **Aether Architect** in **Mods → Manage**.

**Before updating from v0.7.3 to v0.7.4**, finish or cancel running builds.
The update cancels unfinished builds without restarting them. It keeps your
targets, compatible settings, and any finished blueprint or book waiting for
delivery. You can take it once without generating it again. The planner leaves
older temporary surfaces and their contents untouched if it cannot verify
ownership.

To update in game, open **Mods → Updates**, select **Aether Architect**, and
choose **Update selected**. Reopen the planner, review your targets and settings,
and restart any builds you still need. To apply the corrected rates to an older
design, calculate the plan again and create a new blueprint. Some plans may
need an extra machine and more ingredients.

## Plan production

1. Open **Aether Architect planner** from the shortcut bar. Select **Add product**,
   choose a normal-quality item or a fluid, and enter a positive target rate.
2. In **Settings**, choose the belt, inserter, reserve, and number of segments.
   Select **Calculate** to review recipes, machines, and external inputs.
   Recalculate after changing these settings.
3. In the production tree, you can choose a recipe or machine. To supply an
   ingredient from outside, mark it **External**. This clears its recipe
   choice. Choosing a recipe clears **External**. Select **Auto** to reset
   a manual choice.
4. Under **Layout**, choose **Classic** or **Compact**, then select
   **Create blueprint**. For several drill fields or a mix of mining and
   manufacturing, choose [**Create blueprint book**](#mining-and-blueprint-books).

Enter rates per second, per minute, or in full belts of the selected tier.
In belt mode, enter fluid rates per second. Changing the unit keeps the
number you entered. Switching from 120/min to /s sets the target to 120/s.
Enter 2 to keep the original rate.

The planner uses unlocked recipes that work on your current surface. It
prefers machines you can craft. If none can run a recipe, the planner warns
you and selects a compatible machine so you can plan ahead.

With **Reserve** set to **Off**, the planner sizes each step for the full
target. It rounds machine counts up. Spare capacity from rounding does not
increase the planned consumption of ingredients.

The **Segments** setting divides the total target among identical copies.
Rounding can increase the total number of machines. Each copy can include
up to 2,000 machines, including drills. For a book, the limit applies to
one copy of every layout combined. If the plan exceeds it, increase the
number of segments or lower the target rate.

**Compact** compares verified factory layouts by footprint, shape, equipment,
and connections. If it finds no practical improvement, it uses **Classic**
when available. Drill fields always use **Classic**.

Closing the planner leaves generation running. Reopen it and select **Cancel**
to stop generating a factory, drill field, or book. Disconnecting cancels
your running build but keeps your targets, settings, and any finished item
waiting for delivery. Removing a player from the save clears their planner data.

### Material flows

The **Material flows** section shows recipe demand, external supply, and
surplus in units per second for one copy. **Calculate** updates the rates
and keeps the section expanded or collapsed. Hover over a material to see
its dependencies and, when available, planned allocations and supply through
the layout inputs. Hover over a recipe to see the reason for its selection
if the planner provides one. Planning and connection checks do not measure
the output of a placed factory.

## Using the blueprint

The blueprint goes into your cursor or inventory. If neither can hold it,
free a slot or clear your cursor, then choose **Take blueprint** in the
planner. You can reopen the planner without losing the saved blueprint.
If the blueprint cannot be restored, the planner offers **Discard saved
blueprint** so you can create another.

### Place and connect the factory

Supply power, connect the marked inputs, and keep the outputs clear. Use
separate outlets for spoilage and surplus when present. On Aquilo, supply
heat as specified in the blueprint description.

If a label is offset, start at the label with the matching resource icon and
follow the tile counts and arrows to the connection. The directions are for
the unrotated blueprint.

**Classic** shows icons for up to four distinct products in target order.
**Compact** shows up to three followed by the C signal. The percentage shows
the Compact footprint as a share of the Classic footprint. For example, 80%
means the layout saves 20% of the area. Both footprints use width × height
and include connection labels.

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

For a single mining target, place the drill field over a deposit and supply
power. Collect the output on the east side of the unrotated blueprint. If the
deposit yields several items, the planner reserves belt capacity for all of
them and counts only the requested item toward the target. Keep all products
moving on the output belts.

The planner spreads drill field generation and cleanup across several ticks.
Exporting a large blueprint can still briefly pause the game because Factorio
captures the blueprint and converts it to a string synchronously.

For several mining targets, or mining and manufacturing together, select
**Calculate**, review the separate layouts, then select
**Create blueprint book**. The planner delivers the book only when all layouts
are ready. Titles and icons identify the products. Check the description for
manual connections and any fallback to **Classic**.

Place each drill field on its deposit and the factory separately. Connect
the factory's marked external inputs yourself. Including a field in the book
does not reserve its output for the factory. For a segmented plan, place the
indicated number of copies of each layout. Each blueprint keeps its copy
instructions when you take it out of the book.

If you cannot hold the finished book, reopen the planner after freeing an
inventory slot or clearing your cursor and choose **Take blueprint book**.
If the saved book cannot be restored, the planner offers **Discard saved
book** so you can create another.

## Material routing

Choose a mode under **Settings → Material routing**, then select **Calculate**.

- **Standard** is the default routing mode.
- **Use co-products** routes eligible extra products from one recipe to
  others. It can skip an unsuitable fluid recipe during planning. If routing
  fails for the chosen recipe, it does not try another.
- **Auto** can try one alternative to an automatically selected recipe,
  including a recipe for an intermediate fluid, if the machine's ports cannot
  support the planned connections. It keeps manual recipe choices and target
  rates without adding or increasing external inputs.

The preview shows when the planner uses **Standard** or selects another
recipe. If you mark a resource **External**, the planner keeps that demand
on external supply. In supported layouts, that supply can cover the entire
demand while the unused co-product leaves through a separate outlet.

A balanced shared fluid segment cannot accept an outside feed or send surplus
to an outlet. If a co-product chain needs an outside supply to start, the
planner rejects plans that omit it.

If the requested routing is unsupported, the planner explains why and
withholds the blueprint. If the error identifies a manual recipe choice,
you can clear it. You can also change the targets or select **Standard**
under **Settings → Material routing**.

For implementation details in the current repository, see
[Material routing on `main`](https://github.com/apextalyn/aether-architect/blob/main/docs/MATERIAL_ROUTING.md).

## Remote builds

**Always use a separate, disposable `stamp_surface`.** The planner reads
production conditions from `plan_surface`. Factory builds copy its properties
to the entire `stamp_surface`, and generation clears the build area. Never
pass a live game surface as `stamp_surface`, even if the area is empty.

Use `remote.call("aether-architect", method, args)`. Omit the third argument
for methods that take none. See the [remote interface in `control.lua`](control.lua)
for details.

| Method | Argument | Result |
| --- | --- | --- |
| `version` | None | Active mod version as a string |
| `solve` | Options table | Plan for one copy, without building |
| `build` | Options table | Summary of one synchronous build |
| `job_start` | Options table | Job ID in `id` for one factory or drill field |
| `job_start_bundle` | Options table | Job ID in `id` for a blueprint book |
| `job_status` | Job ID (`id`) | Progress table or `nil` if no active job matches |
| `job_cancel` | Job ID (`id`) | `true` if canceled, otherwise `false` |
| `jobs` | None | Array of progress tables for all active jobs |

Check `error` before using a plan, build summary, or job ID. If the plan
requires a book, `build` and `job_start` return
`mixed-layout-requires-composition`. Use `job_start_bundle` for that plan.

### Planning and construction

For `solve`, pass `plan_surface`, `force`, `targets`, and optional `prefs`.
For 120 electronic circuits per minute, set
`targets = {{kind = "item", name = "electronic-circuit", rate = 120}}`
and `prefs = {unit = "min"}`.

For builds, also pass `stamp_surface` and the build origin, for example
`origin = {x = 0, y = 0}`. Set `mode` to `"classic"` (default) or `"compact"`.
If you already called `solve`, pass its plan unchanged in `result` with the
original targets and settings. Otherwise the build calculates the plan first.

Without `prefs.inserter`, remote calls use the standard inserter. Without
`prefs.belt`, they use the fastest belt you can craft, or the basic belt if
none is available. The same choices apply to rate calculations and construction.
A step with `machine_unavailable = true` needs a machine with no unlocked
crafting recipe. Builds use the planner's limit of 2,000 machines per copy.
If the plan fails to converge, `error` contains `plan-unconverged`.

For remote calls that solve their own targets, pass `material_routing = true`
for **Use co-products** or `material_routing = "auto"` for **Auto**.
Omit the option for **Standard**. The planner's routing limits also apply
to remote calls.

When `result.material_routing == "enabled"`, `result.material_external` lists
planned input rates per copy in units per second. The optional
`result.material_reason` explains when **Auto** uses **Standard** or chooses
another recipe. Unsupported routing returns `material-routing-unsupported`.
If `presentation.material_verified == true`, the connections passed structural
checks. Measure actual output in the placed factory.

### Queued jobs

Queued jobs share a temporary surface by taking turns. A synchronous `build`
returns `stamp-surface-busy` if a job already reserves that surface. A queued
build with `keep = true` keeps its entities and requires an exclusive reservation.
`job_start_bundle` rejects `keep = true`.

To receive the result, specify a registered remote function when queuing the
job, for example `on_done = {interface = "my-mod", func = "done"}`. The
function receives `id` and `out`. Check `out.error` and `out.cancelled`
before using the summary.

With `blueprint_out = true`, a successful result also includes the exported
string in `out.blueprint` for a single layout or `out.blueprint_book` for a
book. Omit the option or set it to `false` for a summary alone. Heating
failures are reported even for summary-only jobs.

In one Factorio 2.1.28 test with 2,000 drills, the longest queue handler
took 270.4 ms with the blueprint string and 18.1 ms for a summary alone.
Timings depend on the layout and system load.

## Diagnostics

**Settings → Save diagnostics** writes a report to
`script-output/aether-architect-debug.txt`, replacing any previous report.
The report includes a test blueprint string when available. Plans that need
a book and factories with more than 200 machines per copy get a report
without a test blueprint.
The report can contain your surface name, targets, and settings. Review it
before sharing.

## License and credits

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
