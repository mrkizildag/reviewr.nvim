-- Headless spec suite: nvim --headless -u NONE -l tests/run.lua
local plugin = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(plugin)
vim.env.REX_BLOCK, vim.env.TMUX, vim.env.WEZTERM_PANE, vim.env.WEZTERM_UNIX_SOCKET = nil, nil, nil, nil

local reviewr = require("reviewr").setup({ adapters = { "neovim-terminal", "filesystem-inbox" } })
local ui = require("reviewr.ui")
local store = require("reviewr.store")
local transport = require("reviewr.transport")

-- `rex events` is never started: watchers get a stream that stays open until
-- a test ends it through its on_exit.
local streams = {}
local jobstart = vim.fn.jobstart
vim.fn.jobstart = function(cmd, opts)
  if type(cmd) == "table" and cmd[1] == "rex" then
    table.insert(streams, opts)
    return 1000 + #streams
  end
  return jobstart(cmd, opts)
end

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 else failures = failures + 1 end
  io.stdout:write((ok and "ok   " or "FAIL ") .. name .. (ok and "" or ("\n     " .. tostring(err))) .. "\n")
end
local function eq(a, b, what)
  if not vim.deep_equal(a, b) then
    error((what or "") .. " expected " .. vim.inspect(b) .. ", got " .. vim.inspect(a), 2)
  end
end

local function sh(cmd)
  local out = vim.fn.system(cmd)
  assert(vim.v.shell_error == 0, cmd .. "\n" .. out)
  return out
end

local function write(path, lines) vim.fn.writefile(lines, path) end

-- master: f.txt, g.lua, gone.txt; feature (off master~1 + master moved on):
-- f.txt modified, g.lua modified, gone.txt deleted, added.md added.
local repo = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(repo, "p")
local function git(args) return sh("git -C " .. vim.fn.shellescape(repo) .. " " .. args) end
git("init -q -b master")
repo = vim.trim(git("rev-parse --show-toplevel"))
git("config user.email t@t && git -C " .. repo .. " config user.name t")
write(repo .. "/f.txt", { "a", "b", "c", "d" })
write(repo .. "/g.lua", { "one", "two", "three" })
write(repo .. "/gone.txt", { "x", "y" })
git("add . && git -C " .. repo .. " commit -qm init")
git("checkout -qb feature")
write(repo .. "/f.txt", { "a", "B2", "c", "d", "new" })
write(repo .. "/g.lua", { "one", "TWO", "three", "four" })
write(repo .. "/added.md", { "brand", "new" })
git("rm -q gone.txt && git -C " .. repo .. " add . && git -C " .. repo .. " commit -qm feat")
git("checkout -q master")
write(repo .. "/f.txt", { "a", "b", "c", "d", "master-only" })
git("commit -qam 'master moves on'")
git("checkout -q feature")
vim.cmd("cd " .. repo)

local function lines(buf) return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
local function panel_lines() return lines(ui.files_panel().buf) end
local function marks(buf)
  return #vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("reviewr"), 0, -1, {})
end

test("open lists every changed file in a panel under the diff, in its own tab", function()
  local tabs = #vim.api.nvim_list_tabpages()
  assert(reviewr.open({ "master", "feature" }))
  eq(#vim.api.nvim_list_tabpages(), tabs + 1, "tabs")
  eq(panel_lines(), { "▶ A  added.md  +2 -0", "  M  f.txt  +2 -1", "  M  g.lua  +2 -1", "  D  gone.txt  +0 -2" })
  local hl = vim.tbl_map(function(m) return m[4].hl_group end, vim.api.nvim_buf_get_extmarks(ui.files_panel().buf,
    vim.api.nvim_create_namespace("reviewr"), { 1, 0 }, { 1, -1 }, { details = true }))
  eq(hl, { "ReviewrAdded", "ReviewrRemoved" }, "counts coloured")
  local d = ui.panes()
  assert(vim.wo[d.left_win].diff and vim.wo[d.right_win].diff, "diff windows")
  assert(not vim.wo[ui.files_panel().win].diff, "panel must not join the diff")
end)

test("<CR> in the panel opens that file", function()
  vim.api.nvim_set_current_win(ui.files_panel().win)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
  eq(ui.panes().file, "g.lua")
  eq(lines(ui.panes().right_buf), { "one", "TWO", "three", "four" })
end)

test("the review keys work from the panel too: f moves file, s sends, ? shows the keys", function()
  local panel = ui.files_panel().win
  vim.api.nvim_set_current_win(panel)
  vim.api.nvim_feedkeys("f", "x", false)
  eq(ui.panes().file, "gone.txt", "f from the panel opens the next file")
  eq(vim.api.nvim_get_current_win(), panel, "focus stays in the panel")
  local sent
  local send = transport.send
  transport.send = function(text, _, cb) sent = text; cb("stub", "stub") end
  reviewr.add_comment({ file = "f.txt", start = 1, body = "from the panel" })
  vim.api.nvim_feedkeys("s", "x", false)
  transport.send = send
  assert(sent and sent:find("from the panel", 1, true), "s from the panel sends the comments")
  store.clear()
  local wins = #vim.api.nvim_tabpage_list_wins(0)
  vim.api.nvim_feedkeys("?", "x", false)
  eq(#vim.api.nvim_tabpage_list_wins(0), wins + 1, "? opens the help box")
  vim.api.nvim_feedkeys("?", "x", false)
  eq(#vim.api.nvim_tabpage_list_wins(0), wins, "? closes it again")
  for _, key in ipairs({ "c", "]c" }) do
    eq(vim.fn.maparg(key, "n", false, true).buffer, nil, key .. " is not a panel key")
  end
  vim.api.nvim_set_current_win(ui.panes().right_win)
end)

test("the base pane shows the merge base, not the moved base branch", function()
  reviewr.open_file("f.txt")
  eq(lines(ui.panes().left_buf), { "a", "b", "c", "d" })
end)

test("deleted and added files open with an empty side", function()
  reviewr.open_file("gone.txt")
  eq(lines(ui.panes().right_buf), { "" })
  reviewr.open_file("added.md")
  eq(lines(ui.panes().left_buf), { "" })
end)

test("review keys are bound in both diff buffers", function()
  for _, b in ipairs({ ui.panes().left_buf, ui.panes().right_buf }) do
    for _, key in ipairs({ "c", "s", "y", "q", "f" }) do
      assert(vim.fn.maparg(key, "n", false, true).buffer == 1, key .. " not bound")
    end
  end
end)

test("a comment stays on its own file and side", function()
  reviewr.open_file("g.lua")
  vim.api.nvim_set_current_win(ui.panes().right_win)
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.cmd("ReviewrComment why uppercase")
  eq(marks(ui.panes().right_buf), 1, "right pane")
  eq(marks(ui.panes().left_buf), 0, "left pane")
  reviewr.open_file("f.txt")
  eq(marks(ui.panes().right_buf), 0, "other file")
  eq(panel_lines()[3], "  M  g.lua  +2 -1  💬 1")
  reviewr.open_file("g.lua")
  vim.api.nvim_set_current_win(ui.panes().right_win)
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  eq(ui.comment_at_cursor().body, "why uppercase")
end)

test("export copies every comment with the lines it points at and asks the agent to act", function()
  local ok, n, dest = reviewr.export("clipboard")
  eq({ ok, n, dest }, { true, 1, "clipboard" })
  eq(vim.fn.getreg('"'), table.concat({
    "Code review comments from my editor:",
    "",
    "1. g.lua:2",
    "   > TWO",
    "   Comment: why uppercase",
    "",
    "Make the requested changes and answer any questions. Reply per item.",
  }, "\n"))
  local c = reviewr.add_comment({ file = "f.txt", side = "right", start = 1, ["end"] = 5, body = "first\nsecond" })
  reviewr.export("clipboard")
  assert(vim.fn.getreg('"'):find(table.concat({
    "1. f.txt:1-5",
    "   > a",
    "   > B2",
    "   > c",
    "   > ...",
    "   Comment: first",
    "   second",
    "",
    "2. g.lua:2",
  }, "\n"), 1, true), vim.fn.getreg('"'))
  reviewr.delete_comment(c.id)
end)

test("quoted lines lose the indent they share and keep the rest", function()
  write(repo .. "/nest.lua", { "if a then", "    if b then", "      go()", "    end", "end" })
  local c = reviewr.add_comment({ file = "nest.lua", side = "right", start = 2, ["end"] = 3, body = "flatten" })
  reviewr.export("clipboard")
  assert(vim.fn.getreg('"'):find("nest.lua:2-3\n   > if b then\n   >   go()\n   Comment: flatten", 1, true),
    vim.fn.getreg('"'))
  reviewr.delete_comment(c.id)
  vim.fn.delete(repo .. "/nest.lua")
end)

test("export is all-or-none", function()
  local bad = reviewr.add_comment({ file = "f.txt", start = 1, body = "" })
  vim.fn.setreg('"', "untouched")
  local ok, reason = reviewr.export("clipboard")
  eq({ ok, reason }, { false, "empty body" })
  eq(vim.fn.getreg('"'), "untouched")
  reviewr.delete_comment(bad.id)
end)

test("inbox export writes a git-ignored file", function()
  local ok, _, path = reviewr.export("inbox")
  assert(ok and vim.fn.filereadable(path) == 1, tostring(path))
  eq(vim.trim(git("status --porcelain")), "")
end)

test("Rex terminals are listed even when another session's blocks can't be", function()
  local system = vim.fn.system
  vim.fn.system = function(cmd, input)
    if type(cmd) ~= "table" or cmd[1] ~= "rex" then return system(cmd, input) end
    _G.rex = { call = function(method, args)
      if method == "session.list" then return { sessions = { { session_id = "s:other" }, { session_id = "s:own" } } } end
      if method == "session.list_blocks" then
        return args.session_id == "s:own" and { blocks = { { block_id = "b:agent" } } } or nil
      end
      if args.method == "process" then return { foreground = { name = "claude" } } end
      return {}
    end }
    local ok, out = pcall(load(input))
    _G.rex = nil
    return ok and vim.json.encode(out) or ""
  end
  local list = require("reviewr.rex").terminals()
  vim.fn.system = system
  eq(vim.tbl_map(function(t) return t.block_id end, list), { "b:agent" })
end)

test("in Rex, agents in Neovim's own session are offered wherever they work", function()
  local rex = require("reviewr.rex")
  local terminals, executable = rex.terminals, vim.fn.executable
  local function terminal(session, block, program)
    return { session_id = session, block_id = block, foreground = { argv0 = program, cwd = "/elsewhere" } }
  end
  rex.terminals = function()
    return { terminal("s:own", "b:agent", "claude"), terminal("s:own", "b:nvim", "nvim"),
      terminal("s:other", "b:stranger", "claude") }
  end
  vim.fn.executable = function() return 1 end
  local outside = rex.available()
  vim.env.REX_BLOCK = "b:nvim"
  local inside, cands = rex.available(), transport.rex_candidates(repo)
  vim.env.REX_BLOCK = nil
  rex.terminals, vim.fn.executable = terminals, executable
  eq({ outside, inside }, { false, true })
  eq(vim.tbl_map(function(c) return c.id end, cands), { "b:agent" })
end)

test("send skips a terminal that is not running an agent", function()
  vim.cmd("tabnew | terminal sleep 30")
  eq(#transport.detect(repo), 0)
  vim.cmd("bwipeout!")
end)

test("send pastes into a terminal running an agent", function()
  local bin = vim.fn.tempname()
  vim.fn.mkdir(bin, "p")
  sh("ln -s /bin/cat " .. bin .. "/codex")
  vim.cmd("tabnew | terminal " .. bin .. "/codex")
  vim.wait(500)
  local cands = transport.detect(repo)
  eq(#cands, 1)
  eq(cands[1].transport, "neovim-terminal")
  vim.cmd("bwipeout!")
end)

test("the agents option names which programs count; a paired agent always does", function()
  local bin = vim.fn.tempname()
  vim.fn.mkdir(bin, "p")
  sh("ln -s /bin/cat " .. bin .. "/myagent")
  vim.cmd("tabnew | terminal " .. bin .. "/myagent")
  vim.wait(500)
  eq(#transport.detect(repo), 0, "not an agent by default")
  require("reviewr.config").merge({ agents = { "myagent" }, adapters = { "neovim-terminal", "filesystem-inbox" } })
  eq(#transport.detect(repo), 1, "configured")
  require("reviewr.config").merge({ adapters = { "neovim-terminal", "filesystem-inbox" } })
  vim.g.reviewr_agent = { session = "session:t", block = "block:A", name = "myagent" }
  eq(#transport.detect(repo), 1, "paired")
  vim.g.reviewr_agent = nil
  vim.cmd("bwipeout!")
end)

test("send asks which agent when there are several", function()
  local bin = vim.fn.tempname()
  vim.fn.mkdir(bin, "p")
  sh("ln -s /bin/cat " .. bin .. "/codex && ln -s /bin/cat " .. bin .. "/aider")
  vim.cmd("tabnew | terminal " .. bin .. "/codex")
  vim.cmd("tabnew | terminal " .. bin .. "/aider")
  local chan = vim.bo.channel
  vim.wait(500)
  store.clear()
  reviewr.add_comment({ file = "f.txt", start = 1, body = "pick me" })
  vim.cmd("tabfirst")
  local offered
  local select = ui.pick
  ui.pick = function(items, opts, cb)
    offered = vim.tbl_map(opts.format_item, items)
    for _, c in ipairs(items) do if c.id == chan then return cb(c) end end
  end
  local ok, n, dest = reviewr.export("send")
  ui.pick = select
  eq(#offered, 2)
  eq({ ok, n, dest }, { true, 1, "aider (nvim terminal)" })
  eq(vim.bo.channel, chan, "focus moves to the agent")
  store.clear()
  vim.cmd("bwipeout! | bwipeout!")
end)

test("export with no comments is refused", function()
  store.clear()
  eq({ reviewr.export("clipboard") }, { false, "no comments to export" })
end)

test("staged scope compares HEAD with the index", function()
  write(repo .. "/g.lua", { "staged" })
  git("add g.lua")
  write(repo .. "/g.lua", { "unstaged" })
  assert(reviewr.set_scope("staged"))
  eq(panel_lines(), { "▶ M  g.lua  +1 -4" })
  eq(lines(ui.panes().right_buf), { "staged" })
end)

test("turn scope shows only what changed since the last turn", function()
  git("checkout -q -- g.lua")
  git("reset -q")
  write(repo .. "/f.txt", { "first" })
  reviewr.mark_turn({ repo = repo })
  write(repo .. "/g.lua", { "after turn" })
  assert(reviewr.set_scope("turn"))
  eq(panel_lines(), { "▶ M  g.lua  +1 -1" })
  eq(lines(ui.panes().left_buf), { "staged" })
  eq(vim.trim(git("stash list")), "")
end)

test("branch scope compares the default branch's merge base with HEAD", function()
  git("checkout -q -- . && git -C " .. repo .. " clean -qfd")
  assert(reviewr.set_scope("branch"))
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files), { "added.md", "f.txt", "g.lua", "gone.txt" })
  eq(ui.panes().file, "g.lua", "keeps the file in view")
end)

test("a watched agent's turn sets the baseline when it starts and refreshes the review when it ends", function()
  local rex = require("reviewr.rex")
  require("reviewr.config").merge({ baseline_trigger = "agent", adapters = { "neovim-terminal", "filesystem-inbox" } })
  git("checkout -q -- . && git -C " .. repo .. " clean -qfd")
  write(repo .. "/f.txt", { "before the turn" })
  assert(reviewr.set_scope("uncommitted"))
  local function status(state)
    rex.handle_event(vim.json.encode({ type = "session_event", payload = { event = { type = "block_event", payload = {
      block_id = "block:agent", name = "program_status_changed", payload = { id = "", record = { state = state } },
    } } } }))
  end
  rex.watch("session:none", "block:agent", { state = "idle", label = "claude", cb = reviewr._on_agent })
  status("working")
  write(repo .. "/g.lua", { "written by the agent" })
  status("blocked")
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files), { "f.txt" }, "no refresh while busy")
  status("idle")
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files), { "f.txt", "g.lua" }, "refreshed")
  assert(reviewr.set_scope("turn"))
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files), { "g.lua" }, "turn shows only the agent's edit")
  rex.unwatch_all()
end)

test("copying in Rex also sends OSC 52, so a remote Neovim reaches the local clipboard", function()
  local sent
  package.loaded["vim.ui.clipboard.osc52"] = { copy = function() return function(lines) sent = lines end end }
  vim.env.REX_BLOCK = "block:test"
  require("reviewr.clipboard").copy("a\nb")
  vim.env.REX_BLOCK = nil
  package.loaded["vim.ui.clipboard.osc52"] = nil
  eq(sent, { "a", "b" })
end)

test("branch scope includes uncommitted edits and staged new files, not untracked ones", function()
  write(repo .. "/g.lua", { "edited, not committed" })
  write(repo .. "/brand-new.lua", { "untracked" })
  write(repo .. "/staged-new.lua", { "added" })
  git("add staged-new.lua")
  assert(reviewr.set_scope("branch"))
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files),
    { "added.md", "f.txt", "g.lua", "gone.txt", "staged-new.lua" })
  reviewr.open_file("g.lua")
  eq(lines(ui.panes().right_buf), { "edited, not committed" })
  eq(lines(ui.panes().left_buf), { "one", "two", "three" }, "left is the merge base")
  eq(vim.trim(git("diff --cached --name-only")), "staged-new.lua", "index untouched")
  git("rm -q --cached staged-new.lua")
  git("checkout -q -- g.lua")
  vim.fn.delete(repo .. "/brand-new.lua")
  vim.fn.delete(repo .. "/staged-new.lua")
end)

test("a review paired with an agent keeps its own turn baseline", function()
  local rex = require("reviewr.rex")
  vim.g.reviewr_agent = { session = "session:t", block = "block:A", name = "codex" }
  local function ref(name) return vim.trim(vim.fn.system({ "git", "-C", repo, "for-each-ref", "--format=%(objectname)",
    "refs/reviewr/" .. repo:gsub("[^%w%._-]", "_") .. "/" .. name })) end
  local shared = ref("turn")
  write(repo .. "/f.txt", { "before A's turn" })
  rex.watch("session:none", "block:A", { state = "idle", label = "codex", cb = reviewr._on_agent })
  rex.handle_event(vim.json.encode({ type = "session_event", payload = { event = { type = "block_event", payload = {
    block_id = "block:A", name = "program_status_changed", payload = { id = "", record = { state = "working" } } } } } }))
  assert(ref("turn-block_A") ~= "", "paired baseline written")
  eq(ref("turn"), shared, "the shared baseline is untouched")
  write(repo .. "/g.lua", { "A's edit" })
  assert(reviewr.set_scope("turn"))
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files), { "g.lua" })
  rex.unwatch_all()
  vim.g.reviewr_agent = nil
end)

test("s sends straight to the paired agent; S and a gone agent fall back to choosing", function()
  local rex = require("reviewr.rex")
  local terminals, write, focus, select, available = rex.terminals, rex.write, rex.focus, ui.pick, rex.available
  rex.available = function() return true end
  local alive = true
  rex.terminals = function()
    return alive and { { session_id = "session:t", block_id = "block:A", title = "fixing limiter",
      foreground = { argv0 = "codex", cwd = repo } } } or {}
  end
  local wrote, picked
  rex.write = function(_, block) wrote = block; return true end
  rex.focus = function() return true end
  ui.pick = function(items, _, cb) picked = #items; cb(nil) end
  vim.env.REX_BLOCK = "block:nvim"
  vim.g.reviewr_agent = { session = "session:t", block = "block:A", name = "codex" }
  require("reviewr.config").merge({ adapters = { "rex", "filesystem-inbox" } })
  store.clear()
  reviewr.add_comment({ file = "g.lua", start = 1, body = "for A" })
  local ok, _, dest = reviewr.export("send")
  eq({ ok, wrote, picked }, { true, "block:A", nil })
  assert(dest:find("codex", 1, true), dest)
  reviewr.export("send", nil, { pick = true })
  assert(picked, "S offers the picker")
  alive, picked = false, nil
  local _, _, gone = reviewr.export("send")
  assert(gone and gone:find(".reviewr/inbox", 1, true), tostring(gone))
  rex.terminals, rex.write, rex.focus, ui.pick, rex.available = terminals, write, focus, select, available
  vim.env.REX_BLOCK = nil
  require("reviewr.config").merge({ adapters = { "neovim-terminal", "filesystem-inbox" } })
  vim.g.reviewr_agent = nil
  store.clear()
end)

test("the diff panes share the width evenly after Neovim is resized", function()
  assert(reviewr.set_scope("branch"))
  local d = ui.panes()
  vim.api.nvim_win_set_width(d.left_win, 10)
  vim.api.nvim_exec_autocmds("VimResized", {})
  local l, r = vim.api.nvim_win_get_width(d.left_win), vim.api.nvim_win_get_width(d.right_win)
  assert(math.abs(l - r) <= 1, l .. " vs " .. r)
end)

test("closing a review that Rex launched quits its Neovim", function()
  local script = vim.fn.tempname() .. ".lua"
  vim.fn.writefile({
    "vim.opt.rtp:prepend(" .. vim.inspect(plugin) .. ")",
    "vim.g.reviewr_standalone = true",
    "require('reviewr').setup({})",
    "vim.cmd('cd ' .. " .. vim.inspect(repo) .. ")",
    "assert(require('reviewr').set_scope('branch'))",
    "require('reviewr').close()",
    "io.stdout:write('still running')",
    "vim.cmd('qall!')",
  }, script)
  local res = vim.system({ "nvim", "--headless", "-u", "NONE", "-c", "luafile " .. script }, { text = true }):wait(20000)
  eq({ res.code, res.stdout }, { 0, "" })
end)

test("q asks once: Enter closes, Right then Enter or Esc keeps the review", function()
  assert(reviewr.set_scope("branch"))
  local keymaps = require("reviewr.keymaps")
  local function press(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end
  reviewr.add_comment({ file = "g.lua", start = 1, body = "unsent" })
  keymaps.quit(); press("<Esc>")
  assert(ui.is_open() and store.count() == 1, "Esc keeps it")
  keymaps.quit(); press("<Right><CR>")
  assert(ui.is_open() and store.count() == 1, "No keeps it")
  keymaps.quit(); press("<CR>")
  assert(not ui.is_open() and store.count() == 0, "Enter closes it")
end)

test("u, b and t switch views; gc reviews one picked commit; gb picks the base branch", function()
  assert(reviewr.set_scope("branch"))
  local d = ui.panes()
  for _, key in ipairs({ "u", "b", "t", "gc", "gb" }) do
    assert(vim.fn.maparg(key, "n", false, true).buffer == 1, key .. " not bound in the diff")
  end
  local select = ui.pick
  local feat = vim.trim(git("log -1 --format=%h feature"))
  ui.pick = function(items, _, cb)
    for _, it in ipairs(items) do if vim.startswith(it, feat) then return cb(it) end end
  end
  reviewr.pick_commit()
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files), { "added.md", "f.txt", "g.lua", "gone.txt" })
  eq(require("reviewr.scope").get().label, "commit " .. feat)
  reviewr.open_file("f.txt")
  eq(lines(ui.panes().left_buf), { "a", "b", "c", "d" }, "left is the commit's parent")
  git("branch -f mid feature")
  git("checkout -q -- .")
  write(repo .. "/g.lua", { "after mid" })
  ui.pick = function(items, _, cb)
    assert(not vim.tbl_contains(items, "feature"), "the current branch is not offered")
    cb("mid")
  end
  reviewr.pick_base()
  eq(require("reviewr.scope").get().label, "branch vs mid")
  eq(vim.tbl_map(function(f) return f.path end, ui.files_panel().files), { "g.lua" })
  ui.pick = select
  git("checkout -q -- g.lua")
  git("branch -D mid")
end)

test("the picker moves with j and arrows, picks with Enter, cancels with Esc", function()
  local function press(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end
  local got = "unset"
  ui.pick({ "one", "two", "three" }, { prompt = "Pick" }, function(c) got = c end)
  press("j<Down><Up><CR>")
  eq(got, "two")
  ui.pick({ "one", "two" }, { prompt = "Pick" }, function(c) got = c end)
  press("<Esc>")
  eq(got, nil)
end)

local function ensure_ns_for_test() return vim.api.nvim_create_namespace("reviewr") end
local function pick_win(...) return ui.pick(...).win end

-- the plain text of each line of a rendered row
local function plain(lines)
  return vim.tbl_map(function(segs)
    return table.concat(vim.tbl_map(function(seg) return seg[1] end, segs))
  end, lines)
end
local function press_keys(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
end
local function float_count()
  return #vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative ~= "" end, vim.api.nvim_list_wins())
end

test("the picker sits on a full-editor backdrop that closes with it", function()
  local function backdrops()
    return vim.tbl_filter(function(w)
      local c = vim.api.nvim_win_get_config(w)
      return c.relative ~= "" and c.width == vim.o.columns and c.height == vim.o.lines - vim.o.cmdheight
        and c.focusable == false
    end, vim.api.nvim_list_wins())
  end
  local before, covers = float_count(), #backdrops()
  ui.pick({ "one", "two" }, { prompt = "Pick" }, function() end)
  eq(float_count(), before + 2)
  eq(#backdrops(), covers + 1)
  press_keys("<CR>")
  eq(float_count(), before)
  ui.pick({ "one" }, { prompt = "Pick" }, function() end)
  press_keys("<Esc>")
  eq(float_count(), before)
end)

test("the picker is centered and cuts long rows with an ellipsis inside the box", function()
  local long = string.rep("wide行", 40)
  local win = pick_win({ long, "short" }, { prompt = "Pick" }, function() end)
  local c = vim.api.nvim_win_get_config(win)
  eq(c.col, math.floor((vim.o.columns - (c.width + 2)) / 2))
  local row = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 1, false)[1]
  assert(row:sub(-3) == "…", "ends with an ellipsis")
  assert(vim.fn.strwidth(row) <= c.width, "fits the box")
  press_keys("<Esc>")
end)

test("a notification float taking focus doesn't cancel the picker", function()
  local got = "unset"
  local win = pick_win({ "one", "two" }, { prompt = "Pick" }, function(c) got = c end)
  local nbuf = vim.api.nvim_create_buf(false, true)
  local note = vim.api.nvim_open_win(nbuf, true, { relative = "editor", row = 0, col = 0, width = 10, height = 1 })
  vim.wait(100, function() return vim.api.nvim_get_current_win() == win end)
  eq(got, "unset")
  eq(vim.api.nvim_get_current_win(), win, "focus handed back")
  press_keys("<Esc>")
  eq(got, nil)
  vim.api.nvim_win_close(note, true)
end)

test("a window motion such as a <C-h> mapping doesn't cancel the picker", function()
  local got = "unset"
  local ordinary = vim.api.nvim_get_current_win()
  local win = pick_win({ "one", "two" }, { prompt = "Pick" }, function(c) got = c end)
  vim.keymap.set("n", "<C-h>", "<C-w>p")
  press_keys("<C-h><C-l>")
  vim.keymap.del("n", "<C-h>")
  eq(vim.api.nvim_get_current_win(), win, "<C-h> is a no-op in the picker")
  vim.api.nvim_set_current_win(ordinary)
  vim.wait(100, function() return vim.api.nvim_get_current_win() == win end)
  eq(got, "unset")
  eq(vim.api.nvim_get_current_win(), win, "focus handed back")
  press_keys("<Esc>")
  eq(got, nil)
end)

test("/ filters the picker by words under their headings; Enter picks a match, Esc clears then cancels", function()
  local function list_lines(win) return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false) end
  local items = { { heading = "Yours" }, "alpha one", "beta two", { heading = "Others" }, "alpha three" }
  local got = "unset"
  local win = pick_win(items, { prompt = "Pick" }, function(c) got = c end)
  press_keys("/thr alp<CR>")
  eq(got, "alpha three")

  got = "unset"
  win = pick_win(items, { prompt = "Pick" }, function(c) got = c end)
  press_keys("/thr<Esc>")
  vim.wait(200, function() return #list_lines(win) == 2 end)
  eq(vim.tbl_map(vim.trim, list_lines(win)), { "Others", "alpha three" })
  eq(vim.api.nvim_get_current_win(), win, "Esc in the box goes back to the list")
  press_keys("<Esc>")
  eq(got, "unset")
  eq(#list_lines(win), 5, "the first Esc clears the filter")
  press_keys("<Esc>")
  eq(got, nil)
end)

test("a wide editor shows the item's details beside the list, never a stale result", function()
  local columns = vim.o.columns
  vim.o.columns = 140
  local pending = {}
  local function panel_text()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      local b = vim.api.nvim_win_get_buf(w)
      if vim.api.nvim_win_get_config(w).relative ~= "" and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] ~= nil
        and vim.api.nvim_win_get_config(w).title and vim.api.nvim_win_get_config(w).title[1][1] == " Details " then
        return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
      end
    end
  end
  ui.pick({ "one", "two" }, {
    prompt = "Pick",
    preview = function(item, done)
      if item == "one" then pending.one = done else done({ "details of " .. item }) end
    end,
  }, function() end)
  vim.wait(300, function() return pending.one ~= nil end)
  eq(panel_text(), "Loading…")
  -- headless Neovim doesn't run CursorMoved between feedkeys and the next wait
  press_keys("j")
  vim.cmd("doautocmd CursorMoved")
  vim.wait(300, function() return panel_text() == "details of two" end)
  eq(panel_text(), "details of two")
  pending.one({ "details of one" })
  eq(panel_text(), "details of two", "a slow result for the previous item is dropped")
  press_keys("k")
  vim.cmd("doautocmd CursorMoved")
  eq(panel_text(), "details of one", "cached")
  vim.o.columns = 100
  vim.cmd("doautocmd VimResized")
  eq(panel_text(), nil, "no panel below 120 columns")
  press_keys("<Esc>")
  vim.o.columns = columns
end)

test("the badge pills sit at the top right of the panel's title line, not on a row of their own", function()
  local columns = vim.o.columns
  vim.o.columns = 140
  local function panel_buf()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      local c = vim.api.nvim_win_get_config(w)
      if c.relative ~= "" and c.title and c.title[1][1] == " Details " then return vim.api.nvim_win_get_buf(w) end
    end
  end
  local long = string.rep("long title ", 12)
  for _, title in ipairs({ "Add b", long }) do
    ui.pick({ "one" }, {
      prompt = "Pick",
      preview = function(_, done)
        done({ title, "", "meta" }, { badges = { { " Open ", "ReviewrBadgeOpen" }, { " Approved ", "ReviewrBadgeApproved" } },
          highlights = { { 0, 0, #title, "ReviewrHeading" } } })
      end,
    }, function() end)
    vim.wait(300, function() return panel_buf() and vim.api.nvim_buf_get_lines(panel_buf(), 0, 1, false)[1] ~= "Loading…" end)
    local buf = panel_buf()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local pills = vim.tbl_filter(function(m) return m[4].virt_text_pos == "right_align" end,
      vim.api.nvim_buf_get_extmarks(buf, ensure_ns_for_test(), 0, -1, { details = true }))
    eq(#pills, 1)
    eq(pills[1][2], 0, "on the first line")
    eq(pills[1][4].virt_text[1][1], " Open ")
    assert(not table.concat(lines, "\n"):find("Approved", 1, true), "the pills are not text rows")
    if title == long then
      assert(vim.fn.strwidth(lines[1]) < #long, "the long title is split so the pills fit")
      eq(lines[1] .. " " .. lines[2], vim.trim(long))
      eq(lines[3], "")
    else
      eq(lines, { title, "", "meta" })
    end
    press_keys("<Esc>")
  end
  vim.o.columns = columns
end)

test("a picker hides the ruler, showcmd, statusline, tabline and cmdline, and puts them back on every way out", function()
  local names = { "ruler", "showcmd", "laststatus", "showtabline", "cmdheight" }
  local before = { ruler = true, showcmd = true, laststatus = 2, showtabline = 2, cmdheight = 1 }
  for name, value in pairs(before) do vim.o[name] = value end
  local function now()
    local out = {}
    for _, name in ipairs(names) do out[name] = vim.o[name] end
    return out
  end
  for _, key in ipairs({ "<CR>", "<Esc>" }) do
    local handle = ui.pick({ "one" }, { prompt = "Pick" }, function() end)
    eq(now(), { ruler = false, showcmd = false, laststatus = 0, showtabline = 0, cmdheight = 0 })
    eq(vim.api.nvim_win_get_config(handle.win).relative, "editor")
    local cover = vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).focusable == false end, vim.api.nvim_list_wins())
    eq(vim.api.nvim_win_get_config(cover[#cover]).height, vim.o.lines, "the backdrop takes the full height")
    press_keys(key)
    eq(now(), before)
  end
  -- a second picker opened over the first keeps the first's settings to restore
  local a = ui.pick({ "one" }, { prompt = "A" }, function() end)
  local b = ui.pick({ "one" }, { prompt = "B" }, function() end)
  press_keys("<Esc>")
  eq(vim.o.cmdheight, 0, "still hidden under the first")
  vim.api.nvim_set_current_win(a.win)
  press_keys("<Esc>")
  eq(now(), before)
  -- an error while opening restores them too
  assert(not pcall(ui.pick, { "one" }, { prompt = "x", render_item = function() error("boom") end }, function() end))
  eq(now(), before)
end)

test("below 120 columns there is no details panel", function()
  local before = float_count()
  ui.pick({ "one" }, { prompt = "Pick", preview = function() error("not called") end }, function() end)
  eq(float_count(), before + 2)
  vim.wait(150)
  press_keys("<Esc>")
end)

test("PR details render the checks, the counts and an empty description", function()
  local lines, marks, mark, badges = reviewr.pr_details_lines({
    number = 7, title = "Add b", state = "OPEN", isDraft = false, author = { login = "mrk" },
    headRefName = "feat", baseRefName = "main", reviewDecision = "CHANGES_REQUESTED", mergeable = "CONFLICTING",
    additions = 10, deletions = 2, changedFiles = 3, body = "",
    url = "https://github.com/acme/widgets/pull/7",
    statusCheckRollup = {
      { __typename = "CheckRun", name = "unit", workflowName = "CI", status = "COMPLETED", conclusion = "SUCCESS" },
      { __typename = "CheckRun", name = "lint", workflowName = "CI", status = "COMPLETED", conclusion = "FAILURE" },
      { __typename = "CheckRun", name = "e2e", workflowName = "", status = "IN_PROGRESS" },
      { __typename = "CheckRun", name = "docs", status = "COMPLETED", conclusion = "SKIPPED" },
      { __typename = "StatusContext", context = "deploy", state = "PENDING" },
    },
  })
  local icon = ui.icon
  eq(lines, { "Add b", "", icon("branch") .. " feat → main",
    icon("user") .. " mrk", "+10 -2 · 3 files", ui.RULE, "Checks", "✓ 1  ✗ 1  ● 2  ○ 1", "✗ CI / lint", "● e2e",
    "● deploy", ui.RULE, "Description", "No description." })
  local groups = {}
  for _, m in ipairs(marks) do groups[m[4]] = true end
  for _, g in ipairs({ "ReviewrFail",
    "ReviewrPending", "ReviewrOk", "ReviewrAdded", "ReviewrRemoved" }) do
    assert(groups[g], g .. " is used")
  end
  for _, g in ipairs({ "ReviewrBadgeOpen", "ReviewrBadgeDraft", "ReviewrBadgeMerged", "ReviewrBadgeApproved" }) do
    assert(vim.api.nvim_get_hl(0, { name = g }).bg, g .. " has a background")
  end
  eq(mark, { "✗", "ReviewrFail" }, "the list's checks mark")
  eq(badges, { { " Open ", "ReviewrBadgeOpen" }, { " Changes requested ", "ReviewrBadgeChanges" },
    { " Conflicts ", "ReviewrBadgeConflicts" } })
  local passed = reviewr.pr_details_lines({ number = 1, title = "t", state = "OPEN", statusCheckRollup = {
    { __typename = "CheckRun", name = "a", status = "COMPLETED", conclusion = "SUCCESS" } }, body = "text" })
  eq(passed[8], "All 1 checks passed")
  eq(passed[#passed], "text")
end)

test("rows of two lines: j/k and the arrows move by item, Enter picks that item, the selection covers both lines", function()
  local items = { { n = 1 }, { n = 2 }, { n = 3 } }
  local got
  local win = pick_win(items, {
    prompt = "Pick",
    render_item = function(it) return { { { "title " .. it.n } }, { { "  meta", "ReviewrDim" } } } end,
  }, function(c) got = c end)
  local buf = vim.api.nvim_win_get_buf(win)
  eq(#vim.api.nvim_buf_get_lines(buf, 0, -1, false), 6)
  press_keys("jj<Up>")
  eq(vim.api.nvim_win_get_cursor(win)[1], 3)
  local ns = vim.api.nvim_get_namespaces().reviewr_pick
  local covered = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
    if m[4].line_hl_group then table.insert(covered, m[2]) end
  end
  eq(covered, { 2, 3 })
  press_keys("<CR>")
  eq(got, items[2])
end)

test("headings in a picker are shown but never selected", function()
  local a, b = { n = "a" }, { n = "b" }
  local got
  local win = pick_win({ { heading = "Yours" }, a, { heading = "Requested" }, b }, {
    prompt = "Pick", render_item = function(it) return { { { it.n } } } end,
  }, function(c) got = c end)
  eq(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 3, false), { " Yours", " a", " Requested" })
  eq(vim.api.nvim_win_get_cursor(win)[1], 2, "starts on the first item")
  press_keys("k")
  eq(vim.api.nvim_win_get_cursor(win)[1], 2)
  press_keys("j")
  eq(vim.api.nvim_win_get_cursor(win)[1], 4, "skips the heading")
  press_keys("<CR>")
  eq(got, b)
end)

test("a row gains a checks mark once its details are cached", function()
  local columns = vim.o.columns
  vim.o.columns = 140
  local win = pick_win({ "one" }, {
    prompt = "Pick",
    preview = function(_, done) done({ "x" }, { mark = { "✓", "ReviewrOk" } }) end,
  }, function() end)
  local buf = vim.api.nvim_win_get_buf(win)
  eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], " one")
  vim.wait(300, function() return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:sub(-3) == "✓" end)
  local row = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
  eq(row:sub(-3), "✓")
  eq(vim.fn.strwidth(row), vim.api.nvim_win_get_config(win).width - 1, "right-aligned")
  press_keys("<Esc>")
  vim.o.columns = columns
end)

test("icons = false falls back to plain unicode", function()
  local cfg = require("reviewr.config").get()
  cfg.icons = false
  eq({ ui.icon("pr_open"), ui.icon("pr_draft"), ui.icon("branch") }, { "●", "○", "⎇" })
  eq(ui.title("pr_open", "Pull requests"), "● Pull requests")
  eq(ui.title("commit", "Review commit"), "Review commit")
  cfg.icons = true
  assert(ui.icon("pr_open") ~= "●", "Nerd Font glyph by default")
end)

test("the comment box opens over the other pane, or with comment_box = same below the commented lines", function()
  assert(reviewr.open({ "master" }))
  store.clear()
  reviewr.open_file("g.lua")
  local d = ui.panes()
  vim.api.nvim_set_current_win(d.right_win)
  vim.api.nvim_win_set_cursor(d.right_win, { 1, 0 })
  local keymaps = require("reviewr.keymaps")
  local function open_box()
    keymaps.open_comment_box()
    local c = vim.api.nvim_win_get_config(0)
    local out = { col = c.col, row = c.row, height = c.height }
    vim.cmd("stopinsert")
    vim.cmd("q!")
    vim.wait(50)
    return out
  end
  local left, right = vim.api.nvim_win_get_position(d.left_win), vim.api.nvim_win_get_position(d.right_win)
  local box = open_box()
  eq(box.col, left[2], "over the other pane")
  local cfg = require("reviewr.config").get()
  cfg.comment_box = "same"
  box = open_box()
  eq(box.col, right[2], "over the pane commented on")
  eq(box.row, vim.fn.screenpos(d.right_win, 1, 1).row, "right below the commented line")
  vim.api.nvim_win_set_cursor(d.right_win, { vim.api.nvim_buf_line_count(d.right_buf), 0 })
  box = open_box()
  assert(box.row + box.height + 2 <= vim.o.lines, "and above it when there is no room below")
  cfg.comment_box = "other"
  store.clear()
end)

test("refresh keeps both panes where they were", function()
  git("checkout -q -- .")
  write(repo .. "/f.txt", vim.split(string.rep("line\n", 60), "\n", { trimempty = true }))
  assert(reviewr.set_scope("uncommitted"))
  local d = ui.panes()
  vim.api.nvim_set_current_win(d.right_win)
  vim.api.nvim_win_set_cursor(d.right_win, { 40, 0 })
  assert(reviewr.refresh())
  eq(vim.api.nvim_win_get_cursor(ui.panes().right_win)[1], 40)
  eq(vim.api.nvim_get_current_win(), d.right_win, "focus stays")
  git("checkout -q -- .")
end)

test(":wq in the comment box saves the comment and keeps the review", function()
  assert(reviewr.open({ "master" }))
  store.clear()
  reviewr.open_file("g.lua")
  local d = ui.panes()
  vim.api.nvim_set_current_win(d.right_win)
  require("reviewr.keymaps").open_comment_box()
  vim.cmd("stopinsert")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "saved with wq" })
  vim.cmd("wq")
  vim.wait(100, function() return store.count() == 1 end)
  assert(ui.is_open(), "both diff panes still open")
  eq(store.count(), 1)
  eq(store.list()[1].body, "saved with wq")
  eq(vim.api.nvim_get_current_win(), d.right_win, "back in the pane commented on")
  require("reviewr.keymaps").open_comment_box()
  vim.cmd("stopinsert")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "dropped" })
  vim.cmd("q!")
  vim.wait(100)
  eq(store.count(), 1, ":q! saves nothing")
  eq(marks(d.right_buf), 1, "only the saved comment's mark is left")
  store.clear()
  ui.redraw()
end)

test("a watched agent is watched again after its event stream ends", function()
  local rex = require("reviewr.rex")
  rex.unwatch_all()
  rex.watch("session:gone", "block:B", { state = "idle", label = "codex", cb = function() end })
  assert(rex.watching("block:B"))
  streams[#streams].on_exit(1001, 1, "exit")
  assert(not rex.watching("block:B"), "forgotten with its stream")
  local before = #streams
  rex.watch("session:gone", "block:B", { state = "idle", label = "codex", cb = function() end })
  eq(#streams, before + 1, "a new stream")
  streams[before].on_exit(1001, 1, "exit")
  assert(rex.watching("block:B"), "a stream stopped earlier does not drop the new one")
  rex.unwatch_all()
end)

test("a pasted review cannot end the bracketed paste early", function()
  local rex = require("reviewr.rex")
  local terminals, rwrite, focus = rex.terminals, rex.write, rex.focus
  local data
  rex.terminals = function()
    return { { session_id = "session:t", block_id = "block:A", foreground = { argv0 = "codex", cwd = repo } } }
  end
  rex.write = function(_, _, d) data = d; return true end
  rex.focus = function() return true end
  vim.env.REX_BLOCK = "block:nvim"
  vim.g.reviewr_agent = { session = "session:t", block = "block:A", name = "codex" }
  require("reviewr.config").merge({ adapters = { "rex" } })
  store.clear()
  reviewr.add_comment({ file = "g.lua", start = 1, body = "a\27[201~b" })
  assert(reviewr.export("send"))
  local _, ends = data:gsub("\27%[201~", "")
  eq(ends, 1)
  assert(vim.endswith(data, "\27[201~"), "the end marker closes the paste")
  rex.terminals, rex.write, rex.focus = terminals, rwrite, focus
  vim.env.REX_BLOCK, vim.g.reviewr_agent = nil, nil
  require("reviewr.config").merge({ adapters = { "neovim-terminal", "filesystem-inbox" } })
  store.clear()
end)

test("renames, non-ASCII paths, binary and CRLF files open with their real content", function()
  local other = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(other, "p")
  local function g(args) return sh("git -C " .. vim.fn.shellescape(other) .. " " .. args) end
  g("init -q -b main")
  other = vim.trim(g("rev-parse --show-toplevel"))
  g("config user.email t@t && git -C " .. other .. " config user.name t")
  write(other .. "/old name.txt", { "kept", "lines" })
  write(other .. "/café.txt", { "before" })
  local function raw(path, bytes) local f = assert(io.open(other .. "/" .. path, "wb")); f:write(bytes); f:close() end
  raw("bin.dat", "ab\0cd\nef")
  raw("crlf.txt", "one\r\ntwo\r\n")
  g("add . && git -C " .. other .. " commit -qm init")
  g("mv 'old name.txt' renamed.txt")
  write(other .. "/café.txt", { "after" })
  raw("bin.dat", "zz\0cd\nef")
  g("commit -qam change")
  raw("crlf.txt", "one\r\nTWO\r\n")
  vim.cmd("cd " .. other)
  assert(reviewr.open({ "main~1" }))
  eq(panel_lines(), { "▶ M  bin.dat", "  M  café.txt  +1 -1", "  M  crlf.txt  +1 -1", "  R  renamed.txt  +0 -0" })
  eq(lines(ui.panes().right_buf), { "zz\0cd", "ef" }, "binary")
  reviewr.open_file("café.txt")
  eq({ lines(ui.panes().left_buf), lines(ui.panes().right_buf) }, { { "before" }, { "after" } })
  reviewr.open_file("renamed.txt")
  eq(lines(ui.panes().left_buf), { "kept", "lines" }, "the left pane reads the old path")
  reviewr.open_file("crlf.txt")
  eq({ lines(ui.panes().left_buf), lines(ui.panes().right_buf) }, { { "one\r", "two\r" }, { "one\r", "TWO\r" } })
  vim.cmd("cd " .. repo)
  assert(reviewr.open({ "master" }))
  vim.fn.delete(other, "rf")
end)

test("a comment quotes the content it was made on and shows only where that content is", function()
  store.clear()
  assert(reviewr.open({ "master" }))
  reviewr.open_file("g.lua")
  local d = ui.panes()
  vim.api.nvim_set_current_win(d.left_win)
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.cmd("ReviewrComment on the merge base")
  vim.api.nvim_set_current_win(d.right_win)
  vim.cmd("ReviewrComment on the working tree")
  local base = vim.trim(git("merge-base master HEAD"))
  local _, _, _ = reviewr.export("clipboard")
  local text = vim.fn.getreg('"')
  assert(text:find("1. g.lua:1\n   > one\n   Comment: on the working tree", 1, true), text)
  assert(text:find("2. g.lua:2\n   > two\n   Comment: on the merge base", 1, true), text)
  write(repo .. "/g.lua", { "one", "two", "edited" })
  git("commit -qam 'move HEAD'")
  assert(reviewr.set_scope("uncommitted") == nil, "nothing uncommitted")
  write(repo .. "/g.lua", { "one", "two", "edited again" })
  assert(reviewr.set_scope("uncommitted"))
  eq({ marks(ui.panes().left_buf), marks(ui.panes().right_buf) }, { 0, 1 }, "the base comment stays with its base")
  eq(panel_lines(), { "▶ M  g.lua  +1 -1  💬 1" })
  git("checkout -q -- . && git -C " .. repo .. " reset -q --hard HEAD~1")
  store.clear()
end)

test("a left comment on a renamed file quotes the old file", function()
  git("mv g.lua h.lua")
  assert(reviewr.set_scope("uncommitted"))
  eq(panel_lines(), { "▶ R  h.lua  +0 -0" })
  vim.api.nvim_set_current_win(ui.panes().left_win)
  vim.cmd("ReviewrComment old name")
  reviewr.export("clipboard")
  assert(vim.fn.getreg('"'):find("1. h.lua:1\n   > one\n", 1, true), vim.fn.getreg('"'))
  git("mv h.lua g.lua")
  store.clear()
end)

test("sent comments don't hold up closing; an edited one does again", function()
  assert(reviewr.open({ "master" }))
  local c = reviewr.add_comment({ file = "g.lua", start = 1, body = "will be sent" })
  eq(ui.hint(#store.unsent()), "s  send to agent    y  copy    ?  all keys")
  assert(reviewr.export("clipboard"))
  eq(#store.unsent(), 0)
  reviewr.edit_comment(c.id, "changed after sending")
  eq(#store.unsent(), 1, "edited")
  assert(reviewr.export("clipboard"))
  require("reviewr.keymaps").quit()
  assert(not ui.is_open(), "closed without asking")
  assert(reviewr.open({ "master" }))
end)

test("baselines of closed terminals and removed worktrees are pruned; live ones stay", function()
  local turn = require("reviewr.turn")
  local head = vim.trim(git("rev-parse HEAD"))
  local wt = vim.fn.resolve(vim.fn.tempname())
  git("worktree add -q " .. wt)
  wt = vim.trim(sh("git -C " .. wt .. " rev-parse --show-toplevel"))
  local function ref(r, name) return "refs/reviewr/" .. r:gsub("[^%w%._-]", "_") .. "/" .. name end
  for _, r in ipairs({ ref(repo, "turn"), ref(repo, "turn-block_live"), ref(repo, "turn-block_gone"),
    ref(wt, "turn"), ref("/no/such/worktree", "turn") }) do
    git("update-ref " .. r .. " " .. head)
  end
  turn.prune(repo, { ["block:live"] = true })
  local left = vim.split(vim.trim(git("for-each-ref '--format=%(refname)' refs/reviewr")), "\n")
  for _, r in ipairs({ ref(repo, "turn"), ref(repo, "turn-block_live"), ref(wt, "turn") }) do
    assert(vim.tbl_contains(left, r), r .. " kept")
  end
  for _, r in ipairs({ ref(repo, "turn-block_gone"), ref("/no/such/worktree", "turn") }) do
    assert(not vim.tbl_contains(left, r), r .. " pruned")
  end
  turn.prune(repo, nil)
  assert(git("for-each-ref refs/reviewr"):find("turn-block_live", 1, true), "unknown terminals: paired kept")
  git("worktree remove --force " .. wt)
end)

-- cmd+r, driven through a stand-in for Rex's Lua API.
local function rex_toggle(blocks, foregrounds, focused, entry)
  local calls = {}
  _G.rex = {
    session_id = "session:s",
    block_id = focused,
    call = function(method, params)
      table.insert(calls, { method = method, params = params })
      if method == "session.list_blocks" then return { blocks = blocks } end
      if method == "block.method" then return { foreground = foregrounds[params.block_id] or {} } end
      return {}
    end,
    exec = function(cmd) return cmd[3] .. "\n", "", 0 end,
  }
  local mod = dofile(plugin .. "/rex/reviewr/init.lua")
  mod[entry or "toggle"]({})
  _G.rex = nil
  return vim.tbl_filter(function(c) return c.method ~= "session.list_blocks" and c.method ~= "block.method" end, calls)
end

test("cmd+r in a review hides it", function()
  local calls = rex_toggle({ { block_id = "block:R", label = "review:block:A", placement = "placed" } }, {}, "block:R")
  eq(#calls, 1)
  eq({ calls[1].method, calls[1].params.block_id }, { "session.detach_block", "block:R" })
end)

test("cmd+r in an agent's terminal opens a review paired with it, then hides and shows that one", function()
  local fg = { ["block:A"] = { argv0 = "codex", cwd = "/repo" } }
  local calls = rex_toggle({ { block_id = "block:A", window_id = "w" } }, fg, "block:A")
  eq(calls[1].method, "session.new_split")
  local block = calls[1].params.layout.block
  eq(block.label, "review:block:A")
  eq(block.options.cwd, "/repo")
  local command = table.concat(block.options.command, " ")
  assert(command:find("--cmd lua vim.g.reviewr_standalone = true", 1, true), command)
  assert(command:find('block = "block:A", name = "codex"', 1, true), command)
  calls = rex_toggle({ { block_id = "block:A" }, { block_id = "block:R", label = "review:block:A", placement = "placed" } },
    fg, "block:A")
  eq({ calls[1].method, calls[1].params.block_id }, { "session.detach_block", "block:R" })
  calls = rex_toggle({ { block_id = "block:A" }, { block_id = "block:R", label = "review:block:A", placement = "detached" } },
    fg, "block:A")
  eq(vim.tbl_map(function(c) return c.method end, calls), { "session.move_block", "session.focus_block" })
  eq(calls[1].params.anchor_block_id, "block:A")
end)

test("cmd+r elsewhere keeps one unpaired review per repository per window", function()
  local fg = { ["block:T"] = { argv0 = "fish", cwd = "/repo" }, ["block:U"] = { cwd = "/repo" },
    ["block:V"] = { cwd = "/other" } }
  local calls = rex_toggle({ { block_id = "block:T", window_id = "w" },
    { block_id = "block:U", label = "review", placement = "placed", window_id = "w" } }, fg, "block:T")
  eq({ calls[1].method, calls[1].params.block_id }, { "session.detach_block", "block:U" })
  calls = rex_toggle({ { block_id = "block:T", window_id = "w" },
    { block_id = "block:V", label = "review", placement = "detached" },
    { block_id = "block:U", label = "review", placement = "detached" } }, fg, "block:T")
  eq({ calls[1].method, calls[1].params.block_id }, { "session.move_block", "block:U" })
  calls = rex_toggle({ { block_id = "block:T", window_id = "w" },
    { block_id = "block:V", label = "review", placement = "detached" } }, fg, "block:T")
  eq(calls[1].method, "session.new_split")
  eq(calls[1].params.layout.block.label, "review")
end)

test("cmd+shift+r toggles a PR review kept apart from cmd+r's, paired in an agent's terminal", function()
  local fg = { ["block:A"] = { argv0 = "claude", cwd = "/repo" }, ["block:T"] = { argv0 = "zsh", cwd = "" } }
  local calls = rex_toggle({ { block_id = "block:A" }, { block_id = "block:R", label = "review:block:A", placement = "placed" } },
    fg, "block:A", "open_pr")
  eq(calls[1].method, "session.new_split")
  local block = calls[1].params.layout.block
  eq(block.label, "review:pr:block:A")
  local command = table.concat(block.options.command, " ")
  assert(command:find("ReviewrPR", 1, true), command)
  assert(command:find('block = "block:A", name = "claude"', 1, true), command)
  calls = rex_toggle({ { block_id = "block:A" }, { block_id = "block:P", label = "review:pr:block:A", placement = "placed" } },
    fg, "block:A", "open_pr")
  eq({ calls[1].method, calls[1].params.block_id }, { "session.detach_block", "block:P" })
  calls = rex_toggle({ { block_id = "block:P", label = "review:pr", placement = "placed" } }, fg, "block:P", "open_pr")
  eq({ calls[1].method, calls[1].params.block_id }, { "session.detach_block", "block:P" })
  calls = rex_toggle({ { block_id = "block:T" } }, fg, "block:T", "open_pr")
  eq(calls[1].params.layout.block.label, "review:pr")
  eq(calls[1].params.layout.block.options.cwd, os.getenv("HOME"))
end)

test("the changed-files panel keeps the configured height, however few files there are", function()
  local function rows()
    local win = ui.files_panel().win
    return vim.api.nvim_win_get_height(win) - (vim.wo[win].winbar ~= "" and 1 or 0)
  end
  require("reviewr").close()
  assert(reviewr.open({ "master", "feature" }))
  eq(rows(), 10, "default")
  require("reviewr").close()
  require("reviewr.config").merge({ files_panel_height = 6, adapters = { "neovim-terminal", "filesystem-inbox" } })
  assert(reviewr.open({ "master", "feature" }))
  eq(#ui.files_panel().files, 4)
  eq(rows(), 6, "configured")
  local ok = pcall(require("reviewr.config").merge, { files_panel_height = 0 })
  assert(not ok, "rejects 0")
  require("reviewr.config").merge({ adapters = { "neovim-terminal", "filesystem-inbox" } })
end)

test("tmux: the key shows a review beside the pane, hides it, and brings the same one back", function()
  if vim.fn.executable("tmux") == 0 then return end
  local sock = "reviewr-test-" .. vim.fn.getpid()
  local function tmux(...)
    local r = vim.system(vim.list_extend({ "tmux", "-L", sock, "-f", "/dev/null" }, { ... }), { text = true }):wait()
    return vim.trim(r.stdout or ""), r.code
  end
  tmux("new-session", "-d", "-s", "main", "-x", "200", "-y", "50", "-c", repo)
  local socket_path = tmux("display", "-p", "#{socket_path}")
  local env = { TMUX = socket_path .. ",0,0" }
  tmux("set", "-g", "@reviewr-command", "sleep 600")
  local _, code = tmux("run-shell", plugin .. "/tmux/reviewr.tmux")
  eq(code, 0, "loads")
  assert(tmux("list-keys", "-T", "prefix"):find("prefix R%s+run%-shell[^\n]*toggle%.sh"), "prefix R bound")
  assert(tmux("list-keys", "-T", "root"):find("root User9%s+run%-shell[^\n]*toggle%.sh"), "cmd+r sequence bound")
  local first = tmux("display", "-p", "-t", "main", "#{pane_id}")
  local function toggle(pane)
    local r = vim.system({ "sh", plugin .. "/tmux/toggle.sh", pane }, { env = env, text = true }):wait()
    eq(r.code, 0, "toggle " .. (r.stderr or ""))
  end
  local function panes(target) return vim.split(tmux("list-panes", "-t", target, "-F", "#{pane_id}\t#{@reviewr}"), "\n") end
  toggle(first)
  local shown = panes("main")
  eq(#shown, 2, "opened beside")
  local review = vim.split(shown[2], "\t")[1]
  eq(vim.split(shown[2], "\t")[2], repo, "marked with its repository")
  toggle(first)
  eq(#panes("main"), 1, "hidden")
  assert(vim.tbl_contains(vim.tbl_map(function(l) return vim.split(l, "\t")[1] end, vim.split(
    tmux("list-panes", "-s", "-t", "=reviewr", "-F", "#{pane_id}"), "\n")), review), "kept running")
  toggle(first)
  eq(vim.tbl_map(function(l) return vim.split(l, "\t")[1] end, panes("main")), { first, review }, "the same review back")
  toggle(review)
  eq(#panes("main"), 1, "pressed in the review, hides it")
  tmux("kill-server")
end)

test("the diff panes mark the cursor line by its number only, so no underline crosses the diff", function()
  vim.o.cursorline = true
  assert(reviewr.open({ "master", "feature" }))
  local d = ui.panes()
  for _, w in ipairs({ d.left_win, d.right_win }) do eq(vim.wo[w].cursorlineopt, "number") end
  eq(vim.wo[ui.files_panel().win].cursorlineopt, "line", "the panel highlights its whole row")
  vim.api.nvim_set_current_win(d.right_win)
  local picker = pick_win({ "one", "two" }, { prompt = "Pick" }, function() end)
  eq(vim.wo[picker].cursorline, false, "the picker draws its own selection")
  vim.api.nvim_win_close(picker, true)
  vim.o.cursorline = false
end)

test("with nothing to review the tab still opens, says so, and fills in on refresh", function()
  require("reviewr").close()
  git("checkout -q -- .")
  eq(reviewr.set_scope("uncommitted"), nil, "nothing to review")
  assert(ui.is_open(), "the review tab is open")
  eq(vim.wo[ui.files_panel().win].winbar, "  changed files (0)  ")
  eq(lines(ui.panes().right_buf), { "  No changes to review (uncommitted)." })
  vim.api.nvim_set_current_win(ui.panes().right_win)
  assert(vim.fn.maparg("q", "n", false, true).buffer == 1, "keys work in the empty review")
  write(repo .. "/g.lua", { "a change" })
  assert(reviewr.refresh(), "fills in")
  eq(panel_lines()[1]:match("g%.lua") ~= nil, true)
  git("checkout -q -- .")
end)

test("an edit in the same second as the commit, at the same size, still shows", function()
  local other = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(other, "p")
  local function g(args) return sh("git -C " .. vim.fn.shellescape(other) .. " " .. args) end
  g("init -q -b main")
  g("config user.email t@t && git -C " .. other .. " config user.name t")
  -- commit and edit within one second, so the index and the file share it
  repeat
    local second = os.time()
    write(other .. "/a.txt", { "one" })
    g("add . && git -C " .. other .. " commit -qm init")
    write(other .. "/a.txt", { "ONE" })
  until os.time() == second
  vim.wait(1100)
  local tree = require("reviewr.git").snapshot(other)
  eq(vim.trim(g("diff --name-only HEAD " .. tree)), "a.txt")
  vim.fn.delete(other, "rf")
end)

-- origin: refs/pull/7/head adds b.txt on a.txt's edit; main moved on after. A
-- clone sits under roots/, its origin URL a github.com one that git rewrites
-- to the local origin, as the plugin finds clones by URL.
local pr = {}
do
  pr.base = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(pr.base .. "/roots", "p")
  vim.fn.mkdir(pr.base .. "/elsewhere", "p")
  pr.seed, pr.origin, pr.clone = pr.base .. "/seed", pr.base .. "/origin.git", pr.base .. "/roots/widgets"
  local function in_(dir, args) return sh("git -C " .. vim.fn.shellescape(dir) .. " " .. args) end
  sh("git init -q -b main " .. pr.seed)
  in_(pr.seed, "config user.email t@t && git -C " .. pr.seed .. " config user.name t")
  write(pr.seed .. "/a.txt", { "one", "two" })
  in_(pr.seed, "add . && git -C " .. pr.seed .. " commit -qm init")
  sh("git clone -q --bare " .. pr.seed .. " " .. pr.origin)
  in_(pr.seed, "remote add origin " .. pr.origin)
  in_(pr.seed, "checkout -qb feat")
  write(pr.seed .. "/a.txt", { "one", "TWO" })
  write(pr.seed .. "/b.txt", { "hello", "world" })
  in_(pr.seed, "add . && git -C " .. pr.seed .. " commit -qm 'Add b'")
  in_(pr.seed, "push -q origin HEAD:refs/pull/7/head")
  in_(pr.seed, "checkout -q main")
  write(pr.seed .. "/c.txt", { "main only" })
  in_(pr.seed, "add . && git -C " .. pr.seed .. " commit -qm 'main moves on' && git -C " .. pr.seed .. " push -q origin main")
  sh("git clone -q " .. pr.origin .. " " .. pr.clone)
  in_(pr.clone, "config user.email t@t && git -C " .. pr.clone .. " config user.name t")
  in_(pr.clone, "config url." .. pr.origin .. ".insteadOf https://github.com/acme/widgets.git")
  in_(pr.clone, "remote set-url origin https://github.com/acme/widgets.git")
  pr.git = function(args) return in_(pr.clone, args) end
  pr.push = function(args) return in_(pr.seed, args) end
end

local github = require("reviewr.github")
local gh_run = github.run
local function view(n, extra)
  return vim.tbl_extend("force", { number = n, title = "Add b", baseRefName = "main", headRefName = "feat",
    headRepository = { name = "widgets" }, headRepositoryOwner = { login = "acme" },
    url = "https://github.com/acme/widgets/pull/" .. n }, extra or {})
end
local function gh_stub(handler) github.run = function(args) return handler(args) end end
local function files_shown()
  return vim.tbl_map(function(f) return f.path end, ui.files_panel().files)
end
local function user_refs()
  return pr.git("for-each-ref --format='%(refname) %(objectname)' | grep -v refs/reviewr; git -C " .. pr.clone
    .. " rev-parse HEAD; git -C " .. pr.clone .. " status --porcelain")
end
local function leave_pr_review()
  reviewr.close()
  vim.cmd("cd " .. repo)
end

test("pr scope shows the PR's files against its merge base and leaves the user's refs, index and HEAD alone", function()
  gh_stub(function() return view(7) end)
  local before = user_refs()
  reviewr.close()
  vim.cmd("cd " .. pr.clone)
  assert(reviewr.set_scope("pr", { pr = 7 }))
  eq(files_shown(), { "a.txt", "b.txt" }, "main's own commit is not part of the PR")
  eq(require("reviewr.scope").get().label, "PR #7: Add b")
  reviewr.open_file("a.txt")
  eq(lines(ui.panes().left_buf), { "one", "two" }, "left is the merge base")
  eq(lines(ui.panes().right_buf), { "one", "TWO" })
  eq(user_refs(), before)
  assert(vim.trim(pr.git("rev-parse refs/reviewr/pr/7")) ~= "", "head kept in a private ref")
end)

test("refresh in a PR view fetches again, so a new push shows", function()
  pr.push("checkout -q feat")
  write(pr.seed .. "/d.txt", { "later" })
  pr.push("add . && git -C " .. pr.seed .. " commit -qm later && git -C " .. pr.seed .. " push -q -f origin HEAD:refs/pull/7/head")
  pr.push("checkout -q main")
  assert(reviewr.refresh())
  eq(files_shown(), { "a.txt", "b.txt", "d.txt" })
end)

test("comments on a PR view export in the usual message", function()
  store.clear()
  reviewr.open_file("b.txt")
  vim.api.nvim_set_current_win(ui.panes().right_win)
  reviewr.add_comment({ start = 2, body = "why world" })
  local ok, n = reviewr.export("clipboard")
  eq({ ok, n }, { true, 1 })
  eq(vim.fn.getreg('"'), table.concat({
    "Code review comments from my editor:",
    "",
    "1. b.txt:2",
    "   > world",
    "   Comment: why world",
    "",
    "Make the requested changes and answer any questions. Reply per item.",
  }, "\n"))
  store.clear()
end)

test("a fetch failure keeps the current view and reports git's error", function()
  gh_stub(function() return view(8) end)
  local notes, notify = {}, vim.notify
  vim.notify = function(msg) table.insert(notes, msg) end
  local res = reviewr.set_scope("pr", { pr = 8 })
  vim.notify = notify
  eq(res, nil)
  eq(require("reviewr.scope").get().label, "PR #7: Add b")
  eq(files_shown(), { "a.txt", "b.txt", "d.txt" })
  assert(notes[1] and notes[1]:find("could not fetch PR #8", 1, true) and notes[1]:find("refs/pull/8/head", 1, true),
    vim.inspect(notes))
end)

local pcache = require("reviewr.cache")
local gh_run_async = github.run_async
local function fresh_cache()
  local dir = vim.fn.tempname()
  require("reviewr.config").get().cache_dir = dir
  return dir
end
-- handler(args, cb) answers the async gh calls, now or later
local function gh_async(handler) github.run_async = function(args, _, cb) handler(args, cb) end end
local function is_list(args) return args[2] == "list" end
local function pr_item(n, title, extra)
  return vim.tbl_extend("force", { number = n, title = title, author = { login = "mrk" }, isDraft = false,
    updatedAt = "2020-01-01T00:00:00Z", url = "https://github.com/acme/widgets/pull/" .. n }, extra or {})
end
local function details_of(n)
  return { number = n, title = "T" .. n, state = "OPEN", url = "https://github.com/acme/widgets/pull/" .. n,
    author = { login = "mrk" }, body = "b", statusCheckRollup = {
      { __typename = "CheckRun", name = "x", status = "COMPLETED", conclusion = "SUCCESS" } } }
end
local function picker_lines()
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()), 0, -1, false)
end
local function footer_text()
  local footer = vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).footer
  return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, footer))
end
local function cursor_line() return picker_lines()[vim.api.nvim_win_get_cursor(0)[1]] end

test("gp opens from the cached list at once, then updates in place keeping the selection by url", function()
  fresh_cache()
  assert(vim.fn.maparg("gp", "n", false, true).buffer == 1, "gp not bound in the diff")
  local repo = require("reviewr.state").get().repo
  pcache.write(pcache.list_path(repo), { pr_item(3, "Other"), pr_item(7, "Add b", { isDraft = true }) })
  local fetched
  gh_async(function(args, cb) if is_list(args) then fetched = cb end end)
  gh_stub(function() return view(7) end)
  reviewr.pick_pr()
  assert(fetched, "the fetch started")
  eq(#picker_lines(), 4, "the cached rows are already shown")
  assert(footer_text():find("refreshing…", 1, true), "footer says it is refreshing")
  press_keys("j")
  assert(cursor_line():find("Add b", 1, true))
  fetched({ pr_item(9, "New"), pr_item(3, "Other"), pr_item(7, "Add b", { isDraft = true }) })
  eq(#picker_lines(), 6)
  assert(cursor_line():find("Add b", 1, true), "the selection stays on the same PR")
  assert(not footer_text():find("refreshing", 1, true), "footer is clear again")
  eq(pcache.read(pcache.list_path(repo))[1].number, 9, "the new list is cached")
  press_keys("<CR>")
  eq(require("reviewr.scope").get().label, "PR #7: Add b")
  leave_pr_review()
end)

test("with no cached list the picker shows a loading line, then the items", function()
  fresh_cache()
  local fetched
  gh_async(function(args, cb) if is_list(args) then fetched = cb end end)
  reviewr.pick_pr()
  assert(picker_lines()[1]:find("Loading pull requests…", 1, true))
  press_keys("<CR>")
  assert(vim.api.nvim_win_get_config(0).relative ~= "", "Enter on the loading line does nothing")
  fetched({ pr_item(3, "Other") })
  assert(picker_lines()[1]:find("Other", 1, true))
  press_keys("<Esc>")
end)

test("a failed fetch keeps the cached list and says offline; with no cache it shows the error", function()
  fresh_cache()
  local git = require("reviewr.git")
  local repo = (require("reviewr.state").get() or {}).repo or git.git_root(vim.fn.getcwd()) or vim.fn.getcwd()
  pcache.write(pcache.list_path(repo), { pr_item(3, "Other") })
  local fetched
  gh_async(function(_, cb) fetched = cb end)
  reviewr.pick_pr()
  fetched(nil, "no route to host\nmore")
  assert(picker_lines()[1]:find("Other", 1, true), "cached rows kept")
  assert(footer_text():find("offline: no route to host", 1, true))
  assert(not footer_text():find("more", 1, true), "only the first line")
  press_keys("<Esc>")
  fresh_cache()
  reviewr.pick_pr()
  fetched(nil, "boom")
  assert(picker_lines()[1]:find("Could not load pull requests: boom", 1, true))
  local win = vim.api.nvim_get_current_win()
  press_keys("<Esc>")
  assert(not vim.api.nvim_win_is_valid(win), "Esc closes")
end)

test(":ReviewrPR without an argument opens the cached list with check marks from the rollup state", function()
  fresh_cache()
  local function found(n, repo, extra)
    return vim.tbl_extend("force", pr_item(n, "T" .. n, { repository = { nameWithOwner = repo } }), extra)
  end
  pcache.write(pcache.list_path(nil), {
    found(1, "acme/widgets", { section = "yours", checks = "SUCCESS" }),
    found(2, "acme/other", { section = "yours", checks = "FAILURE" }),
    found(3, "acme/lib", { section = "requested", checks = "PENDING" }),
    found(4, "acme/lib", { section = "requested" }),
  })
  gh_async(function() end)
  reviewr.open_pr()
  local lines = picker_lines()
  eq(#lines, 2 + 4 * 2)
  eq(lines[1], " Yours")
  local function marked(line, mark) return line:sub(-#mark) == mark end
  assert(marked(lines[2], "✓") and marked(lines[4], "✗") and marked(lines[7], "●"), "marks")
  assert(not marked(lines[9], "✓") and not marked(lines[9], "✗") and not marked(lines[9], "●"), "no checks, no mark")
  eq(lines[6], " Review requested")
  press_keys("<Esc>")
end)

test("the list arrives as one GraphQL search and maps to sections, a PR in both under Yours", function()
  local function node(n, repo, rollup)
    return { number = n, title = "T" .. n, url = "https://github.com/" .. repo .. "/pull/" .. n, isDraft = false,
      updatedAt = "2020-01-0" .. n .. "T00:00:00Z", reviewDecision = vim.NIL, author = { login = "a" },
      repository = { nameWithOwner = repo },
      commits = { nodes = { { commit = { statusCheckRollup = rollup or vim.NIL } } } } }
  end
  local sent
  gh_async(function(args, cb)
    sent = args
    cb({ data = {
      mine = { nodes = { node(1, "acme/a", { state = "SUCCESS" }), node(2, "acme/b") } },
      review = { nodes = { node(2, "acme/b"), node(3, "acme/c", { state = "FAILURE" }) } },
    } })
  end)
  local got
  github.search_prs(function(rows) got = rows end)
  eq(sent[1], "api")
  eq(sent[2], "graphql")
  assert(table.concat(sent, " "):find("author:@me", 1, true) and table.concat(sent, " "):find("review-requested:@me", 1, true))
  eq(vim.tbl_map(function(r) return { r.number, r.section, r.checks } end, got),
    { { 3, "requested", "FAILURE" }, { 2, "yours", nil }, { 1, "yours", "SUCCESS" } })
end)

test("the first eight details load in the background, four gh processes at a time", function()
  fresh_cache()
  local list = {}
  for n = 1, 10 do table.insert(list, pr_item(n, "T" .. n)) end
  pcache.write(pcache.list_path(nil), vim.tbl_map(function(pr)
    return vim.tbl_extend("force", pr, { repository = { nameWithOwner = "acme/widgets" }, section = "yours" })
  end, list))
  local held, started, max_running, running = {}, 0, 0, 0
  gh_async(function(args, cb)
    if args[1] ~= "pr" then return end
    started, running = started + 1, running + 1
    max_running = math.max(max_running, running)
    table.insert(held, function() running = running - 1; cb(details_of(tonumber(args[3]))) end)
  end)
  reviewr.open_pr()
  eq({ started, running }, { 4, 4 })
  while #held > 0 do table.remove(held, 1)() end
  eq(started, 8)
  eq(max_running, 4)
  local lines = picker_lines()
  assert(lines[2]:sub(-3) == "✓", "a loaded PR shows its checks mark")
  assert(lines[17]:sub(-3) ~= "✓", "the ninth is not loaded")
  press_keys("<Esc>")
end)

test("details from disk are reused only while the PR's updatedAt matches", function()
  fresh_cache()
  local same, changed = pr_item(1, "Same"), pr_item(2, "Changed")
  pcache.write(pcache.list_path(nil), {
    vim.tbl_extend("force", same, { repository = { nameWithOwner = "acme/widgets" }, section = "yours" }),
    vim.tbl_extend("force", changed, { repository = { nameWithOwner = "acme/widgets" }, section = "yours" }),
  })
  pcache.write(pcache.details_path(same.url), { updatedAt = same.updatedAt, details = details_of(1) })
  pcache.write(pcache.details_path(changed.url), { updatedAt = "2019-01-01T00:00:00Z", details = details_of(2) })
  local asked = {}
  gh_async(function(args, cb)
    if args[1] == "pr" then
      table.insert(asked, tonumber(args[3]))
      cb(details_of(2))
    end
  end)
  reviewr.open_pr()
  eq(asked, { 2 })
  eq(pcache.read(pcache.details_path(changed.url)).updatedAt, changed.updatedAt, "refetched details are stored")
  press_keys("<Esc>")
end)

test("the notice about a PR's worktree fits a narrow screen", function()
  local tree = pr.base .. "/" .. ("long-"):rep(20) .. "tree"
  pr.git("worktree add -q -b feat " .. tree .. " refs/reviewr/pr/7")
  gh_stub(function() return view(7) end)
  local columns, notify, said = vim.o.columns, vim.notify, nil
  vim.o.columns = 80
  vim.notify = function(text) said = text end
  reviewr.close()
  vim.cmd("cd " .. pr.clone)
  local ok, err = pcall(reviewr.set_scope, "pr", { pr = 7 })
  vim.notify, vim.o.columns = notify, columns
  leave_pr_review()
  pr.git("worktree remove --force " .. tree)
  pr.git("branch -q -D feat")
  assert(ok, err)
  assert(said and said:find("checked out", 1, true) and vim.fn.strwidth(said) <= 65, tostring(said))
end)

test("a PR whose head branch is checked out in a worktree opens that worktree's branch view", function()
  local wt = vim.fn.resolve(pr.base .. "/wt")
  pr.git("worktree add -q -b feat " .. wt .. " refs/reviewr/pr/7")
  gh_stub(function() return view(7) end)
  vim.cmd("cd " .. pr.clone)
  local notes, notify = {}, vim.notify
  vim.notify = function(msg) table.insert(notes, msg) end
  assert(reviewr.set_scope("pr", { pr = 7 }))
  vim.notify = notify
  write(wt .. "/a.txt", { "one", "TWO", "uncommitted" })
  assert(reviewr.refresh())
  eq(require("reviewr.scope").get().repo, wt)
  eq(require("reviewr.scope").get().name, "branch")
  eq(files_shown(), { "a.txt", "b.txt", "d.txt" })
  reviewr.open_file("a.txt")
  eq(lines(ui.panes().right_buf), { "one", "TWO", "uncommitted" }, "the worktree's edits show")
  assert(vim.tbl_contains(vim.tbl_map(function(m) return m:find("checked out", 1, true) ~= nil end, notes), true),
    "tells the user it switched")
  leave_pr_review()
  pr.git("worktree remove --force " .. wt)
  pr.git("branch -D feat")
end)

test(":ReviewrPR owner/repo#n from outside finds the clone under pr.roots", function()
  gh_stub(function(args)
    assert(vim.tbl_contains(args, "acme/widgets"), "views the PR in its own repository")
    return view(7)
  end)
  local roots = require("reviewr.config").get().pr.roots
  require("reviewr.config").get().pr.roots = { pr.base .. "/roots" }
  vim.cmd("cd " .. pr.base .. "/elsewhere")
  vim.cmd("ReviewrPR acme/widgets#7")
  require("reviewr.config").get().pr.roots = roots
  eq(require("reviewr.scope").get().repo, pr.clone)
  eq(vim.fn.resolve(vim.fn.getcwd()), pr.clone)
  eq(files_shown(), { "a.txt", "b.txt", "d.txt" })
  leave_pr_review()
end)

test("in a bare clone, working-tree views say so and PR and commit views work", function()
  local bare = pr.base .. "/bare.git"
  sh("git clone -q --bare " .. pr.origin .. " " .. bare)
  sh("git -C " .. bare .. " remote set-url origin https://github.com/acme/widgets.git")
  sh("git -C " .. bare .. " config url." .. pr.origin .. ".insteadOf https://github.com/acme/widgets.git")
  gh_stub(function() return view(7) end)
  assert(reviewr.set_scope("pr", { pr = 7, dir = bare }))
  eq(files_shown(), { "a.txt", "b.txt", "d.txt" })
  local notes, notify = {}, vim.notify
  vim.notify = function(msg) table.insert(notes, msg) end
  local res = reviewr.set_scope("branch")
  vim.notify = notify
  eq(res, nil)
  eq(notes, { "reviewr: no working tree in this clone; only PR and commit views work" })
  leave_pr_review()
  github.run = gh_run
  github.run_async = gh_run_async
end)

-- Two machines with a fake t3 each: "local", and "box" behind a fake ssh that
-- hands its words to a shell as sshd does. Each t3 logs its arguments and stdin.
local t3 = require("reviewr.t3")
local tcode = { dir = vim.fn.resolve(vim.fn.tempname()), path = vim.env.PATH, home = vim.env.HOME, t3home = vim.env.T3CODE_HOME }
do
  local function script(path, text)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    write(path, vim.split(text, "\n"))
    sh("chmod +x " .. path)
  end
  script(tcode.dir .. "/bin/ssh", [[#!/bin/sh
while [ "$1" != "--" ]; do shift; done
[ "$2" = down ] && { echo "ssh: connect to host down: timed out" >&2; exit 255; }
export T3CODE_HOME="]] .. tcode.dir .. [[/$2"
exec sh -c "$3"]])
  script(tcode.dir .. "/bin/t3", [[#!/bin/sh
printf '%s\n' "$*" >> "$T3CODE_HOME/calls"
case "$2" in
  list) cat "$T3CODE_HOME/list.json" ;;
  show) cat "$T3CODE_HOME/show.json" ;;
  send) [ ! -e "$T3CODE_HOME/slow" ] || sleep 1
    [ ! -e "$T3CODE_HOME/lost" ] || { cat > "$T3CODE_HOME/stdin"; exit 255; }
    [ ! -e "$T3CODE_HOME/broken" ] || { echo "server is not running" >&2; exit 1; }
    cat > "$T3CODE_HOME/stdin"; echo '{}' ;;
  start) cat > "$T3CODE_HOME/stdin"; echo '{"threadId":"new-1"}' ;;
esac]])
end
-- threads: { id, title, prs = { { number, state } }, extra }
local function machine(name, title, threads)
  local home = tcode.dir .. "/" .. name
  vim.fn.delete(home, "rf")
  vim.fn.mkdir(home .. "/userdata", "p")
  sh("sqlite3 " .. home .. "/userdata/statev2.sqlite " .. vim.fn.shellescape(
    "create table projection_projects (project_id, title, workspace_root, deleted_at, archived_at);"
    .. "insert into projection_projects values ('p-" .. name .. "', '" .. title:gsub("'", "''") .. "', '" .. pr.clone .. "', null, null),"
    .. "('gone', 'gone', '/', '2020', null);"))
  local rows = vim.tbl_map(function(t)
    return vim.tbl_extend("force", { threadId = t[1], title = t[2], status = "completed", waitingForInput = false,
      parentThreadId = vim.NIL, updatedAt = "2020-01-01T00:00:00Z", pullRequests = vim.tbl_map(function(p)
        return { host = "github.com", repository = "acme/widgets", number = p[1], state = p[2],
          url = "https://github.com/acme/widgets/pull/" .. p[1] }
      end, t[3]) }, t[4] or {})
  end, threads)
  write(home .. "/list.json", { vim.json.encode(rows) })
  if rows[1] then
    write(home .. "/show.json", { vim.json.encode({ thread = vim.tbl_extend("force", rows[1], { pendingRequestCount = 0 }) }) })
  end
  return home
end
local function read(path) return table.concat(vim.fn.readfile(path), "\n") end
local function until_(fn, what) assert(vim.wait(10000, fn, 10), "timed out: " .. what) end
local function with_t3(hosts, fn)
  local cfg = require("reviewr.config").get()
  vim.env.PATH = tcode.dir .. "/bin:" .. tcode.path
  vim.env.T3CODE_HOME = tcode.dir .. "/local"
  cfg.t3.hosts, cfg.cache_dir = hosts, vim.fn.tempname()
  local search, details = github.search_prs, github.pr_details
  github.search_prs = function(cb) cb({}) end
  github.pr_details = function() end
  local ok, err = pcall(fn)
  github.search_prs, github.pr_details = search, details
  vim.env.PATH, vim.env.T3CODE_HOME = tcode.path, tcode.t3home
  cfg.t3.hosts = {}
  if not ok then error(err, 0) end
end
local function in_view(text) return table.concat(picker_lines(), "\n"):find(text, 1, true) ~= nil end
local function settled() return footer_text():find("refreshing", 1, true) == nil end

test("the thread list joins every machine's threads and the pull requests no thread has; m shows merged ones", function()
  machine("local", "widgets", { { "a", "Local one", { { 7, "open" } } }, { "s", "A subagent", { { 7, "open" } }, { parentThreadId = "a", relationshipToParent = "subagent" } },
    { "f", "Forked one", { { 5, "open" } }, { parentThreadId = "a", relationshipToParent = "fork", updatedAt = "2019-01-01T00:00:00Z" } } })
  machine("box", "it's widgets", { { "b", "Remote one", { { 8, "open" } }, { updatedAt = "2021-01-01T00:00:00Z" } },
    { "c", "Done one", { { 6, "merged" } } }, { "d", "No PR", {} } })
  with_t3({ "local", "box" }, function()
    github.search_prs = function(cb)
      cb({ pr_item(7, "Has a thread", { repository = { nameWithOwner = "acme/widgets" } }),
        pr_item(9, "Loose one", { repository = { nameWithOwner = "acme/widgets" } }) })
    end
    reviewr.open_pr()
    until_(settled, "both machines")
    local titles = vim.tbl_filter(function(l) return l:find(" one", 1, true) or l:find("^ %u%l+") end, picker_lines())
    eq(vim.tbl_map(function(l) return l:match("(%u%l+ one)") or vim.trim(l) end, titles),
      { "Threads", "Remote one", "Local one", "Forked one", "Pull requests without a thread", "Loose one" })
    assert(in_view("box · it's widgets · 1 open"), "machine and project")
    press_keys("m")
    assert(in_view("Done one") and not in_view("No PR") and not in_view("A subagent"), "merged too")
    press_keys("<Esc>")
  end)
end)

test("a machine that doesn't answer is named and the others still list", function()
  machine("local", "widgets", { { "a", "Local one", { { 7, "open" } } } })
  with_t3({ "local", "down" }, function()
    reviewr.open_pr()
    until_(function() return footer_text():find("down: ssh: connect", 1, true) and in_view("Local one") end, "the error")
    press_keys("<Esc>")
  end)
end)

-- Opens the thread list, picks the first thread and comments on b.txt.
local function review_thread(loose)
  if loose then github.search_prs = function(cb) cb(loose) end end
  gh_stub(function(args) return view(tonumber(args[3])) end)
  reviewr.close()
  vim.cmd("cd " .. pr.clone)
  reviewr.open_pr()
  until_(settled, "the list")
  press_keys("<CR>")
  until_(function() return t3.target() ~= nil end, "the review")
  reviewr.add_comment({ file = "b.txt", side = "right", start = 1,
    at = vim.trim(pr.git("rev-parse refs/reviewr/pr/7")), body = "Don't say `$(hello)`" })
end
local function in_box(text) return footer_text():find(text, 1, true) ~= nil end

test("s shows the message, and Enter sends it as edited to the thread on its own machine, once", function()
  machine("local", "widgets", {})
  local home = machine("box", "widgets", { { "thread:b'1", "Remote one", { { 7, "open" } } } })
  with_t3({ "local", "box" }, function()
    review_thread()
    local result
    reviewr.export("send", function(...) result = { ... } end)
    until_(function() return in_box("idle: starts at once") end, "the thread's state")
    assert(vim.fn.filereadable(home .. "/stdin") == 0, "nothing sent before Enter")
    vim.api.nvim_buf_set_lines(0, -1, -1, false, { "Thanks!" })
    press_keys("<CR>")
    until_(function() return result end, "delivery")
    eq({ result[1], result[2] }, { true, 1 })
    eq(read(home .. "/stdin"), table.concat({ "Code review comments from my editor:",
      "Pull request: https://github.com/acme/widgets/pull/7 (branch feat into main)", "",
      "1. b.txt:1", "   > hello", "   Comment: Don't say `$(hello)`", "",
      "Make the requested changes and answer any questions. Reply per item.", "Thanks!" }, "\n"))
    assert(read(home .. "/calls"):find("thread send thread:b'1 - --json", 1, true), read(home .. "/calls"))
    local ok, why = reviewr.export("send")
    eq({ ok, why }, { false, "no new comments on this pull request" })
    leave_pr_review()
    eq(t3.target(), nil, "closing forgets the thread")
  end)
end)

test("Esc keeps the comments unsent, a waiting thread warns, and a failed send stays open", function()
  local home = machine("box", "widgets", { { "b", "Remote one", { { 7, "open" } } } })
  write(home .. "/show.json", { (read(home .. "/show.json"):gsub('"pendingRequestCount":0', '"pendingRequestCount":1')) })
  with_t3({ "box" }, function()
    review_thread()
    reviewr.export("send")
    until_(function() return in_box("it asked you something") end, "the warning")
    press_keys("<Esc>")
    eq(#store.unsent(), 1)
    write(home .. "/broken", { "" })
    reviewr.export("send")
    until_(function() return in_box("it asked you something") end, "the warning again")
    press_keys("<CR>")
    until_(function() return in_box("not sent: server is not running") end, "the failure")
    eq(#store.unsent(), 1)
    press_keys("<Esc>")
    leave_pr_review()
  end)
end)

local function sends(home)
  return #vim.tbl_filter(function(l) return l:find("^thread send") end, vim.fn.readfile(home .. "/calls"))
end
-- Runs fn and returns what it notified.
local function notified(fn)
  local notify, seen = vim.notify, {}
  vim.notify = function(text) table.insert(seen, text) end
  local ok, err = pcall(fn, seen)
  vim.notify = notify
  if not ok then error(err, 0) end
  return table.concat(seen, "\n")
end

test("leaving the box while the message is on its way doesn't let it go out twice", function()
  local home = machine("box", "widgets", { { "b", "Remote one", { { 7, "open" } } } })
  write(home .. "/slow", { "" })
  with_t3({ "box" }, function()
    review_thread()
    local sent
    reviewr.export("send", function(ok) sent = ok end)
    until_(function() return in_box("idle") end, "the thread's state")
    press_keys("<CR>")
    press_keys("<Esc>")
    local said = notified(function() reviewr.export("send") end)
    assert(said:find("still on its way", 1, true), said)
    until_(function() return sent end, "delivery")
    eq({ sends(home), #store.unsent() }, { 1, 0 })
    leave_pr_review()
  end)
end)

test("a send that may have arrived is not called unsent, and the next box says so", function()
  local home = machine("box", "widgets", { { "b", "Remote one", { { 7, "open" } } } })
  write(home .. "/lost", { "" })
  with_t3({ "box" }, function()
    review_thread()
    reviewr.export("send")
    until_(function() return in_box("idle") end, "the thread's state")
    press_keys("<CR>")
    until_(function() return in_box("may have arrived") end, "the doubt")
    press_keys("<CR>")
    vim.wait(300)
    eq(sends(home), 1, "Enter doesn't repeat it")
    press_keys("<Esc>")
    reviewr.export("send")
    until_(function() return in_box("the last one may have arrived") end, "the warning")
    press_keys("<Esc>")
    leave_pr_review()
  end)
end)

test("a busy thread isn't called idle, and copying first doesn't keep s from sending", function()
  local home = machine("box", "widgets", { { "b", "Remote one", { { 7, "open" } }, { status = "queued" } } })
  with_t3({ "box" }, function()
    review_thread()
    local copy = require("reviewr.clipboard").copy
    require("reviewr.clipboard").copy = function() end
    reviewr.export("clipboard")
    require("reviewr.clipboard").copy = copy
    reviewr.export("send")
    until_(function() return in_box("working: this is its next turn") end, "the thread's state")
    press_keys("<Esc>")
    leave_pr_review()
  end)
end)

test("a pull request gets no new thread while a machine that may have one hasn't answered", function()
  local home = machine("box", "widgets", {})
  with_t3({ "box" }, function()
    local loose = pr_item(7, "Loose one", { repository = { nameWithOwner = "acme/widgets" } })
    review_thread({ loose })
    local known = t3.target().known
    known.loading.box = true
    local said = notified(function() reviewr.export("send") end)
    assert(said:find("still reading the threads on box", 1, true), said)
    known.loading.box, known.failed.box = nil, true
    reviewr.export("send")
    assert(in_box("no full answer from box"), footer_text())
    press_keys("<Esc>")
    known.by_host.box = t3.parse("\30" .. '{"id":"p","title":"w"}\n\n' .. vim.json.encode({ { threadId = "late", title = "Late",
      status = "idle", pullRequests = { { host = "github.com", repository = "acme/widgets", number = 7, state = "open", url = loose.url } } } }), "box")
    reviewr.export("send")
    eq(t3.target().thread.id, "late", "the thread that turned up takes it")
    assert(not table.concat(picker_lines(), "\n"):find("gh pr checkout", 1, true), "its branch is there already")
    press_keys("<Esc>")
    assert(not read(home .. "/calls"):find("thread start", 1, true))
    leave_pr_review()
  end)
end)

test("a pull request T3 missed the reopening of is listed under its thread", function()
  local thread = { id = "a", title = "A", host = "local", prs = { { url = "https://github.com/acme/widgets/pull/7", state = "closed" } } }
  local rows = require("reviewr.threads").rows({ ["local"] = { threads = { thread } } }, { pr_item(7, "T7") }, false)
  eq({ #rows, rows[2].id }, { 2, "a" })
end)

test("a picker opened over another keeps the focus, and gives it back when it closes", function()
  local first = ui.pick({ "one" }, { prompt = "first" }, function() end)
  local second = ui.pick({ "two" }, { prompt = "second" }, function() end)
  local turns = 0
  local counter = vim.api.nvim_create_autocmd("WinEnter", { callback = function()
    turns = turns + 1
    assert(turns < 20, "the pickers take the focus from each other")
  end })
  vim.wait(100)
  vim.api.nvim_del_autocmd(counter)
  eq(vim.api.nvim_get_current_win(), second.win)
  press_keys("<Esc>")
  eq(vim.api.nvim_get_current_win(), first.win)
  press_keys("<Esc>")
end)

test("a title with % shows as it is in the winbar", function()
  t3.set_target({ host = "box", thread = { id = "b", title = "Fix 100% CPU %{1+1}" }, urls = {} })
  local shown = vim.api.nvim_eval_statusline(ui.winbar(), {}).str
  t3.set_target(nil)
  assert(shown:find("Fix 100% CPU %{1+1}", 1, true), shown)
end)

test("a machine without T3 projects lists nothing and is not an error", function()
  local home = machine("bare", "widgets", {})
  sh("sqlite3 " .. home .. "/userdata/statev2.sqlite 'delete from projection_projects'")
  with_t3({ "bare" }, function()
    local got
    t3.list("bare", function(data, err) got = { data, err } end)
    until_(function() return got end, "the list")
    eq({ #got[1].projects, got[2] }, { 0, nil })
    assert(vim.fn.filereadable(home .. "/calls") == 0, "t3 is not asked about a project without a name")
  end)
end)

test("comments made outside the pull request don't go to its thread", function()
  machine("box", "widgets", { { "b", "Remote one", { { 7, "open" } } } })
  with_t3({ "box" }, function()
    review_thread()
    store.clear()
    reviewr.set_scope("commit", { commit = "HEAD" })
    reviewr.add_comment({ file = "a.txt", side = "right", start = 1, body = "elsewhere" })
    local ok, why = reviewr.export("send")
    eq({ ok, why }, { false, "no new comments on this pull request" })
    reviewr.open({ "HEAD" })
    eq(t3.target(), nil, "another review forgets the thread")
    leave_pr_review()
  end)
end)

test("sending on a pull request without a thread starts one in its project, in a worktree", function()
  local home = machine("box", "widgets", {})
  with_t3({ "box" }, function()
    github.search_prs = function(cb) cb({ pr_item(7, "Loose one", { repository = { nameWithOwner = "acme/widgets" } }) }) end
    review_thread()
    local sent
    reviewr.export("send", function(ok) sent = ok end)
    press_keys("<CR>")
    until_(function() return sent end, "the new thread")
    assert(read(home .. "/calls"):find("thread start p-box - --title Review PR #7 --worktree main --json", 1, true), read(home .. "/calls"))
    assert(read(home .. "/stdin"):find("gh pr checkout 7", 1, true))
    eq(t3.target().thread.id, "new-1", "the next send goes to that thread")
    leave_pr_review()
  end)
end)

test("a merged pull request still shows its changes", function()
  pr.push("checkout -q main")
  local before = vim.trim(pr.push("rev-parse HEAD"))
  pr.push("merge -q --no-ff -m merged feat")
  pr.push("push -q origin main")
  sh("git -C " .. pr.origin .. " config uploadpack.allowAnySHA1InWant true")
  gh_stub(function() return view(7, { state = "MERGED", baseRefOid = before }) end)
  reviewr.close()
  vim.cmd("cd " .. pr.clone)
  assert(reviewr.set_scope("pr", { pr = 7 }))
  assert(vim.tbl_contains(files_shown(), "b.txt"))
  leave_pr_review()
end)

test("the T3 action opens the thread's review in the reviews session, made the first time, and brings it up", function()
  local bin, log = tcode.dir .. "/rexbin", tcode.dir .. "/rex.log"
  vim.fn.mkdir(bin, "p")
  write(bin .. "/rex", { "#!/bin/sh", "echo \"$*\" >> " .. log, 
    'if [ "$1 $2" = "window new" ] && [ ! -e ' .. log .. '.made ]; then exit 1; fi; touch ' .. log .. '.made',
    'case "$1" in window) echo \'{"window_id":"window:4","block_ids":["block:1"],"revision":2}\' ;;',
    'session) echo \'{ "session_id": "session:9", "windows": [ { "window_id": "window:1" } ] }\' ;;',
    'new) echo \'{ "session_id": "session:9", "initial_windows": [ { "window_id": "window:4" } ] }\' ;; esac' })
  write(bin .. "/open", { "#!/bin/sh", "exit 0" })
  sh("chmod +x " .. bin .. "/*")
  local open = "PATH=" .. bin .. ":$PATH T3CODE_THREAD_ID=thread:1 bash " .. plugin .. "/t3/open.sh"
  sh(open)
  sh(open)
  local calls = vim.fn.readfile(log)
  eq(vim.tbl_map(function(c) return c:match("^%S+ %S+") end, calls),
    { "window new", "new t3-reviews", "session inspect", "do session.select", "window new", "session inspect", "do session.select" })
  assert(calls[5]:find("-s t3-reviews ", 1, true) and calls[5]:find("-c ReviewrThreads thread:1", 1, true), calls[5])
  eq(calls[7], "do session.select session_id=session:9 window_id=window:4")
  write(bin .. "/rex", { "#!/bin/sh", "echo '{}'" })
  assert(vim.fn.system(open .. " 2>&1"):find("rex did not open a session", 1, true), "says what went wrong")
  vim.fn.system("PATH=" .. bin .. ":$PATH bash " .. plugin .. "/t3/open.sh 'x | qa'")
  eq(vim.v.shell_error, 2, "only a thread id reaches Neovim's command line")
end)

test("close drops comments and the review tab, even as the only tab", function()
  vim.cmd("tabonly")
  reviewr.add_comment({ file = "g.lua", start = 1, body = "x" })
  reviewr.close()
  eq(store.count(), 0)
  assert(not ui.is_open())
  eq(#vim.api.nvim_list_tabpages(), 1)
end)

io.stdout:write(string.format("\n%d passed, %d failed\n", passed, failures))
vim.fn.delete(repo, "rf")
vim.fn.delete(pr.base, "rf")
os.exit(failures == 0 and 0 or 1)
