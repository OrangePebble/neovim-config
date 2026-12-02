return {
	"jpalardy/vim-slime",
	cmd = { "SlimeConfig", "SlimeSend", "SlimeSend1" },
	init = function()
		vim.g.slime_target = "tmux"
		vim.g.slime_no_mappings = 1
		vim.g.slime_bracketed_paste = 1
	end,
}
