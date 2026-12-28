# Aether Architect

Plan production in Factorio and generate factory blueprints from target rates.
The planner supports English and Russian.

[Project overview](https://github.com/apextalyn/aether-architect) · [v0.8.0 release notes](https://github.com/apextalyn/aether-architect/releases/tag/v0.8.0) ·
[Guide bundled with v0.8.0](https://github.com/apextalyn/aether-architect/blob/v0.8.0/src/aether-architect/README.md)

[Install](#install) · [Plan](#plan-production) · [Example](#example-factory) ·
[Blueprints](#using-the-blueprint) · [Material routing](#material-routing) ·
[Remote API](#remote-builds) · [Diagnostics](#diagnostics)

## Install

Requires **Factorio 2.1**. Space Age is optional.

- **In game** — Open **Mods → Explore**, find [Aether Architect](https://mods.factorio.com/mod/aether-architect), and select **Install**.
- **Manual install** — Put the [v0.8.0 mod ZIP](https://github.com/apextalyn/aether-architect/releases/download/v0.8.0/aether-architect_0.8.0.zip) in your Factorio mods folder without extracting it. Enable **Aether Architect** in **Mods → Manage**.
- **Update** — In **Mods → Updates**, select **Aether Architect** and choose **Update selected**.

> **Updating from v0.7.4** — Finish any builds you want to keep. The update
> cancels unfinished jobs and keeps your targets, compatible settings, and
> [blueprints or books awaiting delivery](#using-the-blueprint).

Reopen the planner and select **Calculate**. Review machine counts and input
rates, then create a new blueprint or book. Restart any canceled jobs you
still need. Existing factories and blueprints stay as they are. The planner
leaves older temporary surfaces untouched if it can't verify ownership.

**Older saves.** If you used `aether-architect-autoprint`, set up the planner
again. Before opening an old save, use [v0.7.3](https://github.com/apextalyn/aether-architect/releases/tag/v0.7.3)
or later. Version 0.6.0 could modify an existing surface named `aether-architect-scratch`.
Versions 0.6.1 through 0.7.2 could modify or delete surfaces whose names
matched the planner's temporary surfaces.

## Plan production

1. Open **Aether Architect planner** from the shortcut bar. Choose a unit,
   select **Add product**, choose a normal-quality item or a fluid, and
   enter a positive rate.
2. In **Settings**, choose equipment, reserve, and segments. Select **Calculate**
   to review the plan. Recalculate after changing these settings.
3. Under **Production**, choose a recipe or machine where available. To supply
   an ingredient yourself, mark it **External**. This clears its recipe choice
   and vice versa. Select **Auto** to reset a choice. The plan updates immediately.
4. Choose **Classic** or **Compact** under **Layout**, then select **Create blueprint**
   or [**Create blueprint book**](#mining-and-blueprint-books).

The planner uses unlocked recipes for your surface. It prefers machines you
can craft and warns you if a required machine is unavailable. You can still
plan ahead. Recalculate after a change of surface, force, or research.

### Example factory

To reproduce the [planner settings](https://github.com/apextalyn/aether-architect/blob/main/assets/screenshots/planner.png)
and [factory layout](https://github.com/apextalyn/aether-architect/blob/main/assets/screenshots/factory.png)
from Factorio Sandbox, start with a target of **120 electronic circuits per minute**.

| Setting | Value |
| --- | --- |
| Layout | **Classic**, **1 segment**, **Reserve** set to **Off** |
| Material routing | **Standard** |
| Equipment | **Fast transport belt** and **Fast inserter** |
| Machine | **Assembling machine 2** for copper cable and electronic circuits |
| External inputs | 3 copper plates/s at the upper input, 2 iron plates/s at the lower input |

Select **Calculate**, mark both plate types as **External**, and choose the
machines. Create and [place the blueprint](#place-and-connect-the-factory).
The two upper assemblers make copper cable for the two circuit assemblers below.

After reimport, the factory produced and delivered 120 electronic circuits/min
in Factorio 2.1.28 with and without Space Age. Each test measured 10 in-game
minutes of output after a 20-minute warm-up.

### Rates, reserve, and segments

The unit next to **Add product** applies to all rows. Choose rates per minute
(default), per second, or in full belts of the selected tier. In belt mode,
enter fluids per second. Changing units keeps the numbers you entered.
For example, switching from 120/min to /s gives 120/s. Enter 2 to keep the original rate.

| Setting | Effect |
| --- | --- |
| **Reserve** → **Off** (default) | Plan for the full target. Rounding machine counts up adds no extra ingredient demand. |
| **Reserve** → **Auto** | Add spare capacity when a step needs several output belts. |
| **Reserve** → **1 %**, **2 %**, **5 %** | Add a fixed margin. Machine counts and ingredient rates can increase. |
| **Segments** | Split each target among identical copies. For 120 circuits/min in two segments, place two copies rated at 60/min each. |

The plan accounts for machine and surface effects, productivity limits,
burner efficiency, and the speed of the selected belts and inserters.
**Reserve** can increase capacity and input rates. Where available, the
circuit network still regulates output at the requested rate per copy.

Supply each copy separately. Rounding can increase the total machine count.
The build limit is **2,000 machines per copy**, including drills. For books,
count one copy of each layout together. If you exceed the limit, use more
segments or lower the target.

### Layout and generation

**Classic** builds the standard layout and all drill fields. **Compact**
compares factory layouts by footprint, shape, equipment, and connections.
If no verified alternative improves on **Classic**, the planner uses the
standard layout when available.

Generation runs across game ticks. Comparing layouts can take longer in
**Compact**, and exporting a large blueprint can briefly pause the game.
Closing the planner leaves the job running. Reopen it and select **Cancel**
to stop just that job. Failed and canceled jobs clear their own temporary
structures.

Disconnecting cancels your build but keeps your targets, settings, and any
blueprints or books awaiting delivery. Removing a player clears their data.

### Material flows

The preview shows planned rates per second for one copy, even for targets
entered per minute.

- **Production** shows recipe cycles for the whole row. One cycle can yield
  several items. Hover over the recipe to see why it was chosen, if available.
- **External inputs** shows how much of each ingredient to supply.
- **Material flows** shows demand, external supply, and surplus. Hover over a
  material for dependencies and available allocation and inlet details.
  **Calculate** refreshes the rates without changing the panel's open or closed state.

## Using the blueprint

The planner puts the result in your cursor or inventory. If both are full,
clear your cursor or free an inventory slot. Reopen the planner and select
the matching button below. The saved result survives closing the window
and reloading the game.

| Result | Collect after making room | Discard only if recovery fails |
| --- | --- | --- |
| Blueprint | **Take blueprint** | **Discard saved blueprint** |
| Book | **Take blueprint book** | **Discard saved book** |

### Place and connect the factory

1. Read the description before building. For a segmented plan, the title
   shows the total target and copy count. The description gives the target
   and estimated output per copy or explains why the estimate is unavailable.
2. Supply power and connect the marked inputs. For an offset label, follow
   the arrows and tile counts from the matching resource icon. Directions
   assume an unrotated blueprint. On Aquilo, supply heat as described.
3. Keep outputs clear, including separate outlets for spoilage and surplus.
   Let belts and machines fill, then measure output over several cycles.
   Allow longer for low rates, large batches, or random yields. If a
   production line also feeds another recipe, its output belt can take
   longer to fill. Check the rate at the marked outlet.

**Returned ingredients.** A final recipe that produces an item and returns
one ingredient can reuse that ingredient. Supply the shortfall continuously.
If the recipe recovers the full input and no other recipe starts it, feed the
inlet marked **Starter batch** until every machine runs. Keep the separate
return outlet clear. Marking the ingredient **External** supplies the full
amount and sends all returns to that outlet.

**Partial blueprint.** Check the connection warnings. Some fluid connections
or heating systems need manual work. You can also change the recipe or
machine, or supply an intermediate product from outside.

**Layout icons.** **Classic** shows up to four distinct products in target
order. **Compact** shows up to three followed by the C signal. The percentage
compares width × height, including labels. A Compact footprint of 80% saves
20% of the Classic area.

### Mining and blueprint books

Add the mined item as a product on a surface with that resource. Selecting
a recipe switches to manufacturing. Choose **Auto** to return to mining
when a compatible drill is available.

- **One field.** Place it over the deposit and supply power. Collect all
  products on the east side before rotation. The planner reserves belt space
  for every product and counts only the requested item toward the target.
  The estimate allows for drill unloading time. Actual output depends on
  deposit coverage and random yields. Mining with fluid inputs is unsupported.
- **Several fields or a mix of mining and manufacturing.** Select **Calculate**,
  review the layouts, then select **Create blueprint book**. The planner
  delivers the book when all layouts are ready. Titles and icons identify
  products. The description flags manual connections and any **Classic** fallback.

Place the factory separately and connect its inputs yourself. The book
reserves no drill output for the factory. Place the indicated number of
copies of each layout. Copy instructions stay with blueprints removed from the book.

## Material routing

Choose a mode under **Settings → Material routing**, then select **Calculate**.

| Mode | When to use it |
| --- | --- |
| **Standard** (default) | Use the usual belt and pipe connections. |
| **Use co-products** | Feed eligible co-products to other recipes. Choose a multi-output fluid recipe manually for an intermediate fluid. |
| **Auto** | Let the planner choose that recipe and try one alternative if the machine's ports are unsuitable. |

**Use co-products** can skip unsuitable recipes during planning. If routing
fails for the chosen recipe, it won't try another. **Auto** preserves manual
choices and targets without adding or increasing external inputs. The preview
shows any change of recipe or fallback to **Standard**.

- Mark a resource **External** to supply it yourself. In supported layouts,
  the unused co-product leaves through a separate outlet.
- Keep shared fluid segments balanced and isolated. They cannot accept
  outside feeds or drain surplus. Supply any ingredients needed to start a chain.

If a co-product connection fails verification, the planner explains why
and withholds the blueprint. Clear the flagged recipe, change the targets,
or select **Standard**. A successful check confirms the connections.
Measure actual output after the factory warms up.
See [supported networks and limits](https://github.com/apextalyn/aether-architect/blob/main/docs/MATERIAL_ROUTING.md#supported-networks).

## Remote builds

> **Remote builds** require a separate, disposable `stamp_surface`. Factory builds
> copy properties from `plan_surface` to the entire `stamp_surface` and clear the
> build area. Never use a live game surface, even if the area is empty.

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

This example plans 120 electronic circuits per minute on Nauvis in two copies.
Run it from a mod event handler with the recipe unlocked.

```lua
local args = {
    plan_surface = game.surfaces.nauvis,
    force = game.forces.player,
    targets = {{kind = "item", name = "electronic-circuit", rate = 120}},
    prefs = {unit = "min", segments = 2},
}
local result = remote.call("aether-architect", "solve", args)
if result.error then
    log(result.error)
    return
end
log(result.requested["item/electronic-circuit"])
```

`solve` returns the plan directly. The example logs **1 circuit/s per copy**.
`result.steps` lists recipes, machines, and counts. Check `machine_unavailable`
on each step for machines without an unlocked crafting recipe.

| Argument | Value |
| --- | --- |
| `plan_surface`, `force` | A `LuaSurface` for production conditions and a `LuaForce` for research |
| `targets` | List of products with `kind` (`"item"` or `"fluid"`), prototype `name`, and positive `rate` |
| `prefs.unit` | `"s"` (remote default), `"min"`, or `"belt"` (fluids stay per second) |
| `prefs.belt`, `prefs.inserter` | Prototype names. The defaults are the fastest craftable belt (basic belt if none) and the standard inserter. |
| `prefs.segments` | Positive integer. The planner divides each target equally among the copies. Invalid values default to one copy. |
| `prefs.surplus` | Reserve setting as a string. Use `"off"` (default), `"auto"`, `"1"`, `"2"`, or `"5"`. |
| `prefs.external` | Map product keys such as `"item/iron-plate"` to `true` for outside supply. A value of `false` keeps automatic planning. |
| `prefs.recipe_for`, `prefs.machine_for` | Map product keys to recipe names and recipe names to machine names, respectively. |
| `material_routing` | Omit for **Standard**, use `true` for **Use co-products** or `"auto"` for **Auto** when solving. |
| `stamp_surface`, `origin` | A separate `LuaSurface` and coordinates such as `{x = 0, y = 0}` for builds |
| `mode` | `"classic"` (default) or `"compact"` |
| `result` | Optional plan from `solve`. Keep it unchanged with its original targets and settings. |

**Input rates.** Read `result.missing` for standard routing. When
`result.material_routing == "enabled"`, read `result.material_external`.
Both use units per second per copy. The optional `result.material_reason`
explains automatic recipe changes or fallback to **Standard**.

**Synchronous export.** Pass a `LuaItemStack` holding a blank blueprint
as `args.blueprint`. `build` writes to that stack and returns a summary.
`out.result` is present only when `build` calculated the plan itself.

**Errors.** Invalid surfaces, malformed options, and incomplete production steps
can return `bad-args:` with details before a job enters the queue. An invalid
target rate returns `invalid-target-rate` with the row number in `detail`.
If the calculation fails to converge, `solve` returns `plan-unconverged`. Builds above
2,000 machines per copy return an error starting with `plan-too-big:`.
For `material-routing-unsupported`, inspect `detail.reason`. A later
`material_verified == true` confirms structural checks only.
See [how to check the result](https://github.com/apextalyn/aether-architect/blob/main/docs/MATERIAL_ROUTING.md#check-the-result).

### Queued jobs

Queued jobs share a temporary surface by taking turns. A synchronous `build`
returns `stamp-surface-busy` if a job already reserves that surface. A queued
build with `keep = true` keeps its entities and requires an exclusive reservation.
Keep planning surfaces separate from every reserved build surface.
`job_start_bundle` rejects `keep = true`.

To receive the result, specify a registered remote function when queuing the
job, for example `on_done = {interface = "my-mod", func = "done"}`. The
function must still be registered when the job ends. It receives `id` and
`out`. Check `out.error` and `out.cancelled` before using the summary.
`job_status` returns `nil` once the job ends, so save the result in the callback.

With `blueprint_out = true`, a successful result also includes the exported
string in `out.blueprint` for a single layout or `out.blueprint_book` for a
book. Omit the option or set it to `false` for a summary alone. Heating
failures are reported even for summary-only jobs.

For a book, `out.bundle.segments` gives the number of copies of each layout.
Each entry in `out.bundle.members` has the original `targets` for that layout
and its `requested` rates per copy in units per second.

A mod update cancels unfinished jobs. The callback receives
`out.cancelled = "configuration"`. Submit a new request if you still need
the layout.

## Diagnostics

Finish the current job and collect any saved blueprint or book to enable
**Settings → Save diagnostics**. Each report replaces the previous one at
`script-output/aether-architect-debug.txt`.

The report includes a test blueprint string when available, except for books
and factories over 200 machines per copy. Review the surface name, targets,
settings, and blueprint before sharing.

## License and credits

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
