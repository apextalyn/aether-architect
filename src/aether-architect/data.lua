-- Aether Architect data stage: a single shortcut that opens the planner GUI.
-- The factory is synthesized on a hidden surface and handed to the player as
-- a blueprint, so no selection tool is needed.

data:extend({
	{
		type = "shortcut",
		name = "aether-architect-planner",
		action = "lua",
		icon = "__aether-architect__/graphics/shortcut.png",
		icon_size = 64,
		small_icon = "__aether-architect__/graphics/shortcut-small.png",
		small_icon_size = 32,
		order = "b[blueprints]-x[aether-architect]",
	},
})
