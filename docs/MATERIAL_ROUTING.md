# Material routing

<a name="русский"></a>

[Player guide](../src/aether-architect/README.md#material-routing) · [Русский](MATERIAL_ROUTING_RU.md)

<a name="english"></a>

This reference describes the current `main` branch.

## Choose a mode

Under **Settings → Material routing**, **Standard** is the default.
Choose **Use co-products** to route eligible co-products, or **Auto** to also
consider compatible recipe alternatives.

Remote calls that solve their own targets use the same modes: omit
`material_routing` for Standard, pass `true` for Use co-products, or pass
`"auto"` for Auto. If you already called `solve`, pass its result to the build
unchanged.

## Supported networks

Eligible steady, nonspoilable item co-products can join a shared belt network
and feed multiple recipes. A shortfall can be fed through a marked supplement
inlet if its planned rate fits one lane of the selected belt. With one eligible
co-product producer, an explicit outside feed can cover all demand through
that inlet under the same lane limit. The producer's co-product then goes to a
separate surplus outlet.

A compatible, exactly balanced internal fluid can join several producers and
consumers on one isolated segment. The build checks that every participating
recipe uses that segment and that it is not overextended.

General recirculation, a shared co-product that must also serve as a target,
and surplus from several producers on a common item network are not supported.
A shared fluid segment does not accept a temperature conflict, an outside
feed, or a fluid that must feed consumers and an outlet at once. These limits
prevent a blocked branch from silently reducing a target.

## When Auto retries

Use co-products can skip an unsuitable fluid recipe during planning, but does
not retry the chosen recipe if the planned connections are rejected. Auto can
try one compatible replacement for an automatically chosen intermediate fluid
recipe if the machine geometry cannot support the required ports. Auto does
not replace a manually selected recipe, change targets or rates, or add or
increase external inputs in the replacement plan.

Unsupported plans report an error. Shared and automatic material layouts are
not delivered if they fail their structural checks. Compact can still deliver
a checked Classic layout if it finds no better candidate.

## Check the result

When present, `material_external` lists how much of each material to supply per
second for one copy. `presentation.material_verified == true` means the
connections passed structural checks; it does not report measured output.
Connect the marked inputs at their planned rates, keep each output separate
and clear, and measure after the factory warms up.

Factorio 2.1.25 checks after blueprint export and reimport covered shared
item networks with full and partial supply, shared fluid networks with two
producers and two consumers (including renamed prototypes with rotated
connections), and an automatic retry for an intermediate fluid. Both
shared-fluid fixtures used checked Classic layouts when Compact found no
practical improvement.
