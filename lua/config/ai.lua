local M = {}
local references = {
	"selection",
	"file",
	"word",
	"text",
	"diagnostics",
	"diagnostics_line",
	"diagnostics_buffer",
	"diagnostics_all",
	"quickfix",
	"function",
	"class",
	"this",
}
local selected_config ---@type {socket_name:string, target_pane:string}?

---@class AiContext
---@field buf integer
---@field path string
---@field row integer
---@field col integer
---@field word string
---@field text string
---@field range? {from:integer[], to:integer[], kind:string}
---@field diagnostics vim.Diagnostic[]
---@field diagnostics_all vim.Diagnostic[]
---@field quickfix {items:vim.quickfix.entry[], title:string}

local function warn(message)
	vim.notify(message, vim.log.levels.WARN, { title = "AI" })
end

local function path_reference(path, cwd)
	return path ~= "" and (vim.fs.relpath(cwd, path) or path) or "[No Name]"
end

local function location(ctx, cwd)
	if ctx.path == "" then
		return
	end
	local path, range = path_reference(ctx.path, cwd), ctx.range
	if not range then
		return ("%s:L%d"):format(path, ctx.row)
	end
	local from, to = range.from, range.to
	if range.kind == "line" then
		return from[1] == to[1] and ("%s:L%d"):format(path, from[1]) or ("%s:L%d-L%d"):format(path, from[1], to[1])
	end
	if from[1] == to[1] then
		return ("%s:L%d:C%d-C%d"):format(path, from[1], from[2], to[2])
	end
	return ("%s:L%d:C%d-L%d:C%d"):format(path, from[1], from[2], to[1], to[2])
end

---@return AiContext
local function capture()
	local buf, cursor = vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)
	local ctx = {
		buf = buf,
		path = vim.api.nvim_buf_get_name(buf),
		row = cursor[1],
		col = cursor[2] + 1,
		word = vim.fn.expand("<cword>"),
		text = vim.api.nvim_get_current_line(),
		diagnostics = vim.diagnostic.get(buf),
		diagnostics_all = vim.diagnostic.get(),
		quickfix = vim.fn.getqflist({ items = 0, title = 0 }),
	}
	local mode = vim.fn.mode()
	if mode:match("^[vV\22]") then
		local first, last = vim.fn.getpos("v"), vim.fn.getpos(".")
		local opts = { type = mode, exclusive = vim.o.selection == "exclusive" }
		ctx.text = table.concat(vim.fn.getregion(first, last, opts), "\n")
		local positions = vim.fn.getregionpos(first, last, opts)
		if #positions > 0 then
			first, last = positions[1][1], positions[#positions][2]
			ctx.range = {
				from = { first[2], math.max(1, first[3]) },
				to = { last[2], math.max(1, last[3]) },
				kind = mode == "V" and "line" or mode == "v" and "char" or "block",
			}
		end
		vim.cmd("normal! \27")
	end
	return ctx
end

local function diagnostics(ctx, cwd, scope)
	local row, col = ctx.row - 1, ctx.col - 1
	local found = vim.tbl_filter(function(d)
		if scope == "all" then
			return not ctx.range or (d.lnum + 1 >= ctx.range.from[1] and d.lnum + 1 <= ctx.range.to[1])
		elseif scope == "buffer" then
			return true
		end
		local last = d.end_lnum or d.lnum
		return row >= d.lnum
			and row <= last
			and (
				scope == "line"
				or ((row ~= d.lnum or col >= d.col) and (row ~= last or col <= (d.end_col or math.huge)))
			)
	end, scope == "all" and ctx.diagnostics_all or ctx.diagnostics)
	if #found == 0 then
		return
	end
	local lines = { "Diagnostics:" }
	for _, d in ipairs(found) do
		local path = path_reference(vim.api.nvim_buf_get_name(d.bufnr), cwd)
		local source = d.source and (" (" .. d.source .. ")") or ""
		lines[#lines + 1] = ("- %s:L%d:C%d%s: %s"):format(
			path,
			d.lnum + 1,
			d.col + 1,
			source,
			vim.trim(d.message:gsub("%s+", " "))
		)
	end
	return table.concat(lines, "\n")
end

local function symbol_name(node, buf)
	if not node then
		return
	end
	local name = node:field("name")[1]
	if name then
		return vim.trim(vim.treesitter.get_node_text(name, buf):gsub("%s+", " "))
	end
	if node:type():match("identifier$") or node:type() == "operator_name" or node:type() == "destructor_name" then
		return vim.treesitter.get_node_text(node, buf)
	end
	-- Follow declaration wrappers and C/C++ declarators, but never search the body.
	for _, field in ipairs({ "declaration", "definition", "declarator" }) do
		name = symbol_name(node:field(field)[1], buf)
		if name then
			return name
		end
	end
	-- Anonymous functions/classes may have a name supplied by an assignment.
	local parent = node:parent()
	if parent and (parent:field("value")[1] == node or parent:field("right")[1] == node) then
		return symbol_name(parent:field("name")[1] or parent:field("left")[1], buf)
	end
end

local function symbol(ctx, cwd, kind)
	if ctx.path == "" or not vim.treesitter.get_parser(ctx.buf, nil, { error = false }) then
		return
	end
	local range = require("nvim-treesitter-textobjects.shared").textobject_at_point(
		"@" .. kind .. ".outer",
		"textobjects",
		ctx.buf,
		{ ctx.row, ctx.col - 1 }
	)
	if range then
		-- Tree-sitter's end is exclusive; column zero ends on the previous line.
		local last = range[4] + (range[5] > 0 and 1 or 0)
		local reference = location({
			path = ctx.path,
			range = { from = { range[1] + 1, 1 }, to = { last, 1 }, kind = "line" },
		}, cwd)
		local node = vim.treesitter.get_node({ bufnr = ctx.buf, pos = { range[1], range[2] } })
		while node do
			local _, _, row, col = node:range()
			if row > range[4] or (row == range[4] and col >= range[5]) then
				break
			end
			node = node:parent()
		end
		local name = symbol_name(node, ctx.buf)
		return (name and (kind .. " " .. name) or kind) .. " " .. reference
	end
end

local function context_value(name, ctx, cwd)
	if name == "selection" or name == "this" then
		return location(ctx, cwd)
	elseif name == "file" then
		return ctx.path ~= "" and "@" .. path_reference(ctx.path, cwd) or nil
	elseif name == "word" or name == "text" then
		return ctx[name]
	elseif name:match("^diagnostics") then
		local scopes = {
			diagnostics = "cursor",
			diagnostics_line = "line",
			diagnostics_buffer = "buffer",
			diagnostics_all = "all",
		}
		return scopes[name] and diagnostics(ctx, cwd, scopes[name])
	elseif name == "function" or name == "class" then
		return symbol(ctx, cwd, name)
	elseif name == "quickfix" and #ctx.quickfix.items > 0 then
		local lines = { "Quickfix: " .. ctx.quickfix.title }
		for _, item in ipairs(ctx.quickfix.items) do
			local path = item.filename
				or (item.bufnr and item.bufnr > 0 and vim.api.nvim_buf_get_name(item.bufnr) or "")
			lines[#lines + 1] = ("- %s:L%d:C%d: %s"):format(path_reference(path, cwd), item.lnum, item.col, item.text)
		end
		return table.concat(lines, "\n")
	end
end

function M.render(message, ctx, cwd)
	local valid = true
	local rendered = message:gsub("%b{}", function(reference)
		local name = reference:sub(2, -2)
		local value = context_value(name, ctx, cwd)
		if not value or value == "" then
			warn("Context unavailable or unknown: " .. reference)
			valid = false
		end
		return value or reference
	end)
	return valid and rendered or nil
end

function M.new()
	return setmetatable({}, { __index = M })
end

function M:enabled()
	return vim.bo.filetype == "snacks_input" and vim.b.ai_context_input == true
end

function M:get_trigger_characters()
	return { "{" }
end

function M:get_completions(context, callback)
	local start = context.line:sub(1, context.cursor[2]):match("(){[%a_]*$")
	local items = {}
	if start then
		local finish = context.cursor[2] + #context.line:sub(context.cursor[2] + 1):match("^[%a_]*}?")
		for index, name in ipairs(references) do
			items[#items + 1] = {
				label = "{" .. name .. "}",
				sortText = ("%02d"):format(index),
				kind = require("blink.cmp.types").CompletionItemKind.Enum,
				textEdit = {
					newText = "{" .. name .. "}",
					range = {
						start = { line = context.cursor[1] - 1, character = start - 1 },
						["end"] = { line = context.cursor[1] - 1, character = finish },
					},
				},
			}
		end
	end
	callback({ items = items })
end

local function highlights(text)
	local result = {}
	for first, name, last in text:gmatch("(){([%a_]*)}?()") do
		for _, reference in ipairs(references) do
			if vim.startswith(reference, name) then
				result[#result + 1] = { first - 1, last - 1, "AiContextReference" }
				break
			end
		end
	end
	return result
end

local function tmux(config, args)
	if vim.fn.executable("tmux") == 0 then
		vim.notify("tmux is not installed", vim.log.levels.ERROR, { title = "AI" })
		return
	end
	local cmd = {
		"tmux",
		config.socket_name:sub(1, 1) == "/" and "-S" or "-L",
		config.socket_name,
	}
	local result = vim.system(vim.list_extend(cmd, args), { text = true }):wait()
	if result.code ~= 0 then
		vim.notify("tmux query failed: " .. (result.stderr or ""), vim.log.levels.ERROR, { title = "AI" })
		return
	end
	return result.stdout
end

local function agent_processes()
	if vim.fn.executable("ps") == 0 then
		vim.notify("ps is not installed", vim.log.levels.ERROR, { title = "AI" })
		return
	end
	local result = vim.system({
		"ps",
		"-u",
		tostring(vim.uv.getuid()),
		"-o",
		"pid=,ppid=,pgid=,tpgid=,comm=,args=",
	}, { text = true }):wait()
	if result.code ~= 0 then
		vim.notify("Agent discovery failed: " .. (result.stderr or ""), vim.log.levels.ERROR, { title = "AI" })
		return
	end
	local processes, agents = {}, {}
	for line in result.stdout:gmatch("[^\n]+") do
		local pid, parent, group, foreground, command, args =
			line:match("^%s*(%d+)%s+(%d+)%s+(%d+)%s+([%-]?%d+)%s+(%S+)%s+(.*)$")
		if not pid then
			warn("Unexpected process information")
			return
		end
		local executable = vim.fs.basename(args:match("^%S+") or "")
		local agent
		if executable == "pi" or command == "pi" then
			agent = "Pi"
		elseif executable == "copilot" or command == "copilot" then
			agent = "Copilot CLI"
		elseif executable == "node" or executable == "nodejs" then
			for argument in args:gmatch("%S+") do
				if argument:match("%.[cm]?js$") then
					if
						(argument:find("/github-copilot-cli/", 1, true) or argument:find("/@github/copilot/", 1, true))
						and not argument:find("language-server", 1, true)
					then
						agent = "Copilot CLI"
					elseif argument:find("%f[%w_]pi%-coding%-agent%f[^%w_]") then
						agent = "Pi"
					end
					break
				end
			end
		end
		processes[tonumber(pid)] = {
			parent = tonumber(parent),
			command = command,
			agent = agent,
			foreground = tonumber(group) == tonumber(foreground),
		}
	end
	for pid, process in pairs(processes) do
		if process.agent and process.foreground then
			local agent, seen = process.agent, {}
			while processes[pid] and not seen[pid] do
				local ancestor = processes[pid]
				if ancestor.command == "nvim" then
					break
				end
				seen[pid] = true
				agent = ancestor.agent or agent
				agents[pid] = agent
				pid = ancestor.parent
			end
		end
	end
	return agents
end

local function target(config)
	local output = tmux(config, {
		"display-message",
		"-p",
		"-t",
		config.target_pane,
		"#{pane_id}\t#{pane_dead}\t#{pane_pid}\t#{pane_current_path}",
	})
	if not output then
		return
	end
	local agents = agent_processes()
	if not agents then
		return
	end
	local id, dead, pid, cwd = output:match("^(%%%d+)\t([01])\t(%d+)\t(.-)\n?$")
	if not id or id == vim.env.TMUX_PANE or dead == "1" or not agents[tonumber(pid)] then
		warn("Select a live external Pi/Copilot pane, not Neovim's own pane")
		return
	end
	return { id = id, cwd = cwd }
end

local function choose_target(on_choice, cancel_single)
	local config = {
		socket_name = vim.env.TMUX and vim.env.TMUX:match("^[^,]+") or "default",
	}
	local output = tmux(config, {
		"list-panes",
		"-a",
		"-F",
		"#{pane_id}\t#{pane_dead}\t#{pane_pid}\t#{session_name}:#{window_index}.#{pane_index}\t#{pane_title}\t#{pane_current_path}",
	})
	if not output then
		return
	end
	local agents = agent_processes()
	if not agents then
		return
	end
	local panes, labels = {}, {}
	for line in output:gmatch("[^\n]+") do
		local id, dead, pid, _, title, cwd = line:match("^(%%%d+)\t([01])\t(%d+)\t([^\t]+)\t([^\t]*)\t(.*)$")
		if not id then
			warn("Unexpected tmux pane information")
			return
		end
		local agent = agents[tonumber(pid)]
		if id ~= vim.env.TMUX_PANE and dead == "0" and agent then
			title = vim.trim(title:gsub(" %- GitHub Copilot$", ""))
			if title == "" or title == "GitHub Copilot" then
				title = agent
			end
			local directory = vim.fn.pathshorten(vim.fn.fnamemodify(cwd, ":~"))
			local label = ("%s │  %s"):format(title, directory)
			labels[label] = (labels[label] or 0) + 1
			panes[#panes + 1] = {
				socket_name = config.socket_name,
				target_pane = id,
				selected = selected_config
						and config.socket_name == selected_config.socket_name
						and id == selected_config.target_pane
					or false,
				label = label,
			}
		end
	end
	if #panes == 0 then
		warn("No running Pi/Copilot agents found in external tmux panes")
		return
	end
	if #panes == 1 then
		if cancel_single then
			return
		end
		selected_config = { socket_name = panes[1].socket_name, target_pane = panes[1].target_pane }
		on_choice()
		return
	end
	for _, pane in ipairs(panes) do
		if labels[pane.label] > 1 then
			pane.label = pane.label .. " (" .. pane.target_pane .. ")"
		end
	end
	table.sort(panes, function(a, b)
		if a.selected ~= b.selected then
			return a.selected
		end
		return a.label < b.label
	end)
	require("utils.picker").select_one(panes, {
		prompt = "Select AI agent",
		format_item = function(pane, supports_chunks)
			if supports_chunks and pane.selected then
				return { { pane.label, "AiSelectedInstance" } }
			end
			return pane.label
		end,
	}, function(pane)
		if pane then
			selected_config = { socket_name = pane.socket_name, target_pane = pane.target_pane }
			on_choice()
		end
	end)
end

function M.prompt(choose, ctx, default)
	ctx = ctx or capture()
	if choose or not selected_config then
		choose_target(function()
			M.prompt(false, ctx, default)
		end)
		return
	end
	local config = vim.deepcopy(selected_config)
	local pane = target(config)
	if not pane then
		selected_config = nil
		M.prompt(true, ctx, default)
		return
	end
	config.target_pane = pane.id
	selected_config = vim.deepcopy(config)
	local input = Snacks.input({
		prompt = "Prompt AI",
		default = default,
		highlight = highlights,
		win = { relative = "cursor", row = 1, col = -2 },
	}, function(message)
		if message == nil then
			choose_target(function()
				M.prompt(false, ctx)
			end, true)
		elseif vim.trim(message) == "" then
			M.prompt(false, ctx)
		else
			local expanded = M.render(message, ctx, pane.cwd)
			if not expanded then
				M.prompt(false, ctx, message)
				return
			end
			if not target(config) then
				selected_config = nil
				M.prompt(true, ctx, message)
				return
			end
			-- Call the transport directly so source-file REPL transformations cannot
			-- alter AI prompts. Bracketed paste submits only with a trailing newline.
			local bracketed = vim.b.slime_bracketed_paste
			vim.b.slime_bracketed_paste = 1
			local ok, err =
				pcall(vim.fn["slime#targets#tmux#send"], config, expanded .. (message:sub(-1) == " " and "" or "\n"))
			vim.b.slime_bracketed_paste = bracketed
			if not ok or vim.v.shell_error ~= 0 then
				vim.notify(
					"Prompt delivery failed: " .. (ok and "tmux rejected the paste" or err),
					vim.log.levels.ERROR,
					{ title = "AI" }
				)
				M.prompt(false, ctx, message)
			end
		end
	end)
	vim.b[input.buf].completion = true
	vim.b[input.buf].ai_context_input = true
end

function M.select()
	M.prompt(true)
end

return M
