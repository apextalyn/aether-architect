# Aether Architect

A production and mining blueprint planner for Factorio 2.1. Space Age is optional.

Open **Aether Architect planner** from the shortcut bar. Add products and
target rates, then select equipment and calculate the recipe tree. You can
override recipes and machines, mark ingredients as external, or split
production into identical segments. Plan each mined resource separately.
Targets use normal quality. Rates can be entered per second, per minute, or
in full belts of the selected tier. Fluid rates use units per second in belt mode.

Choose Classic for the standard layout or enable **Compact & tidy** to search
for a checked layout with a smaller footprint. If the search cannot improve on
Classic, the planner can fall back to Classic. Classic factory layouts build over
multiple ticks. Use **Cancel** while a factory job is running. Large Compact
layouts can take several minutes. The planner checks the surface you are on. Read the warnings
and notes before placing a partial blueprint.

Select **Create blueprint** to receive the layout in the cursor or inventory.
Connect external belts and pipes at the marked ports, provide power and collect
the outputs, including spoilage and surplus by-products. On Aquilo, supply heat at
the marked inlets at the power and temperature given in the description.
The output estimate assumes nominal supply and clear outlets. Measure small
batches and probabilistic products over multiple cycles. Import or export the
result using Factorio's blueprint tools.
**Debug** writes diagnostics and the blueprint string, when available, to
`script-output/aether-architect-debug.txt`.

The interface is available in English and Russian. Install the
`aether-architect_<version>.zip` file in the Factorio mods folder and enable
**Aether Architect**. Its mod ID is `aether-architect`. Disable any older
pre-release build before using it. The planner starts with fresh settings.

## Credits and license

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
