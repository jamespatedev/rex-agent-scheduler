-- Starting runs and folding finished ones into history. Shared by the scheduler (`rex do scheduler.lua`) and the
-- actions in init.lua.
--
-- A run is a tab (window) named after the agent in the scheduled-agents session. Its terminal runs
-- bin/rex-agent-run, which reports Program Status, runs the agent, writes the result and final screen to the run's
-- folder, and then leaves a shell in the tab. The scheduler folds the result into runs.jsonl on its next tick.

local cron = require("rex_agent_scheduler.cron")
local store = require("rex_agent_scheduler.store")

local M = {}

local SHELL_FLAVOR = "com.superlogical.terminal.shell"

math.randomseed(os.time() + math.floor((os.clock() * 1e6) % 1e6))

local function log(cfg, msg)
  if cfg.log then cfg.log(msg) end
end

-- Finds the session with this label, or nil.
local function find_session(label)
  local list, err = rex.call("session.list", {})
  if not list then return nil, err end
  for _, s in ipairs(list.sessions or {}) do
    if s.label == label then return s.session_id end
  end
  return nil
end
M.find_session = find_session

-- Attaches this connection to the session (a script's connection must be attached before it can open windows in
-- it) and returns its windows: a list of {window_id, label, flavor} (flavor: its first block's).
local function windows(session_id)
  local a, err = rex.call("session.attach", { session_id = session_id })
  if not a then return nil, err end
  local out = {}
  for _, w in ipairs((a.view or {}).windows or {}) do
    local layer = (w.layers or {})[1] or {}
    local b = (layer.blocks or {})[1] or {}
    out[#out + 1] = { window_id = w.window_id, label = w.label, flavor = b.flavor }
  end
  return out
end
M.windows = windows

-- The status panel's tab. Agent names start with a letter or digit, so no agent's tab can have this label. The
-- plugin panel adds its health after a space ("≡ Agents ✗"; see panel_label).
M.PANEL_LABEL = "≡ Agents"

-- Whether a tab's label is the panel's, with or without its health.
function M.is_panel_label(label)
  return label == M.PANEL_LABEL or (label or ""):sub(1, #M.PANEL_LABEL + 1) == M.PANEL_LABEL .. " "
end

-- The plugin panel's label for the combined health: Rex keeps no Program Status for plugin blocks, so the label
-- carries it instead.
function M.panel_label(state)
  if state == "error" then return M.PANEL_LABEL .. " ✗" end
  if state == "working" then return M.PANEL_LABEL .. " …" end
  return M.PANEL_LABEL
end

-- The panel's tab in the scheduled-agents session: session_id, window_id, and its kind ("plugin" or "shell"); nil
-- for what isn't there.
function M.find_panel(cfg)
  local session = find_session(cfg.session_label)
  if not session then return nil end
  local ws = windows(session) or {}
  for _, w in ipairs(ws) do
    if M.is_panel_label(w.label) then return session, w.window_id, w.flavor == M.PANEL_FLAVOR and "plugin" or "shell" end
  end
  return session, nil
end

-- The panel as a block plugin (bin/rex-agents-plugin, which setup{} declares once it's built): its name in
-- rex.plugin{}, and the block type it offers.
M.PLUGIN_NAME = "rex-agent-scheduler"
M.PANEL_CREATOR = "com.github.jamespatedev.agents"
M.PANEL_FLAVOR = M.PANEL_CREATOR .. ".panel"

-- Whether Rex offers the plugin's panel now: "ok", "starting" (declared, not running yet), or nil.
function M.plugin_state()
  local r = rex.call("block_creator.list", {})
  for _, c in ipairs(r and r.creators or {}) do
    if c.name == M.PANEL_CREATOR then
      if not c.availability then return "ok" end
      return c.availability.state == "starting" and "starting" or nil
    end
  end
  return nil
end

-- The block to show the panel in: the plugin's when Rex offers it (waiting up to wait seconds for it to start, when
-- setup{} declared it), else a terminal running bin/rex-agents-panel.
function M.panel_layout(cfg, wait)
  if cfg.panel_kind ~= "shell" then
    local state = M.plugin_state()
    -- Right after the server starts, the plugin may not have said hello yet.
    local tries = cfg.panel_kind == "plugin" and (wait or 0) or 0
    while state ~= "ok" and tries > 0 do
      rex.exec({ "sleep", "1" })
      tries = tries - 1
      state = M.plugin_state()
    end
    if state == "ok" then return { block = { flavor = M.PANEL_FLAVOR } }, "plugin" end
  end
  local argv = { cfg.repo .. "/bin/rex-agents-panel", "agents_dir=" .. cfg.agents_dir, "state_dir=" .. cfg.state_dir,
    "session=" .. cfg.session_label }
  local env = {}
  if cfg.server and cfg.server ~= "" then env.REX_SERVER = cfg.server end
  return { block = { flavor = SHELL_FLAVOR, options = { command = argv, env = env } } }, "shell"
end

-- Opens the status panel as the first tab of the scheduled-agents session, unless it's already open. Returns
-- session_id, window_id, and whether it opened a new one; or nil and an error. wait: seconds to wait for the
-- plugin to start (see panel_layout).
--
-- A panel of the other kind is replaced: the shell panel once the plugin is built, and the plugin's after it's gone
-- (its block would only say that it's unavailable).
function M.open_panel(cfg, wait)
  local session, window, kind = M.find_panel(cfg)
  local layout, want = M.panel_layout(cfg, wait)
  if window and kind == want then return session, window, false end
  -- A plugin panel whose plugin is (re)starting comes back by itself.
  if window and kind == "plugin" and cfg.panel_kind ~= "shell" and M.plugin_state() == "starting" then
    return session, window, false
  end
  if session then
    local ws = windows(session) or {}
    local w, err = rex.call("session.new_window", {
      session_id = session, window_label = M.PANEL_LABEL, focus = false, layout = layout,
    })
    if not w then return nil, "opening the status panel: " .. tostring(err) end
    if ws[1] then
      rex.call("session.move_window", { session_id = session, window_id = w.window_id,
        before_window_id = ws[1].window_id })
    end
    if window then rex.call("block.close", { session_id = session, window_id = window }) end
    return session, w.window_id, true
  end
  local s, err = rex.call("session.create", {
    label = cfg.session_label, initial_windows = { { window_label = M.PANEL_LABEL, layout = layout } },
  })
  if not s then return nil, "creating the " .. cfg.session_label .. " session: " .. tostring(err) end
  local w = s.initial_windows and s.initial_windows[1] or {}
  return s.session_id, w.window_id, true
end

local function env_file(vars)
  local lines = {}
  for _, kv in ipairs(vars) do
    lines[#lines + 1] = kv[1] .. "=" .. store.shq(kv[2] == nil and "" or kv[2])
  end
  return table.concat(lines, "\n") .. "\n"
end

-- Starts a run of `agent`. trigger: "schedule", "missed", "retry" or "manual". scheduled_for: the slot it is for (or
-- nil). attempt: 1 for a first try, 2 for the first retry, ... cfg: { state_dir, session_label, server, wrapper, log }.
-- Returns the run id, or nil and an error.
function M.start(cfg, agent, trigger, scheduled_for, attempt)
  local st = store.agent(cfg.state_dir, agent.name)
  local now = os.time()
  local cur = st.current()
  if cur then
    return nil, string.format("%s: run %s is still in progress", agent.name, cur)
  end
  st.ensure()
  local id = store.new_run_id(now)
  local run_dir = st.run_dir(id)
  local ok, err = store.mkdir(run_dir)
  if not ok then return nil, err end
  store.write(run_dir .. "/prompt.md", agent.prompt .. "\n")
  store.write(run_dir .. "/run.vars", env_file {
    { "NAME", agent.name },
    { "RUN_ID", id },
    { "AGENT", agent.agent },
    { "PRESET", agent.preset },
    { "TIMEOUT", agent.timeout },
    { "IDLE", agent.idle },
    { "PROMPT_FILE", run_dir .. "/prompt.md" },
    { "STARTED_AT", now },
    { "KEEP_SCREEN", agent.keep_screen == false and "false" or "true" },
    { "PRECHECK", agent.precheck or "" },
  })

  -- One tab per agent: close the previous run's tab (by id, and any tab with the agent's name, which also catches
  -- one renamed by Claude to "<name> <date>").
  local session = find_session(cfg.session_label)
  local prev = nil
  local hist = st.history()
  if #hist > 0 then prev = hist[#hist] end
  if session then
    local ws, werr = windows(session)
    if not ws then return nil, "attaching to the " .. cfg.session_label .. " session: " .. tostring(werr) end
    for _, w in ipairs(ws) do
      local label = w.label or ""
      if (prev and w.window_id == prev.window_id) or label == agent.name
          or label:sub(1, #agent.name + 1) == agent.name .. " " then
        rex.call("session.close_window", { session_id = session, window_id = w.window_id })
      end
    end
  end

  local env = { REX_AGENT_RUN_DIR = run_dir }
  if cfg.server and cfg.server ~= "" then env.REX_SERVER = cfg.server end
  if agent.tz then env.TZ = agent.tz end -- the agent sees its own time zone (dates in its output, its tab name)
  local layout = {
    block = {
      flavor = SHELL_FLAVOR,
      options = {
        command = { cfg.wrapper, run_dir },
        interactive = true,
        cwd = agent.dir,
        env = env,
      },
    },
  }
  local window_id, block_id
  if session then
    local w, werr = rex.call("session.new_window", {
      session_id = session, window_label = agent.name, focus = false, layout = layout,
    })
    if not w then return nil, "opening the run's tab: " .. tostring(werr) end
    window_id, block_id = w.window_id, w.block_ids and w.block_ids[1]
  else
    local s, serr = rex.call("session.create", {
      label = cfg.session_label,
      initial_windows = { { window_label = agent.name, layout = layout } },
    })
    if not s then return nil, "creating the " .. cfg.session_label .. " session: " .. tostring(serr) end
    session = s.session_id
    local w = s.initial_windows and s.initial_windows[1] or {}
    window_id, block_id = w.window_id, w.block_ids and w.block_ids[1]
  end

  local info = {
    run_id = id, name = agent.name, trigger = trigger, scheduled_for = scheduled_for, started_at = now,
    attempt = attempt or 1,
    agent = agent.agent, dir = agent.dir, session_id = session, window_id = window_id, block_id = block_id,
  }
  store.write(run_dir .. "/run.json", assert(rex.json.encode(info)) .. "\n")
  st.set_current(id)
  log(cfg, string.format("%s: started run %s (%s) in %s", agent.name, id, trigger, tostring(block_id)))
  return id, info
end

local function pid_alive(pid)
  if not pid then return false end
  local r = rex.exec({ "kill", "-0", tostring(pid) })
  return r ~= nil and r.ok
end

local function fmt_duration(s)
  if not s then return "?" end
  if s < 60 then return string.format("%ds", s) end
  if s < 3600 then return string.format("%dm", math.floor(s / 60 + 0.5)) end
  return string.format("%dh%02dm", math.floor(s / 3600), math.floor((s % 3600) / 60))
end
M.fmt_duration = fmt_duration

local FAILED = { failed = true, timeout = true, interrupted = true }

local function notify(cfg, agent, entry)
  if not agent or not agent.notify_command or agent.notify == "never" then return end
  local failed = FAILED[entry.status] == true
  if agent.notify == "failure" and not failed then return end
  local title = string.format("%s: %s", agent.name, entry.status)
  local body = entry.message or ""
  local h, err = rex.exec.start({ "sh", "-c", 'exec "$1" "$2" "$3"', "sh", agent.notify_command, title, body }, {
    detach = true, stdout = false, stderr = false,
    env = { REX_AGENT_NAME = agent.name, REX_AGENT_STATUS = entry.status, REX_AGENT_RUN_DIR = entry.run_dir,
      REX_AGENT_EXIT_CODE = entry.exit_code and tostring(entry.exit_code) or false },
  })
  if not h then log(cfg, agent.name .. ": notify_command failed to start: " .. tostring(err)) end
end

-- If the current run of `name` has finished (or died), adds it to history and clears it. `agent` (the parsed file)
-- is optional; it is needed for notify_command. Returns the history entry when one was added.
function M.fold(cfg, name, agent, now)
  now = now or os.time()
  local st = store.agent(cfg.state_dir, name)
  local id = st.current()
  if not id then return nil end
  local run_dir = st.run_dir(id)
  local info = {}
  local raw = store.read(run_dir .. "/run.json")
  if raw then info = rex.json.decode(raw) or {} end
  local result = store.parse_kv(store.read(run_dir .. "/result"))
  if not result.status then
    -- No result yet. The run is lost if its wrapper died (server restart, tab closed) or it never started.
    local pid = tonumber(store.trim(store.read(run_dir .. "/pid") or ""))
    local started = tonumber(info.started_at) or store.run_time(id) or now
    if pid and pid_alive(pid) then return nil end
    if not pid and now - started < 120 then return nil end -- still starting
    result = {
      status = "interrupted",
      message = pid and "the run's tab closed or the server restarted before it finished"
        or "the run's wrapper never started",
      ended_at = tostring(now),
    }
  end
  local ended = tonumber(result.ended_at) or now
  local started = tonumber(info.started_at) or store.run_time(id) or ended
  local entry = {
    run_id = id,
    name = name,
    trigger = info.trigger,
    scheduled_for = info.scheduled_for,
    started_at = started,
    ended_at = ended,
    duration = ended - started,
    status = result.status,
    exit_code = tonumber(result.exit_code),
    message = result.message,
    reason = result.reason ~= "" and result.reason or nil,
    agent_session = result.agent_session ~= "" and result.agent_session or nil,
    run_dir = run_dir,
    screen = store.exists(run_dir .. "/screen.txt") and (run_dir .. "/screen.txt") or nil,
    session_id = info.session_id,
    window_id = info.window_id,
    block_id = info.block_id,
    attempt = tonumber(info.attempt) or 1,
  }
  -- A failed or timed-out scheduled run is tried again after retry_delay, up to `retries` times. (Not a manual run:
  -- whoever started it is watching.)
  local retry = agent and (entry.status == "failed" or entry.status == "timeout") and info.trigger ~= "manual"
    and entry.attempt <= (agent.retries or 0)
  if retry then
    entry.retry_at = now + (agent.retry_delay or 600)
    st.set_retry { at = entry.retry_at, attempt = entry.attempt + 1, scheduled_for = info.scheduled_for,
      trigger = info.trigger }
  end
  st.append(entry)
  st.set_current(nil)
  st.prune(now)
  log(cfg, string.format("%s: run %s %s after %s%s%s", name, id, entry.status, fmt_duration(entry.duration),
    entry.message and entry.message ~= "" and (": " .. entry.message) or "",
    retry and string.format("; retry %d of %d in %s", entry.attempt, agent.retries,
      fmt_duration(agent.retry_delay or 600)) or ""))
  if not retry then notify(cfg, agent, entry) end -- tell once, when there's no retry left
  return entry
end

-- Ends the current run of `agent` early (overlap: replace): records it as "replaced" with `why`, closes its tab (which
-- stops the agent) and adds it to the history. Returns the history entry, or nil when there was no current run.
function M.stop(cfg, agent, why, now)
  now = now or os.time()
  local st = store.agent(cfg.state_dir, agent.name)
  local id = st.current()
  if not id then return nil end
  local run_dir = st.run_dir(id)
  -- The wrapper writes its result under the same lock, so only one of us does.
  if store.sh('mkdir "$1" 2>/dev/null', run_dir .. "/result.lock") then
    store.write(run_dir .. "/result", string.format("status=replaced\nexit_code=\nended_at=%d\nmessage=%s\n", now,
      (why:gsub("[\r\n\t]", " "))))
  end
  local raw = store.read(run_dir .. "/run.json")
  local info = raw and rex.json.decode(raw) or {}
  if info.session_id and info.window_id then
    rex.call("session.close_window", { session_id = info.session_id, window_id = info.window_id })
  end
  return M.fold(cfg, agent.name, agent, now)
end

-- Records a slot that was not run: reason "missed" (missed: skip, or older than missed_within) or "overlap" (the
-- previous run still going).
function M.record_skip(cfg, agent, scheduled_for, why, now, reason)
  local st = store.agent(cfg.state_dir, agent.name)
  local entry = {
    run_id = store.new_run_id(now) .. "-skipped", name = agent.name, trigger = "schedule",
    scheduled_for = scheduled_for, started_at = now, ended_at = now, duration = 0, status = "skipped", message = why,
    reason = reason,
  }
  st.append(entry)
  st.prune(now)
  log(cfg, string.format("%s: skipped the %s run: %s", agent.name, cron.format(scheduled_for, agent.clock), why))
  return entry
end

return M
