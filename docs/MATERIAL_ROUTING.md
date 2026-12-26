# Material routing

**English** · [Русский](MATERIAL_ROUTING_RU.md)

This reference describes the `main` branch. For instructions on using the
planner, see the [player guide](../src/aether-architect/README.md#material-routing).

## Choose a mode

Open **Settings → Material routing**, choose a mode, and select **Calculate**.
For [remote builds](../src/aether-architect/README.md#remote-builds), set
`material_routing` in the call that calculates the plan.

| Planner mode | `material_routing` | How it works |
| --- | --- | --- |
| **Standard** (default) | Omit the option | Use the usual belt and pipe routes. |
| **Use co-products** | `true` | Route eligible co-products to other recipes in the factory. |
| **Auto** | `"auto"` | Also allow one alternative recipe when the planned connections are unsuitable. |

If you already called `solve`, pass its result to the build unchanged.

## Supported networks

The planner limits shared routes to prevent blockages. General recirculation
is unsupported. If a chain needs its own co-product to start, supply a
prerequisite externally. Adding an unrelated chain won't break the cycle.

### Items

An intermediate product can supply a recipe and still have its own output
target. For example, a factory can make electronic circuits for advanced
circuits and export some electronic circuits. The limits below apply to
co-products from a recipe with two outputs.

- **Recipe.** Use at most two item ingredients, no fluids, and exactly two
  nonperishable item outputs. Set the main product as a target. Only the
  co-product can feed other steps, and it cannot also be a target.
- **Shortfall.** Supply the difference through the marked inlet. The rate
  must fit on one lane of the selected belt.
- **Surplus.** With one producer, **External** lets you supply the full
  demand through that lane and send the unused co-product to a separate
  outlet. Shared belts cannot drain surplus from multiple producers.

### Fluids

- **Ports.** Recipes with multiple fluid outputs must use only fluids.
  Inputs and outputs must face opposite sides of the machine. Leave at
  least one tile between ports on the same side.
- **Shared pipes.** Several producers and consumers can share one isolated
  segment if rates balance exactly and temperatures are compatible. No
  outside feed or surplus outlet is allowed. The generator checks connections
  and the game's segment size limit.

## When Auto retries

For an intermediate fluid with a multi-output recipe, **Use co-products**
requires a manual selection. For remote calls, set `prefs.recipe_for["fluid/<name>"]`
to the recipe name. The planner can skip unsuitable recipes during selection.
If the chosen route fails, it won't retry.

**Auto** can choose the recipe itself. If the machine's ports are unsuitable,
it can try one alternative during planning. This preserves manual choices,
products, and target rates without adding or increasing external inputs.

## Check the result

`solve` returns the plan directly. For `material-routing-unsupported`, check
`detail.reason`. A value of `material-cold-start` means the chain needs an
outside supply to start.

| Field | Meaning |
| --- | --- |
| `result.material_routing == "enabled"` | The plan uses co-product routing. |
| `result.material_external` | Total external supply across all inlets of each material, per second per copy. |
| `result.material_reason` | Why **Auto** chose another recipe or used **Standard**, when available. |
| `out.presentation` | For a single factory, `material_verified == true` confirms structural checks. |
| `out.bundle.members[i].presentation` | The same check for the factory in a book. |

The generator withholds shared and automatic layouts that fail verification.
A build error containing `material-route-unverified:` identifies the failed
check. **Compact** may fall back to a verified **Classic** layout.

Measure output separately after warm-up. Supply the marked inputs at the
planned rates and keep outputs separate and clear.

### Test coverage

In Factorio 2.1.28, the routing tests reimported blueprints and measured
delivery for 10 minutes after a 20-minute warm-up. They covered full and
partial item supply, shared fluids, and an automatic recipe change for an
intermediate fluid. For both shared-fluid layouts, including one with rotated
ports, **Compact** kept **Classic** because no alternative improved on it.
[Test co-product routing](BUILD.md#test-co-product-routing).
