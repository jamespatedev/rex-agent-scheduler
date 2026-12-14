local clock = require("rex_agent_scheduler.clock")
local cron = require("rex_agent_scheduler.cron")

-- `zdump -v -c 2026,2027 America/New_York`, as Linux prints it (macOS says UTC where this says UT).
local NY_2026 = [[
America/New_York  -9223372036854775808 = NULL
America/New_York  Sun Mar  8 06:59:59 2026 UT = Sun Mar  8 01:59:59 2026 EST isdst=0 gmtoff=-18000
America/New_York  Sun Mar  8 07:00:00 2026 UT = Sun Mar  8 03:00:00 2026 EDT isdst=1 gmtoff=-14400
America/New_York  Sun Nov  1 05:59:59 2026 UTC = Sun Nov  1 01:59:59 2026 EDT isdst=1 gmtoff=-14400
America/New_York  Sun Nov  1 06:00:00 2026 UTC = Sun Nov  1 01:00:00 2026 EST isdst=0 gmtoff=-18000
America/New_York  9223372036854775807 = NULL
]]

return function(t)
  t.group("clock")
  local utc = clock.timegm

  t.test("timegm", function()
    t.eq(utc { year = 1970, month = 1, day = 1, hour = 0 }, 0)
    t.eq(utc { year = 2026, month = 12, day = 11, hour = 7, min = 0 }, 1796972400)
    t.eq(utc { year = 2026, month = 13, day = 1, hour = 0 }, utc { year = 2027, month = 1, day = 1, hour = 0 },
      "month 13 carries over")
    t.eq(utc { year = 2024, month = 2, day = 30, hour = 0 }, utc { year = 2024, month = 3, day = 1, hour = 0 },
      "day 30 of a leap February")
  end)

  t.test("a zone clock from zdump output", function()
    local ny = assert(clock.from_zdump("America/New_York", NY_2026))
    t.eq(ny.offset(utc { year = 2026, month = 1, day = 15, hour = 12 }), -18000, "winter: EST")
    t.eq(ny.offset(utc { year = 2026, month = 7, day = 1, hour = 12 }), -14400, "summer: EDT")
    local d = ny.date(utc { year = 2026, month = 7, day = 4, hour = 3, min = 30 })
    t.eq(string.format("%d-%02d-%02d %02d:%02d wday %d", d.year, d.month, d.day, d.hour, d.min, d.wday),
      "2026-07-03 23:30 wday 6", "UTC 03:30 is the evening before, a Friday")
    t.eq(ny.time { year = 2026, month = 12, day = 11, hour = 7, min = 0 }, utc { year = 2026, month = 12, day = 11,
      hour = 12 }, "07:00 EST is 12:00 UTC")
    t.eq(ny.strftime("%Y-%m-%d %H:%M", utc { year = 2026, month = 12, day = 11, hour = 12 }), "2026-12-11 07:00")
  end)

  t.test("a time that doesn't exist, and one that happens twice", function()
    local ny = assert(clock.from_zdump("America/New_York", NY_2026))
    t.eq(ny.time { year = 2026, month = 3, day = 8, hour = 2, min = 30 },
      utc { year = 2026, month = 3, day = 8, hour = 7, min = 30 }, "02:30 doesn't exist: read as EST, so 03:30 EDT")
    t.eq(ny.time { year = 2026, month = 11, day = 1, hour = 1, min = 30 },
      utc { year = 2026, month = 11, day = 1, hour = 5, min = 30 }, "01:30 twice: the first, EDT")
  end)

  t.test("a zone without changes uses its fixed offset", function()
    local tokyo = assert(clock.from_zdump("Asia/Tokyo", "Asia/Tokyo  -9223372036854775808 = NULL\n", 9 * 3600))
    t.eq(tokyo.strftime("%H:%M", utc { year = 2026, month = 6, day = 1, hour = 0 }), "09:00")
    t.fails("no time zone data", clock.from_zdump("Nowhere", ""))
  end)

  t.test("zone names", function()
    t.ok(clock.valid_name("America/New_York"))
    t.ok(clock.valid_name("Etc/GMT+5"))
    t.ok(not clock.valid_name("../etc/passwd"))
    t.ok(not clock.valid_name("/etc/localtime"))
    t.ok(not clock.valid_name(""))
  end)

  -- The real zone files, through zdump.
  local ny, err = clock.load("America/New_York")
  if not ny then
    print("skipping the zdump tests: " .. tostring(err))
    return
  end

  t.test("unknown zones are errors", function()
    t.fails("unknown time zone", clock.load("Nowhere/Atlantis"))
  end)

  t.test("schedules in New York, whatever the local zone", function()
    local function at(y, mo, d, h, mi) return ny.time { year = y, month = mo, day = d, hour = h, min = mi or 0 } end
    local function nxt(expr, after) return cron.next(assert(cron.parse(expr)), after, ny) end
    -- 2027-03-14 02:00 EST jumps to 03:00 EDT: 02:30 doesn't exist that day.
    t.eq(nxt("30 2 * * *", at(2027, 3, 13, 3)), at(2027, 3, 15, 2, 30))
    t.eq(nxt("*/30 * * * *", at(2027, 3, 14, 1, 45)), utc { year = 2027, month = 3, day = 14, hour = 7 },
      "01:45 EST -> 03:00 EDT")
    -- 2026-11-01 02:00 EDT goes back to 01:00 EST: 01:30 happens twice and runs once, the first time.
    local first = nxt("30 1 * * *", at(2026, 11, 1, 0))
    t.eq(first, utc { year = 2026, month = 11, day = 1, hour = 5, min = 30 }, "01:30 EDT")
    t.eq(nxt("30 1 * * *", first), at(2026, 11, 2, 1, 30), "not again at 01:30 EST")
    t.eq(cron.format(at(2026, 12, 20, 7), ny), "Sun 2026-12-20 07:00 America/New_York")
    local slot = cron.due(assert(cron.parse("0 7 * * SUN")), at(2026, 12, 19, 0), at(2026, 12, 20, 7, 1), nil, ny)
    t.eq(slot, at(2026, 12, 20, 7))
  end)

  if os.date("%Z", os.time { year = 2026, month = 7, day = 1, hour = 12 }) == "EDT" then
    t.test("the New York clock agrees with the local one (TZ=America/New_York)", function()
      local L = clock.localtime
      local start = utc { year = 2026, month = 1, day = 1, hour = 0 }
      for h = 0, 2 * 366 * 24, 7 do
        local x = start + h * 3600 + 1234
        if ny.strftime("%Y-%m-%d %H:%M:%S", x) ~= L.strftime("%Y-%m-%d %H:%M:%S", x) then
          t.eq(ny.strftime("%Y-%m-%d %H:%M:%S", x), L.strftime("%Y-%m-%d %H:%M:%S", x), "at " .. x)
          return
        end
      end
      for _, expr in ipairs({ "0 7 * * SUN", "30 2 * * *", "30 1 * * *", "*/20 * * * *", "0 0 1 * *", "15 3 * 3,11 *" }) do
        local s = assert(cron.parse(expr))
        local a, b = start, start
        for _ = 1, 400 do
          a, b = cron.next(s, a, ny), cron.next(s, b, L)
          if a ~= b then t.eq(a, b, expr); return end
        end
      end
    end)
  end
end
