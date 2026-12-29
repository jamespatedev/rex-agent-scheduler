-- rex-agent-scheduler: scheduled coding agents in Rex. Add two lines to init.lua:
--
--   package.path = os.getenv("HOME") .. "/github/rex-agent-scheduler/?.lua;" .. package.path
--   require("rex_agent_scheduler").setup{}
--
-- setup{} defines the actions below and starts the scheduler (scheduler.lua) in the background. Options, all
-- optional: agents_dir (default ~/.config/rex/agents), state_dir (default ~/.local/state/rex-agent-scheduler),
-- session (default "scheduled-agents"), server (this server's address, when it isn't rex's default), max_parallel (at
-- most this many runs at once), panel (false: don't open the status panel when the scheduler starts; "shell": use the
-- shell panel even when the plugin is built), start (false: define the actions only).
--
-- The status panel is a Rex block type when bin/rex-agents-plugin is built (`go build -o bin/rex-agents-plugin
-- ./cmd/rex-agents-plugin`): setup{} declares it with rex.plugin{}. Without it, the panel is bin/rex-agents-panel in
-- a terminal.
--
-- Actions (command palette, keys, or `rex do NAME key=value`):
--   agents            Scheduled Agents…: pick an agent, then run now, pause/resume, history, edit, show its tab.
--                     From the CLI (no app to ask) it returns the same overview as agents_list.
--   agents_panel      Open the status panel (a live tab: every agent's state, keys to act), or switch to it.
--   agents_list       Every agent: schedule, next run, state, last result.
--   agents_run_now    name=...  Start a run now.
--   agents_pause      name=...  Stop scheduled runs until resumed.
--   agents_resume     name=...  Resume; slots passed while paused are not caught up.
--   agents_next       name=... [count=N]  The next N scheduled runs (default 5), to check a schedule.
--   agents_history    name=... [limit=N]  Past runs, newest first; in the app, pick one to read its final screen.
--   agents_edit       name=...  Open the agent's file in $EDITOR in a new tab.
--   agents_show       name=...  Show the agent's latest tab in the app.

local config = require("rex_agent_scheduler.config")
local cron = require("rex_agent_scheduler.cron")
local runner = require("rex_agent_scheduler.runner")
local status = require("rex_agent_scheduler.status")
local store = require("rex_agent_scheduler.store")

local M = {}

local CATEGORY = "Scheduled Agents"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"

local ago = status.ago

-- A time as text, in the agent's time zone (its tz:, else the server's).
local function when(t, a)
  return cron.format(t, a and a.clock)
end

local function summary(cfg, a, now) return status.summary(cfg, a, now) end

local function overview(cfg)
  return status.overview(cfg, os.time())
end

local function get_agent(cfg, name)
  if not name or name == "" then error("name is required", 0) end
  local _, by_name, errors = config.load_agents(cfg)
  local a = by_name[name]
  if a then return a end
  for _, e in ipairs(errors) do
    if e:find("/" .. name .. ".md", 1, true) then error(e, 0) end
  end
  error(string.format("no agent %q in %s", name, cfg.agents_dir), 0)
end

local function run_now(cfg, name)
  local a = get_agent(cfg, name)
  local id, info = runner.start(cfg, a, "manual", nil)
  if not id then error(info, 0) end
  return { name = a.name, run_id = id, session_id = info.session_id, window_id = info.window_id,
    block_id = info.block_id }
end

local function pause(cfg, name)
  local a = get_agent(cfg, name)
  local st = store.agent(cfg.state_dir, a.name)
  st.pause(os.time())
  st.set_retry(nil) -- a paused agent doesn't retry either
  return { name = a.name, paused = true }
end

local function resume(cfg, name)
  local a = get_agent(cfg, name)
  local st = store.agent(cfg.state_dir, a.name)
  local now = os.time()
  st.resume()
  st.set_last(now) -- don't catch up the slots that passed while paused
  return { name = a.name, paused = false, next_run = when(cron.next(a.cron, now, a.clock), a) }
end

-- The next `count` scheduled runs (whether or not the agent is paused), to check a schedule.
local function upcoming(cfg, name, count)
  local a = get_agent(cfg, name)
  count = math.max(1, math.min(tonumber(count) or 5, 100))
  local out = {}
  for _, t in ipairs(cron.upcoming(a.cron, os.time(), count, a.clock)) do
    out[#out + 1] = { at = t, text = when(t, a) }
  end
  return { name = a.name, schedule = a.schedule, tz = a.tz, paused = store.agent(cfg.state_dir, a.name).paused(),
    runs = out }
end

local function history(cfg, name, limit)
  local a = get_agent(cfg, name)
  local hist = store.agent(cfg.state_dir, a.name).history()
  local out = {}
  for i = #hist, 1, -1 do
    out[#out + 1] = hist[i]
    if limit and #out >= limit then break end
  end
  return out
end

-- Opens a tab in the session the action was run from.
local function open_tab(ctx, label, command, cwd)
  if not ctx.session_id then error("no session to open a tab in: run this from the Rex app, or pass -s", 0) end
  local w, err = rex.call("session.new_window", {
    session_id = ctx.session_id,
    window_label = label,
    layout = { block = { flavor = SHELL_FLAVOR, options = { command = command, interactive = true, cwd = cwd } } },
  })
  if not w then error(err, 0) end
  return w
end

local function edit(cfg, ctx, name)
  local a = get_agent(cfg, name)
  local w = open_tab(ctx, "edit " .. a.name, { "sh", "-c", 'exec ${VISUAL:-${EDITOR:-vi}} "$1"', "sh", a.path },
    cfg.agents_dir)
  return { name = a.name, path = a.path, window_id = w.window_id }
end

local function show_screen(cfg, ctx, entry)
  local screen = entry.screen or (entry.run_dir and (entry.run_dir .. "/screen.txt"))
  if not screen or not store.exists(screen) then
    error(string.format("run %s has no saved screen", tostring(entry.run_id)), 0)
  end
  return open_tab(ctx, entry.name .. " " .. (entry.run_id or ""),
    { "sh", "-c", 'exec ${PAGER:-less} +G "$1"', "sh", screen }, nil)
end

-- Shows the agent's latest tab in the app that ran the action.
local function show(cfg, name)
  local a = get_agent(cfg, name)
  local st = store.agent(cfg.state_dir, a.name)
  local info
  local cur = st.current()
  if cur then
    local raw = store.read(st.run_dir(cur) .. "/run.json")
    info = raw and rex.json.decode(raw)
  end
  if not info then
    local hist = st.history()
    for i = #hist, 1, -1 do
      if hist[i].window_id then info = hist[i]; break end
    end
  end
  if not info or not info.window_id then error(a.name .. " has no run tab yet", 0) end
  local ws = runner.windows(info.session_id) or {}
  local found = false
  for _, w in ipairs(ws) do if w.window_id == info.window_id then found = true end end
  if not found then error(a.name .. "'s last tab has been closed", 0) end
  rex.client.queue("session.select", { session_id = info.session_id, window_id = info.window_id })
  return { session_id = info.session_id, window_id = info.window_id }
end

-- Opens the status panel (or finds it) and switches the app to it.
local function open_panel(cfg, ctx)
  local session, window, opened = runner.open_panel(cfg)
  if not session then error(window, 0) end
  -- From the app's keys or palette (not the CLI, which has no client to switch), switch to it.
  if ctx.origin == "key" or ctx.origin == "palette" then
    rex.client.queue("session.select", { session_id = session, window_id = window })
  end
  return { session_id = session, window_id = window, opened = opened }
end

local STATUS_ICON = { done = "star", failed = "gear", timeout = "clock", interrupted = "gear", skipped = "clock" }

local function agent_items(cfg)
  local ov = overview(cfg)
  local now = os.time()
  local items = {}
  for _, s in ipairs(ov.agents) do
    local state
    if s.running then
      state = "running " .. ago(s.running.started_at, now)
    elseif s.last then
      state = s.last.status .. " " .. ago(s.last.ended_at, now)
    else
      state = "no runs yet"
    end
    items[#items + 1] = {
      id = s.name,
      title = s.name,
      subtitle = string.format("%s · next: %s", s.schedule, s.next_run_text),
      detail = s.paused and ("paused · " .. state) or state,
      icon = "clock",
    }
  end
  for i, e in ipairs(ov.errors) do
    items[#items + 1] = { id = "error:" .. i, title = "Error in an agent file", subtitle = e, icon = "document" }
  end
  return items, ov
end

local function history_picker(cfg, ctx, name)
  local a = get_agent(cfg, name)
  local runs = history(cfg, name, 30)
  if #runs == 0 then error(name .. " has no runs yet", 0) end
  local items = {}
  for i, e in ipairs(runs) do
    items[#items + 1] = {
      id = tostring(i),
      title = string.format("%s · %s · %s", when(e.started_at, a) or "?", e.status or "?",
        runner.fmt_duration(e.duration)),
      subtitle = e.message,
      detail = e.trigger,
      icon = STATUS_ICON[e.status] or "clock",
    }
  end
  local pick = rex.ui.pick { title = name .. ": history", placeholder = "Pick a run to read its final screen",
    items = items }
  if not pick then return end
  show_screen(cfg, ctx, runs[tonumber(pick)])
end

local function agent_menu(cfg, ctx, name)
  local s = summary(cfg, get_agent(cfg, name), os.time())
  local items = {
    { id = "run", title = "Run now", icon = "terminal",
      subtitle = s.running and "A run is in progress" or ("Next scheduled run: " .. s.next_run_text) },
    s.paused and { id = "resume", title = "Resume", icon = "clock", subtitle = "Scheduled runs start again" }
      or { id = "pause", title = "Pause", icon = "clock", subtitle = "No scheduled runs until resumed" },
    { id = "history", title = "History", icon = "document", subtitle = "Past runs and their final screens" },
    { id = "show", title = "Show tab", icon = "terminal", subtitle = "The latest run's tab" },
    { id = "edit", title = "Edit", icon = "code", subtitle = s.path },
  }
  local pick = rex.ui.pick { title = name, items = items }
  if pick == "run" then
    run_now(cfg, name)
  elseif pick == "pause" then
    pause(cfg, name)
  elseif pick == "resume" then
    resume(cfg, name)
  elseif pick == "history" then
    history_picker(cfg, ctx, name)
  elseif pick == "show" then
    show(cfg, name)
  elseif pick == "edit" then
    edit(cfg, ctx, name)
  end
end

local function define_actions(cfg)
  rex.action {
    name = "agents",
    title = "Scheduled Agents…",
    category = CATEGORY,
    description = "Pick a scheduled agent to run now, pause or resume, read its history, or edit",
    keywords = "schedule cron agent claude run pause resume history",
    args = { name = "string?" },
    run = function(ctx, args)
      local name = args.name
      if not name then
        local items, ov = agent_items(cfg)
        if #items == 0 then error("no agents in " .. cfg.agents_dir, 0) end
        local pick, why = rex.ui.pick { title = "Scheduled agents", placeholder = "Pick an agent", items = items }
        if not pick then
          if why == "no_client" or why == "unsupported" or why == "failed" then return ov end
          return
        end
        if pick:sub(1, 6) == "error:" then return end
        name = pick
      end
      agent_menu(cfg, ctx, name)
    end,
  }
  rex.action {
    name = "agents_panel", title = "Scheduled Agents: Status Panel", category = CATEGORY,
    description = "Open the status panel: every agent's next run, state and last result, with keys to act on them",
    keywords = "schedule cron agent status dashboard panel",
    run = function(ctx) return open_panel(cfg, ctx) end,
  }
  rex.action {
    name = "agents_list", title = "Scheduled Agents: List", category = CATEGORY,
    run = function() return overview(cfg) end,
  }
  rex.action {
    name = "agents_run_now", title = "Scheduled Agents: Run Now…", category = CATEGORY, args = { name = "string" },
    run = function(_, args) return run_now(cfg, args.name) end,
  }
  rex.action {
    name = "agents_pause", title = "Scheduled Agents: Pause…", category = CATEGORY, args = { name = "string" },
    run = function(_, args) return pause(cfg, args.name) end,
  }
  rex.action {
    name = "agents_resume", title = "Scheduled Agents: Resume…", category = CATEGORY, args = { name = "string" },
    run = function(_, args) return resume(cfg, args.name) end,
  }
  rex.action {
    name = "agents_next", title = "Scheduled Agents: Upcoming Runs…", category = CATEGORY,
    args = { name = "string", count = "integer?" },
    run = function(_, args) return upcoming(cfg, args.name, args.count) end,
  }
  rex.action {
    name = "agents_history", title = "Scheduled Agents: History…", category = CATEGORY,
    args = { name = "string", limit = "integer?" },
    run = function(_, args) return history(cfg, args.name, args.limit) end,
  }
  rex.action {
    name = "agents_edit", title = "Scheduled Agents: Edit…", category = CATEGORY, args = { name = "string" },
    run = function(ctx, args) return edit(cfg, ctx, args.name) end,
  }
  rex.action {
    name = "agents_show", title = "Scheduled Agents: Show Tab…", category = CATEGORY, args = { name = "string" },
    run = function(_, args) return show(cfg, args.name) end,
  }
end

-- Starts the scheduler in the background (it keeps one copy per state dir, so calling this again is harmless).
-- Writes a line to the server's stderr: the server log (`rex server logs`, or the journal under systemd).
local function report(msg)
  io.stderr:write("rex-agent-scheduler: ", msg, "\n")
end

-- Starts the scheduler (detached; it exits at once if another copy holds the lock). Returns true, or nil and an error.
function M.start(cfg)
  local argv = { cfg.starter, "agents_dir=" .. cfg.agents_dir, "state_dir=" .. cfg.state_dir,
    "session=" .. cfg.session_label }
  if cfg.server then argv[#argv + 1] = "server=" .. cfg.server end
  if cfg.max_parallel > 0 then argv[#argv + 1] = "max_parallel=" .. cfg.max_parallel end
  if not cfg.panel then argv[#argv + 1] = "panel=false" end
  argv[#argv + 1] = "panel_kind=" .. cfg.panel_kind
  local r, err = rex.exec(argv, { timeout = 10 })
  if not r then return nil, tostring(err) end
  if not r.ok then
    return nil, string.format("%s failed (exit %s): %s", cfg.starter, tostring(r.code), (r.stderr or ""):gsub("%s+$", ""))
  end
  return true
end

-- Declares the status panel's block plugin (bin/rex-agents-plugin), once it's built, and settles cfg.panel_kind:
-- "plugin", or "shell" (bin/rex-agents-panel in a terminal) when it isn't built, Rex has no rex.plugin, or setup{
-- panel = "shell" } asked for it.
local function declare_plugin(cfg)
  if cfg.panel_kind == "shell" then return end
  if not rex.plugin or not store.sh('[ -x "$1" ]', cfg.plugin) then
    cfg.panel_kind = "shell"
    return
  end
  local settings = { repo = cfg.repo, agents_dir = cfg.agents_dir, state_dir = cfg.state_dir,
    session = cfg.session_label }
  if cfg.server then settings.server = cfg.server end
  local ok, err = pcall(rex.plugin, { name = runner.PLUGIN_NAME, command = { cfg.plugin }, settings = settings })
  if ok then
    cfg.panel_kind = "plugin"
  else
    report("couldn't declare the status panel's plugin, so it's the shell panel: " .. tostring(err))
    cfg.panel_kind = "shell"
  end
end

-- Defines the actions and starts the scheduler. A failure is reported on the server's stderr (the server log) and
-- raised, so init.lua can catch it with pcall and carry on.
function M.setup(opts)
  opts = opts or {}
  local ok, cfg_or_err = pcall(function()
    local repo = opts.repo or config.repo_dir()
    local cfg = config.build(opts, repo)
    M.cfg = cfg
    declare_plugin(cfg)
    define_actions(cfg)
    return cfg
  end)
  if not ok then
    report("setup failed: " .. tostring(cfg_or_err))
    error(cfg_or_err, 0)
  end
  local cfg = cfg_or_err
  if opts.start ~= false then
    local started, err = M.start(cfg)
    if not started then
      report("couldn't start the scheduler: " .. err)
      error("rex-agent-scheduler: couldn't start the scheduler: " .. err, 0)
    end
  end
  return cfg
end

return M
