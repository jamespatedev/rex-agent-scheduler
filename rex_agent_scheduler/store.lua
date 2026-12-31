-- State on disk, under the state dir (default ~/.local/state/rex-agent-scheduler):
--
--   agents/<name>/last          epoch seconds: schedule slots up to here are handled (run, skipped, or before the
--                               agent existed)
--   agents/<name>/paused        present while paused; holds the time it was paused
--   agents/<name>/current       the id of the run in progress (no result folded into history yet)
--   agents/<name>/runs.jsonl    history, oldest first, one JSON object per run
--   agents/<name>/runs/<id>/    one run: run.vars and prompt.md (for the wrapper), run.json (start), pid, result,
--                               screen.txt (the final screen), precheck.txt (the precheck's output)
--
-- Uses rex.exec and rex.json, so it works in init.lua and in `rex do` scripts.

local M = {}

M.KEEP_RUNS = 30
M.KEEP_DAYS = 90

local function sh(script, ...)
  local r, err = rex.exec({ "sh", "-c", script, "sh", ... })
  if not r then return nil, err end
  if not r.ok then return nil, (r.stderr ~= "" and r.stderr or ("exit " .. tostring(r.code))) end
  return r.stdout
end
M.sh = sh

function M.default_dir()
  local base = os.getenv("XDG_STATE_HOME")
  if not base or base == "" then base = (os.getenv("HOME") or "") .. "/.local/state" end
  return base .. "/rex-agent-scheduler"
end

function M.mkdir(path)
  local _, err = sh('mkdir -p -- "$1"', path)
  return err == nil, err
end

function M.read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- Writes atomically: a reader sees the old file or the new one, never half of one.
function M.write(path, text)
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "w")
  if not f then return nil, err end
  f:write(text)
  f:close()
  local ok, rerr = os.rename(tmp, path)
  if not ok then return nil, rerr end
  return true
end

function M.exists(path)
  local f = io.open(path, "r")
  if f then f:close(); return true end
  return false
end

function M.remove(path)
  return os.remove(path)
end

function M.trim(s)
  return s and (s:gsub("^%s+", ""):gsub("%s+$", "")) or nil
end

-- One agent's state, bound to a state dir.
function M.agent(state_dir, name)
  local dir = state_dir .. "/agents/" .. name
  local a = { name = name, dir = dir }

  function a.ensure() return M.mkdir(dir .. "/runs") end
  function a.run_dir(id) return dir .. "/runs/" .. id end

  function a.last() return tonumber(M.trim(M.read(dir .. "/last") or "")) end
  function a.set_last(t) a.ensure(); return M.write(dir .. "/last", string.format("%d\n", t)) end

  function a.paused() return M.exists(dir .. "/paused") end
  function a.pause(now) a.ensure(); return M.write(dir .. "/paused", string.format("%d\n", now)) end
  function a.resume() return M.remove(dir .. "/paused") end

  function a.current()
    local id = M.trim(M.read(dir .. "/current") or "")
    if id == "" then return nil end
    return id
  end
  function a.set_current(id)
    if id then return M.write(dir .. "/current", id .. "\n") end
    return M.remove(dir .. "/current")
  end

  -- A retry waiting to start: { at = epoch, attempt = n, scheduled_for = epoch|nil, trigger = "..." }, or nil.
  function a.retry()
    local raw = M.read(dir .. "/retry")
    if not raw then return nil end
    local ok, v = pcall(rex.json.decode, raw)
    return ok and type(v) == "table" and v or nil
  end
  function a.set_retry(r)
    if not r then return M.remove(dir .. "/retry") end
    a.ensure()
    return M.write(dir .. "/retry", assert(rex.json.encode(r)) .. "\n")
  end

  function a.history()
    local text = M.read(dir .. "/runs.jsonl") or ""
    local out = {}
    for line in text:gmatch("[^\n]+") do
      local ok, v = pcall(rex.json.decode, line)
      if ok and type(v) == "table" then out[#out + 1] = v end
    end
    return out
  end

  function a.append(entry)
    a.ensure()
    local line = assert(rex.json.encode(entry))
    local f = assert(io.open(dir .. "/runs.jsonl", "a"))
    f:write(line, "\n")
    f:close()
  end

  -- Keeps the last KEEP_RUNS runs that started within KEEP_DAYS, and deletes the folders of the others (except the
  -- current run's). Returns the number of runs removed.
  function a.prune(now)
    local all = a.history()
    local keep, drop = {}, {}
    local cutoff = now - M.KEEP_DAYS * 86400
    for i, e in ipairs(all) do
      if i > #all - M.KEEP_RUNS and (tonumber(e.started_at) or now) >= cutoff then
        keep[#keep + 1] = e
      else
        drop[#drop + 1] = e
      end
    end
    local kept_ids = {}
    for _, e in ipairs(keep) do if e.run_id then kept_ids[e.run_id] = true end end
    local cur = a.current()
    if cur then kept_ids[cur] = true end
    if #drop > 0 then
      local lines = {}
      for _, e in ipairs(keep) do lines[#lines + 1] = assert(rex.json.encode(e)) end
      M.write(dir .. "/runs.jsonl", #lines > 0 and (table.concat(lines, "\n") .. "\n") or "")
    end
    -- Also sweeps run folders that never made it into the history (for example an interrupted start).
    local listing = sh('ls -1 -- "$1" 2>/dev/null || true', dir .. "/runs") or ""
    local removed = 0
    for id in listing:gmatch("[^\n]+") do
      if not kept_ids[id] then
        local old = true
        -- Leave folders younger than a day alone: a run may be starting right now.
        local t = M.run_time(id)
        if t and t > now - 86400 then old = false end
        if old then sh('rm -rf -- "$1"', dir .. "/runs/" .. id); removed = removed + 1 end
      end
    end
    return #drop, removed
  end

  return a
end

-- Run ids are the start time, sortable: 20261211T070000-1234 (local time, then a random suffix).
function M.new_run_id(now)
  return os.date("%Y%m%dT%H%M%S", now) .. "-" .. string.format("%04d", math.random(0, 9999))
end

function M.run_time(id)
  local y, mo, d, h, mi, s = id:match("^(%d%d%d%d)(%d%d)(%d%d)T(%d%d)(%d%d)(%d%d)")
  if not y then return nil end
  return os.time { year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h),
    min = tonumber(mi), sec = tonumber(s) }
end

-- key=value lines, as the wrapper writes its result.
function M.parse_kv(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local k, v = line:match("^([%w_]+)=(.*)$")
    if k then out[k] = v end
  end
  return out
end

-- Single-quotes a string for sh.
function M.shq(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

return M
