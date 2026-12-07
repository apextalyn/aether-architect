-- Register the shortcut that opens the planner.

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
