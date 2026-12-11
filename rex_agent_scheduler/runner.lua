-- Starting runs and folding finished ones into history. Shared by the scheduler (`rex do scheduler.lua`) and the
-- actions in init.lua.
--
-- A run is a tab (window) named after the agent in the scheduled-agents session. Its terminal runs
-- bin/rex-agent-run, which reports Program Status, runs the agent, writes the result and final screen to the run's
-- folder, and then leaves a shell in the tab. The scheduler folds the result into runs.jsonl on its next tick.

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
-- it) and returns its windows: a list of {window_id, label}.
local function windows(session_id)
  local a, err = rex.call("session.attach", { session_id = session_id })
  if not a then return nil, err end
  local out = {}
  for _, w in ipairs((a.view or {}).windows or {}) do
    out[#out + 1] = { window_id = w.window_id, label = w.label }
  end
  return out
end
M.windows = windows

local function env_file(vars)
  local lines = {}
  for _, kv in ipairs(vars) do
    lines[#lines + 1] = kv[1] .. "=" .. store.shq(kv[2] == nil and "" or kv[2])
  end
  return table.concat(lines, "\n") .. "\n"
end

-- Starts a run of `agent`. trigger: "schedule", "missed" or "manual". scheduled_for: the slot it is for (or nil).
-- cfg: { state_dir, session_label, server, wrapper, log }. Returns the run id, or nil and an error.
function M.start(cfg, agent, trigger, scheduled_for)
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

local function notify(cfg, agent, entry)
  if not agent or not agent.notify_command or agent.notify == "never" then return end
  local failed = entry.status ~= "done"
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
    agent_session = result.agent_session ~= "" and result.agent_session or nil,
    run_dir = run_dir,
    screen = store.exists(run_dir .. "/screen.txt") and (run_dir .. "/screen.txt") or nil,
    session_id = info.session_id,
    window_id = info.window_id,
    block_id = info.block_id,
  }
  st.append(entry)
  st.set_current(nil)
  st.prune(now)
  log(cfg, string.format("%s: run %s %s after %s%s", name, id, entry.status, fmt_duration(entry.duration),
    entry.message and entry.message ~= "" and (": " .. entry.message) or ""))
  notify(cfg, agent, entry)
  return entry
end

-- Records a slot that was not run (missed with `missed: skip`, or the previous run still going).
function M.record_skip(cfg, agent, scheduled_for, why, now)
  local st = store.agent(cfg.state_dir, agent.name)
  local entry = {
    run_id = store.new_run_id(now) .. "-skipped", name = agent.name, trigger = "schedule",
    scheduled_for = scheduled_for, started_at = now, ended_at = now, duration = 0, status = "skipped", message = why,
  }
  st.append(entry)
  st.prune(now)
  log(cfg, string.format("%s: skipped the %s run: %s", agent.name, os.date("%Y-%m-%d %H:%M", scheduled_for), why))
  return entry
end

return M
