-- Wall-clock time in a time zone, for agents with `tz:`.
--
-- Schedules are wall-clock times ("07:00 every Sunday"), so converting between an instant (epoch seconds) and a date
-- goes through a clock: the process's local time by default, or an agent's own zone. A zone clock doesn't depend on
-- the process's TZ, so the scheduler (a `rex do` process) and the actions (inside the Rex server) agree whatever zone
-- the server runs in.
--
-- A zone clock is built from the zone's offset changes as `zdump -v` lists them (Linux and macOS have zdump), for a
-- window of years around now; outside it the nearest known offset is used.

local M = {}

-- Days since 1970-01-01 of a proleptic Gregorian date (month 1-12). After Howard Hinnant's days_from_civil.
local function days_from_civil(y, m, d)
  y = (m <= 2) and (y - 1) or y
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local mp = (m + 9) % 12 -- March = 0
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

-- Seconds since the epoch of a date table read as UTC. Like os.time, out-of-range fields carry over (month 13 is
-- January of the next year, day 32 is in the next month, and so on).
function M.timegm(f)
  local m = (f.month or 1) - 1
  local y = (f.year or 1970) + math.floor(m / 12)
  m = m % 12 + 1
  return (days_from_civil(y, m, 1) + (f.day or 1) - 1) * 86400
    + (f.hour or 12) * 3600 + (f.min or 0) * 60 + (f.sec or 0)
end

-- The process's local time (TZ, else the system's zone).
M.localtime = {
  name = nil,
  date = function(t) return os.date("*t", t) end,
  time = function(f) return os.time(f) end,
  strftime = function(fmt, t) return os.date(fmt, t) end,
}

local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11,
  Dec = 12 }

-- A clock for zone `name` from `zdump -v` output (its offset changes), and the zone's offset now in seconds (for a
-- zone that doesn't change, where zdump lists nothing).
function M.from_zdump(name, text, fixed_offset)
  local ut, off = {}, {}
  for line in (text or ""):gmatch("[^\n]+") do
    local mon, d, h, mi, s, y, g = line:match(
      "%a+ (%a+)%s+(%d+) (%d+):(%d+):(%d+) (%d+) UTC? = .- gmtoff=(%-?%d+)")
    if mon and MONTHS[mon] then
      ut[#ut + 1] = M.timegm { year = tonumber(y), month = MONTHS[mon], day = tonumber(d), hour = tonumber(h),
        min = tonumber(mi), sec = tonumber(s) }
      off[#off + 1] = tonumber(g)
    end
  end
  if #ut == 0 and not fixed_offset then return nil, "no time zone data for " .. tostring(name) end
  local base = off[1] or fixed_offset

  -- The zone's UTC offset at instant t.
  local function offset(t)
    local lo, hi, found = 1, #ut, nil
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      if ut[mid] <= t then found = mid; lo = mid + 1 else hi = mid - 1 end
    end
    return found and off[found] or base
  end

  local c = { name = name, offset = offset }
  function c.date(t)
    local d = os.date("!*t", t + offset(t))
    d.isdst = nil
    return d
  end
  -- The instant of a wall-clock time. A time that happens twice (the clock goes back) is its first occurrence; a time
  -- that doesn't exist (the clock jumps forward) is read with the offset from before the jump, so 02:30 becomes 03:30,
  -- as mktime does.
  function c.time(f)
    local wall = M.timegm(f)
    local before, after = offset(wall - 86400), offset(wall + 86400)
    local best
    for _, o in ipairs({ before, after }) do
      local t = wall - o
      if offset(t) == o and (not best or t < best) then best = t end
    end
    return best or (wall - before)
  end
  function c.strftime(fmt, t)
    return os.date("!" .. fmt, t + offset(t))
  end
  return c
end

function M.valid_name(name)
  return type(name) == "string" and name:match("^[%w_+%-][%w_+%-/]*$") ~= nil and not name:find("..", 1, true)
end

-- Loads zone `name` (an IANA name, such as "America/New_York"). Returns a clock, or nil and an error. Uses rex.exec.
function M.load(name)
  if not M.valid_name(name) then
    return nil, string.format("bad time zone %q (use a name like America/New_York)", tostring(name))
  end
  local year = tonumber(os.date("!%Y"))
  local script = [[
dir=${TZDIR:-/usr/share/zoneinfo}
[ -f "$dir/$1" ] || { echo "unknown time zone $1 (no $dir/$1)" >&2; exit 1; }
command -v zdump >/dev/null 2>&1 || { echo "tz needs zdump, which wasn't found" >&2; exit 1; }
TZ=$1 date +%z
zdump -v -c "$2,$3" "$1"
]]
  local r, err = rex.exec({ "sh", "-c", script, "sh", name, tostring(year - 2), tostring(year + 40) })
  if not r then return nil, tostring(err) end
  if not r.ok then return nil, ((r.stderr or ""):gsub("%s+$", "")) end
  local sign, hh, mm = r.stdout:match("^([+-])(%d%d)(%d%d)")
  local fixed = sign and (tonumber(hh) * 3600 + tonumber(mm) * 60) * (sign == "-" and -1 or 1) or nil
  return M.from_zdump(name, r.stdout, fixed)
end

-- Loaded zones, by name, for the life of the process.
local cache = {}

-- The clock for zone `name` (loaded once), or the local clock for nil. Returns a clock, or nil and an error.
function M.get(name)
  if name == nil then return M.localtime end
  local c = cache[name]
  if c then return c end
  local err
  c, err = M.load(name)
  if not c then return nil, err end
  cache[name] = c
  return c
end

return M
