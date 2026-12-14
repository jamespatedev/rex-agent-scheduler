-- The state of every agent and of the scheduler, for the actions (agents_list, the pickers) and the status panel.

local config = require("rex_agent_scheduler.config")
local cron = require("rex_agent_scheduler.cron")
local store = require("rex_agent_scheduler.store")

local M = {}

-- Results that count as a failure (the same as for notify).
M.FAILED = { failed = true, timeout = true, interrupted = true }

-- The scheduler writes its heartbeat each tick (30 s); older than this, it isn't running.
M.HEARTBEAT_STALE = 100

function M.ago(t, now)
  if not t then return "" end
  local d = now - t
  if d < 90 then return "just now" end
  if d < 5400 then return string.format("%dm ago", math.floor(d / 60 + 0.5)) end
  if d < 129600 then return string.format("%dh ago", math.floor(d / 3600 + 0.5)) end
  return string.format("%dd ago", math.floor(d / 86400 + 0.5))
end

-- The state of one agent.
function M.summary(cfg, a, now)
  local st = store.agent(cfg.state_dir, a.name)
  local hist = st.history()
  -- The last run, not counting skipped slots (a skip after a failure mustn't hide the failure).
  local last, skipped_at = nil, nil
  for i = #hist, 1, -1 do
    if hist[i].status ~= "skipped" then last = hist[i]; break end
    skipped_at = skipped_at or hist[i].ended_at
  end
  local cur = st.current()
  local running = nil
  if cur then
    local result = store.parse_kv(store.read(st.run_dir(cur) .. "/result"))
    if result.status then
      -- Finished; the scheduler adds it to the history on its next tick.
      local ended, started = tonumber(result.ended_at), store.run_time(cur)
      last = { run_id = cur, status = result.status, ended_at = ended, message = result.message,
        exit_code = tonumber(result.exit_code), duration = ended and started and ended - started or nil }
    else
      running = { run_id = cur, started_at = store.run_time(cur) }
    end
  end
  local paused = st.paused()
  local nxt = not paused and cron.next(a.cron, math.max(now, st.last() or now), a.clock) or nil
  local retry = not paused and st.retry() or nil
  return {
    name = a.name,
    schedule = a.schedule,
    agent = a.agent,
    dir = a.dir,
    description = a.description,
    paused = paused,
    next_run = nxt,
    next_run_text = paused and "paused" or (cron.format(nxt, a.clock) or "never"),
    tz = a.tz,
    running = running,
    retry = retry and { at = tonumber(retry.at), attempt = tonumber(retry.attempt), of = (a.retries or 0) + 1 } or nil,
    last = last and {
      run_id = last.run_id, status = last.status, ended_at = last.ended_at, duration = last.duration,
      exit_code = last.exit_code, message = last.message, attempt = last.attempt,
    } or nil,
    skipped_at = skipped_at, -- the latest skipped slot since the last run
    path = a.path,
  }
end

-- The scheduler's heartbeat: { at = when it last ticked } or nil.
function M.heartbeat(cfg)
  local at = tonumber(store.parse_kv(store.read(cfg.state_dir .. "/heartbeat")).at)
  return at and { at = at } or nil
end

function M.write_heartbeat(cfg, now)
  store.write(cfg.state_dir .. "/heartbeat", string.format("at=%d\n", now))
end

-- Every agent, plus the file errors. With `agents` (the parsed files and errors) given, doesn't read them again.
function M.overview(cfg, now, agents, errors)
  now = now or os.time()
  if not agents then agents, _, errors = config.load_agents(cfg) end
  local out = {}
  for _, a in ipairs(agents) do out[#out + 1] = M.summary(cfg, a, now) end
  local hb = M.heartbeat(cfg)
  return {
    agents = out,
    errors = errors or {},
    agents_dir = cfg.agents_dir,
    state_dir = cfg.state_dir,
    scheduler = { running = hb ~= nil and now - hb.at <= M.HEARTBEAT_STALE, last_tick = hb and hb.at },
  }
end

-- One agent's health: "running", "failed" (its last run failed and no retry is waiting), "retrying", "paused",
-- "ok" (last run done or replaced; skipped slots don't count) or "new" (no runs yet).
function M.agent_state(s)
  if s.running then return "running" end
  if s.paused then return "paused" end
  if s.retry then return "retrying" end
  if s.last and M.FAILED[s.last.status] then return "failed" end
  if s.last then return "ok" end
  return "new"
end

local function list(names, max)
  if #names <= max then return table.concat(names, ", ") end
  local shown = {}
  for i = 1, max do shown[i] = names[i] end
  return table.concat(shown, ", ") .. string.format(" and %d more", #names - max)
end

-- The combined health of the scheduler and its agents, as a Program Status: { state = "error" | "working" |
-- "idle", msg = one line }. error: the scheduler isn't running, an agent file has an error, or an agent's last run
-- failed; working: a run is in progress; idle: all well.
function M.health(ov, now)
  local failed, running = {}, {}
  for _, s in ipairs(ov.agents) do
    local state = M.agent_state(s)
    if state == "failed" then failed[#failed + 1] = s.name end
    if state == "running" then running[#running + 1] = s.name end
  end
  local problems = {}
  if not ov.scheduler.running then problems[#problems + 1] = "the scheduler isn't running" end
  if #failed > 0 then
    problems[#problems + 1] = string.format("%d of %d failed: %s", #failed, #ov.agents, list(failed, 3))
  end
  if #ov.errors > 0 then
    problems[#problems + 1] = #ov.errors == 1 and "1 agent file has an error"
      or string.format("%d agent files have errors", #ov.errors)
  end
  if #problems > 0 then
    local msg = table.concat(problems, "; ")
    return { state = "error", msg = msg:sub(1, 1):upper() .. msg:sub(2), failed = failed, running = running }
  end
  if #running > 0 then
    return { state = "working", msg = "Running: " .. list(running, 3), failed = failed, running = running }
  end
  local soonest
  for _, s in ipairs(ov.agents) do
    if s.next_run and (not soonest or s.next_run < soonest.next_run) then soonest = s end
  end
  local msg = #ov.agents == 1 and "1 agent" or string.format("%d agents", #ov.agents)
  if #ov.agents == 0 then msg = "No agents" end
  if #ov.agents > 0 then msg = msg .. ", all well" end
  -- Absolute times only: a status that changes every minute would be sent again every minute.
  if soonest then msg = msg .. string.format("; next: %s, %s", soonest.name, soonest.next_run_text) end
  return { state = "idle", msg = msg, failed = failed, running = running }
end

-- "in 5m", "in 3h", "in 2d".
function M.ago_until(t, now)
  local d = t - now
  if d < 60 then return "in <1m" end
  if d < 5400 then return string.format("in %dm", math.floor(d / 60 + 0.5)) end
  if d < 129600 then return string.format("in %dh", math.floor(d / 3600 + 0.5)) end
  return string.format("in %dd", math.floor(d / 86400 + 0.5))
end

return M
