-- Cron expressions and next-run times, in the local time zone of the process (the Rex server's machine).
--
-- Five fields: minute hour day-of-month month day-of-week. Each is *, a number, a range a-b, a list a,b,c, or a
-- step */n or a-b/n. Months and weekdays also take names (JAN-DEC, SUN-SAT, any case). Day-of-week 0 and 7 are
-- Sunday. As in Vixie cron, when both day-of-month and day-of-week are restricted, a day matches if either does.
-- Shorthands: @yearly (@annually), @monthly, @weekly, @daily (@midnight), @hourly.
--
-- Daylight saving time: a time that doesn't exist (02:30 on the spring-forward day) is skipped that day; a time that
-- happens twice (01:30 on the fall-back day) runs once, the first time.

local LOCAL = require("rex_agent_scheduler.clock").localtime

local M = {}

local FIELDS = {
  { name = "minute", min = 0, max = 59 },
  { name = "hour", min = 0, max = 23 },
  { name = "day of month", min = 1, max = 31 },
  { name = "month", min = 1, max = 12, names = { jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6, jul = 7,
    aug = 8, sep = 9, oct = 10, nov = 11, dec = 12 } },
  { name = "day of week", min = 0, max = 7, names = { sun = 0, mon = 1, tue = 2, wed = 3, thu = 4, fri = 5, sat = 6 } },
}

local SHORTHANDS = {
  ["@yearly"] = "0 0 1 1 *",
  ["@annually"] = "0 0 1 1 *",
  ["@monthly"] = "0 0 1 * *",
  ["@weekly"] = "0 0 * * 0",
  ["@daily"] = "0 0 * * *",
  ["@midnight"] = "0 0 * * *",
  ["@hourly"] = "0 * * * *",
}

local function value(text, f)
  local n = tonumber(text)
  if n == nil and f.names then n = f.names[text:lower()] end
  if n == nil or n ~= math.floor(n) then
    return nil, string.format("%s: %q is not a number%s", f.name, text, f.names and " or name" or "")
  end
  if n < f.min or n > f.max then
    return nil, string.format("%s: %d is out of range %d-%d", f.name, n, f.min, f.max)
  end
  return n
end

-- Parses one field into a set {[n] = true}. Returns set, star (the field was a bare * or */n), or nil, err.
local function parse_field(text, f)
  local set, star = {}, false
  for part in (text .. ","):gmatch("([^,]*),") do
    if part == "" then return nil, f.name .. ": empty list item in " .. string.format("%q", text) end
    local range, step = part:match("^([^/]+)/(.+)$")
    if not range then range = part end
    local stepn = 1
    if step then
      stepn = tonumber(step)
      if not stepn or stepn < 1 or stepn ~= math.floor(stepn) then
        return nil, string.format("%s: bad step %q", f.name, step)
      end
    end
    local lo, hi
    if range == "*" then
      lo, hi = f.min, f.max
      if f.name == "day of week" then hi = 6 end
      if part == text then star = true end
    else
      local a, b = range:match("^([^-]+)-([^-]+)$")
      local err
      if a then
        lo, err = value(a, f); if not lo then return nil, err end
        hi, err = value(b, f); if not hi then return nil, err end
        if hi < lo then return nil, string.format("%s: range %q runs backwards", f.name, range) end
      else
        lo, err = value(range, f); if not lo then return nil, err end
        hi = step and f.max or lo
        if step and f.name == "day of week" then hi = 6 end
      end
    end
    for n = lo, hi, stepn do set[n] = true end
  end
  if f.name == "day of week" and set[7] then set[0] = true; set[7] = nil end
  return set, star
end

-- Parses an expression. Returns a schedule table, or nil and an error message.
function M.parse(expr)
  if type(expr) ~= "string" then return nil, "schedule: missing" end
  local text = expr:gsub("^%s+", ""):gsub("%s+$", "")
  text = SHORTHANDS[text:lower()] or text
  local parts = {}
  for p in text:gmatch("%S+") do parts[#parts + 1] = p end
  if #parts ~= 5 then
    return nil, string.format("schedule %q: want 5 fields (minute hour day month weekday), got %d", expr, #parts)
  end
  local sets, stars = {}, {}
  for i, f in ipairs(FIELDS) do
    local set, star = parse_field(parts[i], f)
    if not set then return nil, string.format("schedule %q: %s", expr, star) end
    sets[i], stars[i] = set, star
  end
  return {
    expr = expr,
    minute = sets[1], hour = sets[2], dom = sets[3], month = sets[4], dow = sets[5],
    dom_star = stars[3], dow_star = stars[5],
  }
end

local function day_matches(s, t)
  local dom, dow = s.dom[t.day], s.dow[t.wday - 1]
  if s.dom_star and s.dow_star then return true end
  if s.dom_star then return dow end
  if s.dow_star then return dom end
  return dom or dow
end

local function wall(t) -- comparable wall-clock key of a date table
  return ((((t.year * 100 + t.month) * 100 + t.day) * 100 + t.hour) * 100 + t.min)
end

-- Returns the first time (epoch seconds, on a minute) strictly after `after` that matches the schedule, or nil if
-- there is none within about eight years (such as 30 February). `clock` (clock.lua) is the time zone the schedule is
-- read in; the default is the process's local time.
function M.next(s, after, clock)
  clock = clock or LOCAL
  local after_wall = wall(clock.date(after))
  local t = math.floor(after / 60) * 60 + 60
  local limit = after + 8 * 366 * 86400
  while t <= limit do
    local d = clock.date(t)
    if not s.month[d.month] then
      t = clock.time { year = d.year, month = d.month + 1, day = 1, hour = 0, min = 0, sec = 0 }
    elseif not day_matches(s, d) then
      t = clock.time { year = d.year, month = d.month, day = d.day + 1, hour = 0, min = 0, sec = 0 }
    elseif not s.hour[d.hour] then
      t = t + (60 - d.min) * 60
    elseif not s.minute[d.min] then
      t = t + 60
    elseif wall(d) <= after_wall then
      -- The clock went back (end of daylight saving time): this wall-clock time already happened.
      t = t + 60
    else
      return t
    end
  end
  return nil
end

-- The slots that came due after `last` (handled up to then) and up to `now`: returns the latest one and how many
-- there were, or nil and 0 when none has come due. Counting stops at `max` (default 1000); the latest slot is still
-- found then, by searching back from `now`.
function M.due(s, last, now, max, clock)
  local slot = M.next(s, last, clock)
  if not slot or slot > now then return nil, 0 end
  local n = 1
  max = max or 1000
  while n < max do
    local t = M.next(s, slot, clock)
    if not t or t > now then return slot, n end
    slot, n = t, n + 1
  end
  local window = 3600
  while true do
    local from = math.max(slot, now - window)
    local t = M.next(s, from, clock)
    if t and t <= now then
      slot = t
      while true do
        local u = M.next(s, slot, clock)
        if not u or u > now then break end
        slot = u
      end
      return slot, n
    end
    if from == slot then return slot, n end
    window = window * 2
  end
end

local DAYS = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }

-- "Fri 2026-12-11 07:00", in the clock's time zone (default: local time), followed by the zone's name for a zone
-- clock. (Rex's os.date gets %a wrong, so the weekday is looked up here.)
function M.format(t, clock)
  if not t then return nil end
  clock = clock or LOCAL
  local text = DAYS[clock.date(t).wday] .. clock.strftime(" %Y-%m-%d %H:%M", t)
  if clock.name then text = text .. " " .. clock.name end
  return text
end

-- The next n times after `after`.
function M.upcoming(s, after, n, clock)
  local out = {}
  local t = after
  for _ = 1, n do
    t = M.next(s, t, clock)
    if not t then break end
    out[#out + 1] = t
  end
  return out
end

return M
