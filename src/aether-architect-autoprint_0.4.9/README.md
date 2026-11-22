# Aether Architect

A production and mining blueprint planner for Factorio 2.1.

Open **Aether Architect planner** from the shortcut bar. Add products and
target rates, then select equipment and calculate the recipe tree. You can
override recipes and machines, mark ingredients as external, or split
production into identical segments. Plan each mined resource separately.

Choose Classic for the standard layout or enable **Compact & tidy** to search
for a checked layout with a smaller footprint. If the search cannot improve on
Classic, the planner falls back to Classic. Large Classic layouts build over
multiple ticks. When the planner issues a partial blueprint, read its warnings
and notes before placing it.

Select **Create blueprint** to receive the layout in the cursor or inventory.
Connect external belts and pipes at the marked ports, provide power and collect
the outputs. Import or export the result using Factorio's blueprint tools.
**Debug** writes diagnostics and the blueprint string, when available, to
`script-output/aether-architect-debug.txt`.

The interface is available in English and Russian. The installation ZIP uses
the existing Factorio mod ID so it can update the 0.4.7 release.

## Credits and license

Aether Architect builds on [AutoPrint](https://mods.factorio.com/mod/autoprint)
by edm and [AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed)
by AikoKiss. The MIT license and original copyright notices are in
[LICENSE](LICENSE). The upstream package is identified in [UPSTREAM.json](UPSTREAM.json).
