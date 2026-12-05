-- Better window functionality and terminal integrations.
return {
	"mrjones2014/smart-splits.nvim",
	lazy = false,
	dependencies = {
		{ "smart-splits-nvim/backend-tmux", main = "smart-splits-backend-tmux" },
	},
	opts = {
		mux = {
			backend = "smart-splits-backend-tmux",
		},
		move = {
			at_edge = "stop",
		},
		swap = {
			move_cursor = true,
		},
		resize = {
			amount = 1,
		},
	},
}
