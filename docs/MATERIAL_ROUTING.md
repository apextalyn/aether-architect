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

The planner limits shared routes to avoid blocked branches that reduce
output. General recirculation is unsupported. If a chain needs its own
co-product to start, supplying a prerequisite externally can break the
cycle. Adding an unrelated production chain cannot resolve that dependency.

### Items

Several recipes can use the same steady supply of a nonperishable co-product.
If production falls short, supply the difference through the marked
supplemental inlet. The planned input rate must fit on one lane of the
selected belt.

With one eligible producer, you can mark the co-product **External** and
supply the entire demand through that inlet. The same lane limit applies.
The factory sends the unused co-product to a separate surplus outlet.
A shared co-product cannot also be a target. A shared belt network cannot
handle surplus from multiple producers.

### Fluids

Several producers and consumers can share one isolated pipe segment if
their planned rates balance exactly and their temperature requirements
agree. The segment must stay internal, with no external supply or outlet.
The generator checks that all participating recipes connect to that segment
and that the segment stays within the game's size limit.

## When Auto retries

**Use co-products** can skip an unsuitable fluid recipe during planning.
Once it chooses a recipe, it does not retry if the connections fail the
layout check.

If the machine's ports cannot support the planned connections, **Auto**
can try one alternative to an automatically selected recipe, including a
recipe for an intermediate fluid. The replacement must preserve manual
recipe choices, target products, and target rates. It cannot require a new
external input or increase an existing one.

Unsupported routing requests return `material-routing-unsupported`.
If a chain cannot start on its own, check for `material-cold-start` in
`detail.reason`. The generator withholds shared and automatic material
layouts that fail structural checks. If **Compact** finds no practical
improvement, it can use a verified **Classic** layout.

## Check the result

- `result.material_routing == "enabled"` indicates that the plan uses
  co-product routing. `result.material_external` gives the total external supply
  per material in units per second for one copy, across all its inlets.
- When present, `result.material_reason` explains why **Auto** chose another
  recipe or used **Standard** routing.
- `presentation.material_verified == true` confirms that the connections
  passed structural checks. Measure output separately after the factory
  warms up. Supply the marked inputs at the planned rates and keep the
  outputs separate and clear.

Historical Factorio 2.1.25 tests covered shared item networks with full
and partial supply, shared fluid networks with two producers and two
consumers (including renamed prototypes with rotated connections), and
an automatic retry for an intermediate fluid. The tests exported and
reimported the blueprints. In both shared-fluid cases, **Compact** found
no practical improvement and used a verified **Classic** layout. To check
the current ZIP, follow the [co-product routing tests](BUILD.md#test-co-product-routing).
