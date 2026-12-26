-- reviewr.threads: pick a T3 Code thread, then one of its pull requests, and
-- send the review back to that thread
local t3 = require("reviewr.t3")

local M = {}

-- T3's states of a thread nothing runs in; it has others while one does.
local AT_REST = { idle = true, completed = true, interrupted = true, failed = true, cancelled = true, rolled_back = true }

-- The open message box, or the one whose message is on its way. A second
-- would send the same comments again.
local current_box

local function first_line(text) return vim.split(tostring(text), "\n")[1] end

local function url_set(prs)
  local urls = {}
  for _, pr in ipairs(prs) do urls[pr.url:lower()] = true end
  return urls
end

local function open_ones(prs)
  return vim.tbl_filter(function(pr) return pr.state == "open" end, prs)
end

-- Reviews pr for `target`, which only takes hold once the review is open.
local function review(pr, target)
  if require("reviewr").open_pr_in(pr.slug, pr.number) then t3.set_target(target) end
end

local STATE_ICON = {
  open = { "pr_open", "ReviewrOk" }, merged = { "pr_open", "ReviewrNumber" }, closed = { "pr_open", "ReviewrFail" },
}

-- Picks one of a thread's pull requests; the only open one opens at once.
function M.pick_pr(thread, all)
  local ui = require("reviewr.ui")
  local target = { host = thread.host, thread = thread, urls = url_set(thread.prs) }
  local open = open_ones(thread.prs)
  if not all and #open == 1 then return review(open[1], target) end
  all = all or #open == 0
  local function rows() return all and thread.prs or open end
  local handle
  handle = ui.pick(rows(), {
    prompt = ui.title("pr_open", thread.title),
    action = "review",
    key = function(pr) return pr.url end,
    render_item = function(pr)
      local icon = STATE_ICON[pr.state] or STATE_ICON.open
      return { { { ui.icon(icon[1]), icon[2] }, { " " .. pr.slug .. " " }, { "#" .. pr.number, "ReviewrNumber" },
        { "  " .. (pr.state or "?"), "ReviewrDim" } } }
    end,
    preview = require("reviewr").preview_pr,
    keys = { m = { "merged too", function()
      all = not all
      handle.set_items(#rows() > 0 and rows() or { { note = "No open pull requests" } })
    end } },
  }, function(pr) if pr then review(pr, target) end end)
end

local function thread_row(thread)
  local ui = require("reviewr.ui")
  local open = #open_ones(thread.prs)
  local state = thread.waiting and { "asks you something", "ReviewrPending" }
    or not AT_REST[thread.status] and { "working", "ReviewrPending" } or nil
  local count = open > 0 and (open .. " open") or (#thread.prs .. " merged or closed")
  local second = { { "  " }, { t3.host_label(thread.host), "ReviewrNumber" },
    { " · " .. (thread.project or "?") .. " · " .. count, "ReviewrDim" } }
  local age = require("reviewr").ago(thread.updatedAt)
  if age then table.insert(second, { " · " .. age, "ReviewrDim" }) end
  if state then vim.list_extend(second, { { " · ", "ReviewrDim" }, state }) end
  return { { { ui.icon("user"), "ReviewrDim" }, { " " .. thread.title } }, second }
end

-- The rows of the list: threads with open pull requests (any, with `all`),
-- latest first, then `prs` no thread has.
function M.rows(by_host, prs, all)
  local threads, linked, open, rows = {}, {}, {}, {}
  for _, pr in ipairs(prs) do open[pr.url:lower()] = true end
  for _, data in pairs(by_host) do
    for _, thread in ipairs(data.threads) do
      for _, pr in ipairs(thread.prs) do
        linked[pr.url:lower()] = true
        -- T3 can miss that a pull request was reopened
        if pr.state == "closed" and open[pr.url:lower()] then pr.state = "open" end
      end
      if all or #open_ones(thread.prs) > 0 then table.insert(threads, thread) end
    end
  end
  table.sort(threads, function(a, b) return (a.updatedAt or "") > (b.updatedAt or "") end)
  if #threads > 0 then
    table.insert(rows, { heading = "Threads" })
    vim.list_extend(rows, threads)
  end
  local loose = vim.tbl_filter(function(pr) return not linked[pr.url:lower()] end, prs)
  if #loose > 0 then
    table.insert(rows, { heading = "Pull requests without a thread" })
    vim.list_extend(rows, loose)
  end
  return rows
end

-- What the details panel says about a thread: its pull requests.
local function thread_preview(thread, titles)
  local lines, marks = { thread.title, "" }, { { 0, 0, #thread.title, "ReviewrHeading" } }
  for _, pr in ipairs(thread.prs) do
    local name = pr.slug .. " #" .. pr.number
    table.insert(lines, name .. "  " .. (pr.state or "?"))
    table.insert(marks, { #lines - 1, 0, #name, "ReviewrNumber" })
    if titles[pr.url:lower()] then table.insert(lines, "  " .. titles[pr.url:lower()]) end
  end
  return lines, { highlights = marks }
end

-- The list of threads and loose pull requests, from the cache at once and
-- then from every machine and GitHub as each answers.
function M.pick()
  local ui, cache, reviewr = require("reviewr.ui"), require("reviewr.cache"), require("reviewr")
  local hosts = t3.hosts()
  local by_host, prs, all, errors = {}, cache.read(cache.list_path(nil)) or {}, false, {}
  for _, host in ipairs(hosts) do by_host[host] = cache.read(cache.threads_path(host)) end
  local pending = #hosts + 1
  -- what is known of each machine, for a pull request that seems to have no thread
  local known = { by_host = by_host, loading = {}, failed = {} }
  for _, host in ipairs(hosts) do known.loading[host] = true end
  local handle

  local function items()
    local rows = M.rows(by_host, prs, all)
    if #rows > 0 then return rows end
    return { { note = pending > 0 and "Loading threads…" or "No open pull requests" } }
  end
  local function show()
    if not handle.is_open() then return end
    handle.set_items(items())
    if #errors > 0 then return handle.set_status(table.concat(errors, "; "), "ReviewrFail") end
    handle.set_status(pending > 0 and "refreshing…" or nil)
  end

  handle = ui.pick(items(), {
    prompt = ui.title("pr_open", "Threads and pull requests"),
    action = "review",
    key = function(item) return item.id and (item.host .. "\0" .. item.id) or item.url end,
    stamp = function(item) return item.updatedAt or "" end,
    render_item = function(item)
      if item.prs then return thread_row(item) end
      return reviewr.pr_row(function(pr) return pr.repository.nameWithOwner end)(item)
    end,
    preview = function(item, done)
      if not item.prs then return reviewr.preview_pr(item, done) end
      local titles = {}
      for _, pr in ipairs(prs) do titles[pr.url:lower()] = pr.title end
      done(thread_preview(item, titles))
    end,
    keys = { m = { "merged too", function() all = not all; show() end } },
  }, function(item)
    if not item then return end
    if item.prs then return M.pick_pr(item, all) end
    review({ slug = item.repository.nameWithOwner, number = item.number },
      { new = true, known = known, urls = url_set({ item }) })
  end)
  handle.set_status("refreshing…")

  for _, host in ipairs(hosts) do
    t3.list(host, function(data, err)
      pending = pending - 1
      known.loading[host], known.failed[host] = nil, err and true or nil
      -- half a list must not replace a whole one
      if data and (not err or not by_host[host]) then by_host[host] = data end
      if data and not err then cache.write(cache.threads_path(host), data) end
      if err then table.insert(errors, t3.host_label(host) .. ": " .. first_line(err)) end
      show()
    end)
  end
  require("reviewr.github").search_prs(function(found, err)
    pending = pending - 1
    if found then
      prs = found
      cache.write(cache.list_path(nil), found)
    else
      table.insert(errors, "GitHub: " .. first_line(err))
    end
    show()
  end)
end

-- Opens the pull requests of one of this machine's threads (the T3 action).
function M.open(id)
  t3.show("local", id, function(thread, err)
    if not thread then
      vim.notify("reviewr: could not read the T3 thread: " .. first_line(err), vim.log.levels.WARN)
    elseif #thread.prs == 0 then
      vim.notify("reviewr: \"" .. thread.title .. "\" has no pull request yet", vim.log.levels.INFO)
    else
      return M.pick_pr(thread)
    end
    M.pick()
  end)
end

-- Projects of the pull request's repository, on any machine.
function M.projects_for(by_host, slug)
  local out = {}
  for _, host in ipairs(t3.hosts()) do
    for _, project in ipairs((by_host[host] or {}).projects or {}) do
      if project.slugs[slug:lower()] then table.insert(out, project) end
    end
  end
  return out
end

-- The latest thread that has the pull request, on any machine, or nil.
local function thread_with(by_host, url)
  local found
  for _, data in pairs(by_host) do
    for _, thread in ipairs(data.threads) do
      if url_set(thread.prs)[url:lower()] and (not found or (thread.updatedAt or "") > (found.updatedAt or "")) then
        found = thread
      end
    end
  end
  return found
end

local function machines(set)
  return table.concat(vim.tbl_map(t3.host_label, vim.tbl_keys(set)), ", ")
end

-- Shows the message for editing and delivers it: on_sent(label) after T3 took
-- it. pr: { url, number, slug, base }; build(new) returns the message, for a
-- new thread or one that knows the pull request.
function M.send(target, pr, build, on_sent)
  local ui = require("reviewr.ui")
  if current_box and (current_box.sending or current_box.is_open()) then
    local why = current_box.sending and "the last message is still on its way" or "the message is already open"
    return vim.notify("reviewr: " .. why, vim.log.levels.WARN)
  end
  if target.new then
    local thread = thread_with(target.known.by_host, pr.url)
    if thread then
      target.new, target.host, target.thread = nil, thread.host, thread
    elseif next(target.known.loading) then
      return vim.notify("reviewr: still reading the threads on " .. machines(target.known.loading)
        .. "; one may have this pull request. Try again in a moment", vim.log.levels.WARN)
    end
  end

  -- deliver(text, done): done(ok, err, unsure)
  local function compose(title, ready, deliver)
    local box
    box = ui.compose(build(target.new), { title = title, ready = ready }, function(edited)
      box.sending = true
      box.set_status("sending…", "ReviewrDim", true)
      deliver(edited, function(ok, err, unsure)
        box.sending = false
        target.unsure = not ok and unsure or nil
        if ok then
          if box.is_open() then box.close() end
          return on_sent(title)
        end
        local status = (unsure and "may have arrived, check the thread: " or "not sent: ") .. first_line(err)
        if not box.is_open() then return vim.notify("reviewr: " .. status, vim.log.levels.ERROR) end
        box.set_status(status, "ReviewrFail", unsure)
      end)
    end)
    current_box = box
    return box
  end
  -- What to warn about before anything else, or nil.
  local function doubt()
    if target.unsure then return "the last one may have arrived: check the thread first" end
    if target.new and next(target.known.failed) then
      return "no full answer from " .. machines(target.known.failed) .. ": it may have a thread for this"
    end
  end

  if not target.new then
    local thread = target.thread
    local label = thread.title .. " · " .. t3.host_label(target.host)
    local box = compose(label, false, function(edited, done)
      t3.send(target.host, thread.id, edited, done)
    end)
    box.set_status("checking the thread…", "ReviewrDim", true)
    return t3.show(target.host, thread.id, function(now, err)
      if box.sending then return end
      if doubt() then return box.set_status(doubt(), "ReviewrFail") end
      if not now then return box.set_status("could not check the thread: " .. first_line(err), "ReviewrFail") end
      if now.waiting then return box.set_status("it asked you something: this would be the answer", "ReviewrFail") end
      box.set_status(AT_REST[now.status] and "idle: starts at once" or "working: this is its next turn")
    end)
  end

  local function start_in(project)
    if not project then return end
    local where = project.title .. " · " .. t3.host_label(project.host)
    local box = compose("New thread · " .. where, true, function(edited, done)
      t3.start(project, { title = "Review PR #" .. pr.number, base = pr.base }, edited, function(id, err, unsure)
        if id then
          target.new, target.host = nil, project.host
          target.thread = { id = id, title = "Review PR #" .. pr.number }
        end
        done(id ~= nil, err, unsure)
      end)
    end)
    if doubt() then box.set_status(doubt(), "ReviewrFail") end
  end
  local projects = M.projects_for(target.known.by_host, pr.slug)
  if #projects == 0 then
    vim.notify("reviewr: no T3 project for " .. pr.slug .. "; S sends to an agent, y copies", vim.log.levels.WARN)
  elseif #projects == 1 then
    start_in(projects[1])
  else
    ui.pick(projects, { prompt = ui.title("user", "Start a thread in"), format_item = function(p)
      return p.title .. " · " .. t3.host_label(p.host)
    end }, start_in)
  end
end

return M
