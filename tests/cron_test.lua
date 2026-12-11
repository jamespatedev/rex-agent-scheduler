local cron = require("rex_agent_scheduler.cron")

return function(t)
  local at = t.at
  t.group("cron")

  local function nxt(expr, after)
    local s = assert(cron.parse(expr))
    return cron.next(s, after)
  end

  t.test("parse errors", function()
    t.fails("want 5 fields", cron.parse("* * *"))
    t.fails("minute: 60 is out of range 0-59", cron.parse("60 * * * *"))
    t.fails("day of week: 8 is out of range", cron.parse("* * * * 8"))
    t.fails("runs backwards", cron.parse("5-1 * * * *"))
    t.fails("bad step", cron.parse("*/0 * * * *"))
    t.fails("month: \"FOO\" is not a number or name", cron.parse("* * * FOO *"))
    t.fails("empty list item", cron.parse("1,,2 * * * *"))
    t.fails("schedule: missing", cron.parse(nil))
    t.fails("hour: \"MON\" is not a number", cron.parse("0 MON * * *"))
  end)

  t.test("weekly on Sunday at 07:00", function()
    t.eq(nxt("0 7 * * SUN", at(2026, 12, 10, 12, 0)), at(2026, 12, 13, 7, 0))
    t.eq(nxt("0 7 * * 0", at(2026, 12, 10, 12, 0)), at(2026, 12, 13, 7, 0), "0 is Sunday")
    t.eq(nxt("0 7 * * 7", at(2026, 12, 10, 12, 0)), at(2026, 12, 13, 7, 0), "7 is Sunday")
    -- Exactly at the slot: the next one is a week later (strictly after).
    t.eq(nxt("0 7 * * SUN", at(2026, 12, 13, 7, 0)), at(2026, 12, 20, 7, 0))
    t.eq(nxt("0 7 * * sun", at(2026, 12, 13, 6, 59)), at(2026, 12, 13, 7, 0), "names in any case")
  end)

  t.test("steps, ranges and lists", function()
    t.eq(nxt("*/15 * * * *", at(2026, 12, 10, 10, 7)), at(2026, 12, 10, 10, 15))
    t.eq(nxt("*/15 * * * *", at(2026, 12, 10, 10, 45)), at(2026, 12, 10, 11, 0))
    t.eq(nxt("5/20 * * * *", at(2026, 12, 10, 10, 26)), at(2026, 12, 10, 10, 45))
    t.eq(nxt("0 9-17/4 * * *", at(2026, 12, 10, 13, 1)), at(2026, 12, 10, 17, 0))
    t.eq(nxt("0 9 * * mon-fri", at(2026, 12, 11, 10, 0)), at(2026, 12, 14, 9, 0), "Fri -> Mon")
    t.eq(nxt("0 9 * jan-mar 1,3", at(2026, 12, 11, 10, 0)), at(2027, 1, 4, 9, 0))
    t.eq(nxt("30 23 31 * *", at(2026, 11, 1, 0, 0)), at(2026, 12, 31, 23, 30), "skips 30-day November")
  end)

  t.test("seconds in `after` are ignored", function()
    t.eq(nxt("* * * * *", at(2026, 12, 10, 10, 7) + 59), at(2026, 12, 10, 10, 8))
  end)

  t.test("day of month OR day of week when both are set", function()
    -- Fri 2026-12-11 matches the weekday even though it isn't the 13th.
    t.eq(nxt("0 0 13 * FRI", at(2026, 12, 10, 1, 0)), at(2026, 12, 11, 0, 0))
    t.eq(nxt("0 0 13 * FRI", at(2026, 12, 11, 1, 0)), at(2026, 12, 13, 0, 0))
    t.eq(nxt("0 0 13 * *", at(2026, 12, 10, 1, 0)), at(2026, 12, 13, 0, 0), "day of month only")
    t.eq(nxt("0 0 * * FRI", at(2026, 12, 12, 1, 0)), at(2026, 12, 18, 0, 0), "weekday only")
    -- As in Vixie cron and cronie, a field starting with * (here */2) counts as unrestricted: Fridays only.
    t.eq(nxt("0 0 */2 * FRI", at(2026, 12, 11, 1, 0)), at(2026, 12, 18, 0, 0), "*/2 counts as *")
  end)

  t.test("shorthands", function()
    t.eq(nxt("@daily", at(2026, 12, 10, 10, 0)), at(2026, 12, 11, 0, 0))
    t.eq(nxt("@hourly", at(2026, 12, 10, 10, 0)), at(2026, 12, 10, 11, 0))
    t.eq(nxt("@weekly", at(2026, 12, 10, 10, 0)), at(2026, 12, 13, 0, 0))
    t.eq(nxt("@monthly", at(2026, 12, 10, 10, 0)), at(2027, 1, 1, 0, 0))
    t.eq(nxt("@yearly", at(2026, 12, 10, 10, 0)), at(2027, 1, 1, 0, 0))
    t.eq(nxt("  @Daily  ", at(2026, 12, 10, 10, 0)), at(2026, 12, 11, 0, 0))
  end)

  t.test("rare and impossible dates", function()
    t.eq(nxt("0 0 29 2 *", at(2026, 12, 10, 0, 0)), at(2028, 2, 29, 0, 0))
    t.eq(nxt("0 0 30 2 *", at(2026, 12, 10, 0, 0)), nil, "30 February")
  end)

  t.test("upcoming", function()
    local s = assert(cron.parse("0 7 * * SUN"))
    local u = cron.upcoming(s, at(2026, 12, 10, 12, 0), 3)
    t.eq(#u, 3)
    t.eq(u[3], at(2026, 12, 27, 7, 0))
  end)

  t.test("due: missed slots", function()
    local s = assert(cron.parse("0 7 * * SUN"))
    local slot, n = cron.due(s, at(2026, 12, 13, 6, 0), at(2026, 12, 13, 6, 59))
    t.eq(slot, nil, "not due yet")
    t.eq(n, 0)
    slot, n = cron.due(s, at(2026, 12, 13, 6, 0), at(2026, 12, 13, 7, 0))
    t.eq(slot, at(2026, 12, 13, 7, 0), "due on the minute")
    t.eq(n, 1)
    -- Off for three weeks: three slots passed, the latest is reported.
    slot, n = cron.due(s, at(2026, 12, 12, 0, 0), at(2027, 1, 1, 9, 0))
    t.eq(slot, at(2026, 12, 27, 7, 0))
    t.eq(n, 3)
    -- Counting stops at max, but the latest slot is still found.
    local every = assert(cron.parse("* * * * *"))
    slot, n = cron.due(every, at(2026, 12, 1, 0, 0), at(2026, 12, 10, 0, 0) + 30, 50)
    t.eq(n, 50)
    t.eq(slot, at(2026, 12, 10, 0, 0))
    slot, n = cron.due(s, 0, at(2027, 1, 1, 9, 0))
    t.eq(slot, at(2026, 12, 27, 7, 0), "weekly, last handled in 1970")
    t.eq(n, 1000)
  end)

  local zone = os.date("%Z", at(2026, 7, 1, 12, 0))
  if zone == "EDT" then
    t.test("DST: a time that doesn't exist is skipped that day", function()
      -- 2027-03-14 02:00 EST jumps to 03:00 EDT.
      t.eq(nxt("30 2 * * *", at(2027, 3, 13, 3, 0)), at(2027, 3, 15, 2, 30))
      t.eq(nxt("0 3 * * *", at(2027, 3, 14, 0, 0)), at(2027, 3, 14, 3, 0))
      t.eq(nxt("*/30 * * * *", at(2027, 3, 14, 1, 45)), at(2027, 3, 14, 3, 0), "01:45 EST -> 03:00 EDT")
    end)
    t.test("DST: a time that happens twice runs once", function()
      -- 2026-11-01 02:00 EDT goes back to 01:00 EST, so 01:30 happens twice.
      local first = nxt("30 1 * * *", at(2026, 11, 1, 0, 0))
      t.eq(os.date("%H:%M %Z", first), "01:30 EDT")
      t.eq(nxt("30 1 * * *", first), at(2026, 11, 2, 1, 30), "not again at 01:30 EST")
      -- Hourly is wall-clock: 01:00 EDT, then (01:00 EST is skipped as a repeat) 02:00 EST.
      local one = nxt("0 * * * *", at(2026, 11, 1, 0, 30))
      t.eq(os.date("%H:%M %Z", one), "01:00 EDT")
      t.eq(os.date("%H:%M %Z", nxt("0 * * * *", one)), "02:00 EST")
    end)
  else
    print("skipping the DST tests: run with TZ=America/New_York (local zone here: " .. tostring(zone) .. ")")
  end
end
