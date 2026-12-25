-- reviewr.t3: the one place that talks to T3 Code, on this machine or over ssh
local config = require("reviewr.config")
local git = require("reviewr.git")

local M = {}

local ROOT = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
local T3 = 'PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; '
  .. 'T3=$(command -v t3 || echo "$HOME/.t3/bin/t3"); exec "$T3" "$@"'

-- Who a review goes to: { host, thread = { id, title } } or, for a pull request
-- no thread has, { new = true }; `urls` holds the pull requests it covers.
local target

function M.target() return target end
function M.set_target(t) target = t end

-- The target stays only for pull requests it covers.
function M.opened_pr(url)
  if target and not target.urls[url:lower()] then target = nil end
end

function M.here() return (vim.uv.os_gethostname():gsub("%..*$", "")) end

-- The configured machines; "local", or this machine's own name, needs no ssh.
function M.hosts()
  local out, seen = {}, {}
  for _, name in ipairs(config.get().t3.hosts) do
    local own = name == "local" or name == M.here()
    local host = own and "local" or name
    if not seen[host] then
      seen[host] = true
      table.insert(out, host)
    end
  end
  return out
end

function M.host_label(host) return host == "local" and M.here() or host end

local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- argv run on host; ssh hands its words to the login shell, so they are quoted.
function M.command(host, argv)
  if host == "local" then return argv end
  return { "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "--", host,
    table.concat(vim.tbl_map(quote, argv), " ") }
end

-- cb(stdout, err, unsure): err is set when the command failed, stdout even
-- then; unsure when it may have done its work all the same.
function M.run(host, argv, stdin, cb)
  local ok, err = pcall(vim.system, M.command(host, argv), { stdin = stdin, text = true, timeout = 60000 }, function(res)
    vim.schedule(function()
      local why = res.code ~= 0 and vim.trim(res.stderr or "") or nil
      local cut_off = res.code == 124 or res.signal ~= 0
      if why == "" then why = cut_off and "no answer in time" or "exited with " .. res.code end
      -- ssh exits 255 both when it never connected and when it lost the connection
      local unreached = why and (why:find("connect to host", 1, true) or why:find("resolve hostname", 1, true)
        or why:find("Permission denied", 1, true) or why:find("Host key verification", 1, true))
      cb(res.stdout or "", why, cut_off or (host ~= "local" and res.code == 255 and not unreached))
    end)
  end)
  if not ok then cb("", tostring(err)) end
end

local function decode(text)
  local ok, data = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  return ok and type(data) == "table" and data or nil
end

local function t3_json(host, args, stdin, cb)
  local argv = { "bash", "-c", T3, "t3" }
  vim.list_extend(argv, args)
  M.run(host, argv, stdin, function(out, err, unsure)
    -- a login script may print something first
    local data = not err and decode(out:match("{.*") or "") or nil
    cb(data, err or (not data and "t3 returned invalid JSON") or nil, unsure or (not err and not data))
  end)
end

local function thread_of(t, host, project)
  local prs = {}
  for _, pr in ipairs(t.pullRequests or {}) do
    if pr.host == "github.com" then
      table.insert(prs, { number = pr.number, url = pr.url, slug = pr.repository, state = pr.state })
    end
  end
  return { id = t.threadId, title = t.title, host = host, project = project, status = t.status,
    waiting = t.waitingForInput == true, updatedAt = t.updatedAt, prs = prs }
end

-- threads.sh's output as { projects, threads }: every project with its GitHub
-- repositories, and the threads that have pull requests, subagents' left out.
function M.parse(out, host)
  local data = { projects = {}, threads = {} }
  for _, record in ipairs(vim.split(out, "\30", { plain = true, trimempty = true })) do
    local head, remotes, list = record:match("^([^\n]*)\n([^\n]*)\n(.*)$")
    local project, threads = head and decode(head), list and decode(list)
    if project and threads then
      local slugs = {}
      for url in remotes:gmatch("%S+") do
        local slug = git.github_slug(url)
        if slug then slugs[slug] = true end
      end
      table.insert(data.projects, { id = project.id, title = project.title, host = host, slugs = slugs })
      for _, t in ipairs(threads) do
        local thread = thread_of(t, host, project.title)
        if #thread.prs > 0 and t.relationshipToParent ~= "subagent" then table.insert(data.threads, thread) end
      end
    end
  end
  return data
end

-- cb(data, err); a machine where only some projects failed gives both.
function M.list(host, cb)
  local script = table.concat(vim.fn.readfile(ROOT .. "/t3/threads.sh"), "\n") .. "\n"
  M.run(host, { "bash", "-s" }, script, function(out, err)
    local data = M.parse(out, host)
    cb((not err or #data.projects > 0) and data or nil, err)
  end)
end

-- cb(thread, err)
function M.show(host, id, cb)
  t3_json(host, { "thread", "show", id, "--messages", "1", "--json" }, nil, function(data, err)
    if not (data and data.thread) then return cb(nil, err or "no such thread") end
    local thread = thread_of(data.thread, host, nil)
    -- `show` has no waitingForInput; a thread asking something has a pending request
    thread.waiting = (data.thread.pendingRequestCount or 0) > 0
    cb(thread)
  end)
end

-- cb(ok, err, unsure)
function M.send(host, id, text, cb)
  t3_json(host, { "thread", "send", id, "-", "--json" }, text, function(data, err, unsure) cb(data ~= nil, err, unsure) end)
end

-- Starts a thread in its own worktree: cb(thread_id, err, unsure)
function M.start(project, opts, text, cb)
  t3_json(project.host, { "thread", "start", project.id, "-", "--title", opts.title, "--worktree", opts.base, "--json" },
    text, function(data, err, unsure)
      local id = data and (data.threadId or (data.thread or {}).threadId)
      cb(id, err or (not id and "t3 did not say which thread it started") or nil, unsure or (data and not id))
    end)
end

return M
