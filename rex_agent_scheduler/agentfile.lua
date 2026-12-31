-- Agent files: ~/.config/rex/agents/<name>.md, a frontmatter block (the schedule and how to run) and the prompt.
--
--   ---
--   schedule: "0 7 * * SUN"
--   agent: claude --permission-mode auto
--   dir: ~/github
--   timeout: 2h
--   tz: America/New_York       # optional; default: the Rex server's local time
--   ---
--   You are the weekly dependency agent. ...
--
-- The frontmatter is "key: value" lines (a small subset of YAML): values may be quoted with "" or '', and a bare
-- value may end in a " # comment". Blank lines and lines starting with # are ignored. Unknown keys are errors, so a
-- typo doesn't silently change what runs.

local cron = require("rex_agent_scheduler.cron")
local harness = require("rex_agent_scheduler.harness")
local clock = require("rex_agent_scheduler.clock")

local M = {}

M.DEFAULTS = {
  agent = "claude",
  dir = "~",
  timeout = "2h",
  missed = "once",
  notify = "failure",
  idle = "10m",
  keep_screen = "true",
  retries = "0",
  retry_delay = "10m",
  overlap = "skip",
  jitter = "0",
}

local KEYS = {
  schedule = true, agent = true, dir = true, timeout = true, missed = true, notify = true,
  notify_command = true, idle = true, tz = true, description = true, keep_screen = true,
  retries = true, retry_delay = true, overlap = true, jitter = true, missed_within = true, precheck = true,
}

local ENUMS = {
  missed = { once = true, skip = true },
  notify = { always = true, failure = true, never = true },
  keep_screen = { ["true"] = true, ["false"] = true },
  overlap = { skip = true, replace = true },
}

-- "2h", "90m", "1h30m", "45s", "1d"; a bare number is minutes. Returns seconds, or nil and an error.
function M.duration(text)
  if type(text) == "number" then return text * 60 end
  local s = tostring(text):gsub("%s", "")
  if s:match("^%d+$") then return tonumber(s) * 60 end
  local total, rest = 0, s
  local units = { s = 1, m = 60, h = 3600, d = 86400 }
  if rest == "" then return nil, "empty duration" end
  while rest ~= "" do
    local n, u, tail = rest:match("^(%d+)([smhd])(.*)$")
    if not n then return nil, string.format("bad duration %q (use e.g. 90m, 2h, 1h30m)", text) end
    total = total + tonumber(n) * units[u]
    rest = tail
  end
  return total
end

local function unquote(v)
  local q = v:sub(1, 1)
  if (q == '"' or q == "'") then
    local close = v:find(q, 2, true)
    if not close then return nil, "unterminated quote" end
    local rest = v:sub(close + 1):gsub("^%s+", "")
    if rest ~= "" and rest:sub(1, 1) ~= "#" then return nil, "text after the closing quote" end
    return v:sub(2, close - 1)
  end
  v = v:gsub("%s+#.*$", "")
  return (v:gsub("%s+$", ""))
end

function M.expand_home(path, home)
  home = home or os.getenv("HOME") or ""
  if path == "~" then return home end
  if path:sub(1, 2) == "~/" then return home .. path:sub(2) end
  return path
end

-- The harness the agent command runs ("claude", "opencode", ...; "command" for any other): see harness.lua.
M.preset = harness.detect

function M.valid_name(name)
  return type(name) == "string" and name:match("^[%w][%w._-]*$") ~= nil and #name <= 64
end

-- Parses an agent file's text. Returns an agent table, or nil and an error message.
-- name: the file's name without .md; path: for messages.
function M.parse(text, name, path)
  local where = path or (name .. ".md")
  if not M.valid_name(name) then
    return nil, where .. ": the name must be letters, digits, '.', '_' or '-' (from the file name)"
  end
  text = text:gsub("\r\n", "\n")
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  if lines[1] == nil or lines[1]:gsub("%s+$", "") ~= "---" then
    return nil, where .. ": must start with a --- line (frontmatter)"
  end
  local fm, close = {}, nil
  for i = 2, #lines do
    local line = lines[i]
    if line:gsub("%s+$", "") == "---" then close = i; break end
    if not (line:match("^%s*$") or line:match("^%s*#")) then
      local key, v = line:match("^%s*([%w_]+)%s*:%s*(.-)%s*$")
      if not key then return nil, string.format("%s:%d: expected \"key: value\"", where, i) end
      if not KEYS[key] then return nil, string.format("%s:%d: unknown key %q", where, i, key) end
      if fm[key] ~= nil then return nil, string.format("%s:%d: %s is set twice", where, i, key) end
      local val, err = unquote(v)
      if not val then return nil, string.format("%s:%d: %s: %s", where, i, key, err) end
      fm[key] = val
    end
  end
  if not close then return nil, where .. ": frontmatter has no closing --- line" end
  local body = table.concat(lines, "\n", close + 1):gsub("^%s*\n", ""):gsub("%s+$", "")

  if fm.tz == "" then fm.tz = nil end
  if fm.tz ~= nil and not clock.valid_name(fm.tz) then
    return nil, string.format("%s: tz: bad time zone %q (use a name like America/New_York)", where, fm.tz)
  end
  if not fm.schedule or fm.schedule == "" then return nil, where .. ": schedule is required" end
  local sched, err = cron.parse(fm.schedule)
  if not sched then return nil, where .. ": " .. err end
  for k, v in pairs(M.DEFAULTS) do if fm[k] == nil or fm[k] == "" then fm[k] = v end end
  for k, allowed in pairs(ENUMS) do
    if not allowed[fm[k]] then
      local opts = {}
      for o in pairs(allowed) do opts[#opts + 1] = o end
      table.sort(opts)
      return nil, string.format("%s: %s must be one of %s, not %q", where, k, table.concat(opts, ", "), fm[k])
    end
  end
  local timeout, terr = M.duration(fm.timeout)
  if not timeout then return nil, where .. ": timeout: " .. terr end
  local idle, ierr = M.duration(fm.idle)
  if not idle then return nil, where .. ": idle: " .. ierr end
  local retries = tostring(fm.retries):match("^%d+$") and tonumber(fm.retries)
  if not retries or retries > 10 then
    return nil, string.format("%s: retries must be a whole number from 0 to 10, not %q", where, fm.retries)
  end
  local retry_delay, rerr = M.duration(fm.retry_delay)
  if not retry_delay then return nil, where .. ": retry_delay: " .. rerr end
  local jitter, jerr = M.duration(fm.jitter)
  if not jitter then return nil, where .. ": jitter: " .. jerr end
  local missed_within
  if fm.missed_within and fm.missed_within ~= "" then
    local merr
    missed_within, merr = M.duration(fm.missed_within)
    if not missed_within then return nil, where .. ": missed_within: " .. merr end
    if missed_within <= 0 then return nil, where .. ": missed_within must be longer than 0" end
    if fm.missed == "skip" then
      return nil, where .. ": missed_within has no effect with missed: skip (every missed run is skipped)"
    end
  end
  if fm.precheck == "" then fm.precheck = nil end
  if body == "" then return nil, where .. ": the prompt (the text after the frontmatter) is empty" end
  local ok, herr = harness.check(fm.agent)
  if not ok then return nil, where .. ": agent: " .. herr end

  return {
    name = name,
    path = path,
    schedule = fm.schedule,
    cron = sched,
    agent = fm.agent,
    preset = M.preset(fm.agent),
    dir = M.expand_home(fm.dir),
    timeout = timeout,
    idle = idle,
    missed = fm.missed,
    notify = fm.notify,
    notify_command = fm.notify_command and M.expand_home(fm.notify_command) or nil,
    description = fm.description,
    tz = fm.tz,
    keep_screen = fm.keep_screen == "true",
    retries = retries,
    retry_delay = retry_delay,
    overlap = fm.overlap,
    jitter = jitter,
    missed_within = missed_within,
    precheck = fm.precheck,
    prompt = body,
  }
end

function M.read(path)
  local f, err = io.open(path, "r")
  if not f then return nil, err end
  local text = f:read("*a")
  f:close()
  local name = path:match("([^/]+)%.md$")
  return M.parse(text, name or "", path)
end

return M
