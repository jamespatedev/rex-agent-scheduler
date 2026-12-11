-- rex-agent-scheduler: scheduled coding agents in Rex. Add two lines to init.lua:
--
--   package.path = os.getenv("HOME") .. "/github/rex-agent-scheduler/?.lua;" .. package.path
--   require("rex_agent_scheduler").setup{}
--
-- setup{} defines the actions below and starts the scheduler (scheduler.lua) in the background. Options, all
-- optional: agents_dir (default ~/.config/rex/agents), state_dir (default ~/.local/state/rex-agent-scheduler),
-- session (default "scheduled-agents"), server (this server's address, when it isn't rex's default), start (false:
-- define the actions only).
--
-- Actions (command palette, keys, or `rex do NAME key=value`):
--   agents            Scheduled Agents…: pick an agent, then run now, pause/resume, history, edit, show its tab.
--                     From the CLI (no app to ask) it returns the same overview as agents_list.
--   agents_list       Every agent: schedule, next run, state, last result.
--   agents_run_now    name=...  Start a run now.
--   agents_pause      name=...  Stop scheduled runs until resumed.
--   agents_resume     name=...  Resume; slots passed while paused are not caught up.
--   agents_history    name=... [limit=N]  Past runs, newest first; in the app, pick one to read its final screen.
--   agents_edit       name=...  Open the agent's file in $EDITOR in a new tab.
--   agents_show       name=...  Show the agent's latest tab in the app.

local config = require("rex_agent_scheduler.config")
local cron = require("rex_agent_scheduler.cron")
local runner = require("rex_agent_scheduler.runner")
local store = require("rex_agent_scheduler.store")

local M = {}

local CATEGORY = "Scheduled Agents"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"

local function ago(t, now)
  if not t then return "" end
  local d = now - t
  if d < 90 then return "just now" end
  if d < 5400 then return string.format("%dm ago", math.floor(d / 60 + 0.5)) end
  if d < 129600 then return string.format("%dh ago", math.floor(d / 3600 + 0.5)) end
  return string.format("%dd ago", math.floor(d / 86400 + 0.5))
end

local when = cron.format

-- The state of one agent, for the list and the picker.
local function summary(cfg, a, now)
  local st = store.agent(cfg.state_dir, a.name)
  local hist = st.history()
  local last = hist[#hist]
  local cur = st.current()
  local running = nil
  if cur then
    local result = store.parse_kv(store.read(st.run_dir(cur) .. "/result"))
    if result.status then
      -- Finished; the scheduler adds it to the history on its next tick.
      last = { run_id = cur, status = result.status, ended_at = tonumber(result.ended_at), message = result.message,
        exit_code = tonumber(result.exit_code) }
    else
      running = { run_id = cur, started_at = store.run_time(cur) }
    end
  end
  local paused = st.paused()
  local nxt = not paused and cron.next(a.cron, math.max(now, st.last() or now)) or nil
  return {
    name = a.name,
    schedule = a.schedule,
    agent = a.agent,
    dir = a.dir,
    description = a.description,
    paused = paused,
    next_run = nxt,
    next_run_text = paused and "paused" or (when(nxt) or "never"),
    running = running,
    last = last and {
      run_id = last.run_id, status = last.status, ended_at = last.ended_at, duration = last.duration,
      exit_code = last.exit_code, message = last.message,
    } or nil,
    path = a.path,
  }
end

local function overview(cfg)
  local now = os.time()
  local agents, _, errors = config.load_agents(cfg)
  local out = {}
  for _, a in ipairs(agents) do out[#out + 1] = summary(cfg, a, now) end
  return { agents = out, errors = errors, agents_dir = cfg.agents_dir, state_dir = cfg.state_dir }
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
  store.agent(cfg.state_dir, a.name).pause(os.time())
  return { name = a.name, paused = true }
end

local function resume(cfg, name)
  local a = get_agent(cfg, name)
  local st = store.agent(cfg.state_dir, a.name)
  local now = os.time()
  st.resume()
  st.set_last(now) -- don't catch up the slots that passed while paused
  return { name = a.name, paused = false, next_run = when(cron.next(a.cron, now)) }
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
  local runs = history(cfg, name, 30)
  if #runs == 0 then error(name .. " has no runs yet", 0) end
  local items = {}
  for i, e in ipairs(runs) do
    items[#items + 1] = {
      id = tostring(i),
      title = string.format("%s · %s · %s", when(e.started_at) or "?", e.status or "?",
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
function M.start(cfg)
  local argv = { cfg.starter, "agents_dir=" .. cfg.agents_dir, "state_dir=" .. cfg.state_dir,
    "session=" .. cfg.session_label }
  if cfg.server then argv[#argv + 1] = "server=" .. cfg.server end
  return rex.exec(argv, { timeout = 10 })
end

function M.setup(opts)
  opts = opts or {}
  local repo = opts.repo or config.repo_dir()
  local cfg = config.build(opts, repo)
  M.cfg = cfg
  define_actions(cfg)
  if opts.start ~= false then M.start(cfg) end
  return cfg
end

return M
