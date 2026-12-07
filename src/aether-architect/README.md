# Aether Architect

A production and mining blueprint planner for Factorio 2.1. Space Age is optional.

Place the ZIP in the Factorio mods folder without extracting it and enable the mod.

## Planning

Open **Aether Architect planner** from the shortcut bar. Add products and
target rates, select equipment and calculate the recipe tree. You can override
recipes and machines, mark resources as external, and split production into
identical segments. Plan each mined resource separately.

Targets use normal quality. Rates can be entered per second, per minute, or
in full belts of the selected tier. Fluid rates use units per second in belt mode.

Classic layouts build over multiple ticks. **Compact & tidy** searches for a
checked layout with a smaller footprint and may fall back to Classic.
Large layouts can take several minutes. Factory jobs can be cancelled.
The planner checks production conditions on the current surface.

## Blueprint

Select **Create blueprint** to receive it in your cursor or inventory.
Connect resources at the marked ports, supply
power and collect products, spoilage and surplus by-products.
On Aquilo, supply heat at the marked inlets as specified in the description.

The output estimate assumes nominal supply and clear outlets.
Complex factories may take longer to reach the planned rate after startup
while belts and machine input buffers fill. Measure output once it stabilizes.
Read warnings before placing a partial blueprint. Measure small batches
and probabilistic products over multiple cycles.

**Debug** writes diagnostics and the blueprint string, when available, to
`script-output/aether-architect-debug.txt`.

## Credits and license

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
