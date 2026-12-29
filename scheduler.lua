-- scheduler.lua: runs scheduled agents. A `rex do` script that stays running on its timers.
--
--   rex do scheduler.lua [agents_dir=...] [state_dir=...] [session=scheduled-agents] [server=unix://...]
--
-- Normally started by bin/rex-agent-scheduler-start (from init.lua via require("rex_agent_scheduler").setup{}),
-- which runs one copy per state dir. Every 30 s it reads the agent files, folds finished runs into history, and
-- starts the agents that are due. An agent is due when a schedule slot has passed since the last one it handled
-- (agents/<name>/last), so slots missed while the scheduler wasn't running are caught up once (missed: once) or
-- skipped (missed: skip). It exits when its Rex server stops answering; the server's next start launches a new one.

-- This file's directory. (Under `rex do` the chunk's source is the script's path, without Lua's usual "@".)
local src = debug.getinfo(1, "S").source:gsub("^@", "")
local repo = rex.args.repo or src:match("^(.*)/[^/]+$") or "."
package.path = repo .. "/?.lua;" .. package.path

local config = require("rex_agent_scheduler.config")
local cron = require("rex_agent_scheduler.cron")
local runner = require("rex_agent_scheduler.runner")
local status = require("rex_agent_scheduler.status")
local store = require("rex_agent_scheduler.store")

local cfg = config.build(rex.args, repo)
local TICK = tonumber(rex.args.tick) or 30
local PING = tonumber(rex.args.ping) or 5
-- A slot more than GRACE seconds old when the scheduler first sees it was missed (the server was down or asleep).
local GRACE = tonumber(rex.args.grace) or 300

store.mkdir(cfg.state_dir)
local log_path = cfg.state_dir .. "/scheduler.log"
local function log(msg)
  local f = io.open(log_path, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S "), msg, "\n")
    f:close()
  end
end
cfg.log = log

-- Exit when the server is gone: after a server stop every call fails, and the connection never comes back.
local server_id, fails = nil, 0
local function ping()
  local st, err = rex.call("server.status", {})
  if not st then
    fails = fails + 1
    if fails >= 3 then
      log("the Rex server stopped answering (" .. tostring(err) .. "); exiting")
      rex.stop(0)
    end
    return false
  end
  if server_id and st.instance_id ~= server_id then
    log("connected to a different Rex server instance now; exiting so its own scheduler takes over")
    rex.stop(0)
  end
  server_id, fails = st.instance_id, 0
  return true
end

-- A time as text, in the agent's time zone.
local function when(t, a)
  return cron.format(t, a and a.clock) or "never"
end

-- Agents whose slot is due but waiting for a free place (max_parallel): name -> when they were first ready.
local waiting = {}
-- Runs in progress, counted each tick after the finished ones are folded.
local running = 0

local function at_capacity()
  return cfg.max_parallel > 0 and running >= cfg.max_parallel
end

-- A delay from 0 to the agent's jitter, the same for a given slot (so a restart doesn't pick a new one).
local function jitter_delay(a, slot)
  if not a.jitter or a.jitter <= 0 then return 0 end
  local h = 0
  for i = 1, #a.name do h = (h * 31 + a.name:byte(i)) % 2147483647 end
  h = (h * 31 + slot % 2147483647) % 2147483647
  return h % (a.jitter + 1)
end

local function start(a, trigger, slot, attempt)
  local id, err = runner.start(cfg, a, trigger, slot, attempt)
  if id then running = running + 1 else log(a.name .. ": couldn't start the run: " .. tostring(err)) end
  waiting[a.name] = nil
end

local function handle(a, now)
  local st = store.agent(cfg.state_dir, a.name)

  local last = st.last()
  if not last then
    -- A new agent: its first run is its next slot from now, not a catch-up.
    st.set_last(now)
    log(string.format("%s: new agent (%s); next run %s", a.name, a.schedule, when(cron.next(a.cron, now, a.clock), a)))
    return
  end
  if st.paused() then waiting[a.name] = nil; return end

  -- The latest slot that has passed, and how many passed since the last one handled.
  local slot, n = cron.due(a.cron, last, now, nil, a.clock)
  if not slot then
    -- No new slot: start a retry that is due.
    local r = st.retry()
    if r and now >= (tonumber(r.at) or 0) and not st.current() then
      if at_capacity() then return end
      st.set_retry(nil)
      log(string.format("%s: retrying (attempt %d)", a.name, tonumber(r.attempt) or 2))
      start(a, "retry", r.scheduled_for, tonumber(r.attempt) or 2)
    end
    return
  end
  local ready = slot + jitter_delay(a, slot)
  if now < ready then return end -- jitter: not yet

  local trigger = "schedule"
  local late = (waiting[a.name] or now) - ready
  if late > GRACE then
    local why
    if n == 1 then
      why = string.format("missed the run due %s while the scheduler wasn't running", when(slot, a))
    else
      why = string.format("missed %s runs, the last due %s, while the scheduler wasn't running",
        n >= 1000 and "1000+" or tostring(n), when(slot, a))
    end
    if a.missed == "skip" then
      st.set_last(now)
      runner.record_skip(cfg, a, slot, why, now)
      return
    end
    log(a.name .. ": " .. why .. "; running it now (missed: once)")
    trigger = "missed"
  end
  if st.current() then
    if a.overlap ~= "replace" then
      st.set_last(now)
      runner.record_skip(cfg, a, slot, "the previous run (" .. st.current() .. ") was still in progress", now)
      return
    end
    runner.stop(cfg, a, "replaced by the run due " .. when(slot, a), now)
    running = running - 1
  elseif at_capacity() then
    -- Wait for a place; the slot stays due (last isn't moved), and waiting doesn't count as missed.
    if not waiting[a.name] then
      waiting[a.name] = now
      log(string.format("%s: waiting: %d runs in progress (max_parallel)", a.name, running))
    end
    return
  end
  st.set_last(now)
  st.set_retry(nil) -- a new slot replaces a retry still waiting
  start(a, trigger, slot, 1)
end

local last_errors = ""
local function tick()
  if not ping() then return end
  local now = os.time()
  status.write_heartbeat(cfg, now) -- the status panel shows the scheduler as stopped when this gets old
  local agents, _, errors = config.load_agents(cfg)
  local errtext = table.concat(errors, "\n")
  if errtext ~= last_errors then
    for _, e in ipairs(errors) do log("agent file error: " .. e) end
    last_errors = errtext
  end
  -- Fold finished runs first, so the count of runs in progress is current.
  running = 0
  for _, a in ipairs(agents) do
    local ok, err = pcall(runner.fold, cfg, a.name, a, now)
    if not ok then log(a.name .. ": " .. tostring(err)) end
    if store.agent(cfg.state_dir, a.name).current() then running = running + 1 end
  end
  for _, a in ipairs(agents) do
    local ok, err = pcall(handle, a, now)
    if not ok then log(a.name .. ": " .. tostring(err)) end
  end
end

if not ping() then error("can't reach the Rex server", 0) end
log(string.format("started: agents in %s, state in %s, runs in the %q session", cfg.agents_dir, cfg.state_dir,
  cfg.session_label))
if cfg.panel then
  local session, err, opened = runner.open_panel(cfg, 20)
  if not session then log("couldn't open the status panel: " .. tostring(err))
  elseif opened then log("opened the status panel") end
end
tick()
rex.every(PING, ping)
rex.every(TICK, tick)
