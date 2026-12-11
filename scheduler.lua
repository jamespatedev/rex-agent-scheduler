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

local function when(t)
  return cron.format(t) or "never"
end

local function handle(a, now)
  local st = store.agent(cfg.state_dir, a.name)
  runner.fold(cfg, a.name, a, now)

  local last = st.last()
  if not last then
    -- A new agent: its first run is its next slot from now, not a catch-up.
    st.set_last(now)
    log(string.format("%s: new agent (%s); next run %s", a.name, a.schedule, when(cron.next(a.cron, now))))
    return
  end
  if st.paused() then return end

  -- The latest slot that has passed, and how many passed since the last one handled.
  local slot, n = cron.due(a.cron, last, now)
  if not slot then return end
  st.set_last(now)

  local trigger = "schedule"
  if now - slot > GRACE then
    local why
    if n == 1 then
      why = string.format("missed the run due %s while the scheduler wasn't running", when(slot))
    else
      why = string.format("missed %s runs, the last due %s, while the scheduler wasn't running",
        n >= 1000 and "1000+" or tostring(n), when(slot))
    end
    if a.missed == "skip" then
      runner.record_skip(cfg, a, slot, why, now)
      return
    end
    log(a.name .. ": " .. why .. "; running it now (missed: once)")
    trigger = "missed"
  end
  if st.current() then
    runner.record_skip(cfg, a, slot, "the previous run (" .. st.current() .. ") was still in progress", now)
    return
  end
  local id, err = runner.start(cfg, a, trigger, slot)
  if not id then log(a.name .. ": couldn't start the run: " .. tostring(err)) end
end

local last_errors = ""
local function tick()
  if not ping() then return end
  local now = os.time()
  local agents, _, errors = config.load_agents(cfg)
  local errtext = table.concat(errors, "\n")
  if errtext ~= last_errors then
    for _, e in ipairs(errors) do log("agent file error: " .. e) end
    last_errors = errtext
  end
  for _, a in ipairs(agents) do
    local ok, err = pcall(handle, a, now)
    if not ok then log(a.name .. ": " .. tostring(err)) end
  end
end

if not ping() then error("can't reach the Rex server", 0) end
log(string.format("started: agents in %s, state in %s, runs in the %q session", cfg.agents_dir, cfg.state_dir,
  cfg.session_label))
tick()
rex.every(PING, ping)
rex.every(TICK, tick)
