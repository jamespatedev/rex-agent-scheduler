local missed = require("rex_agent_scheduler.missed")

return function(t)
  t.group("missed")
  local GRACE = 300
  local slot = t.at(2026, 12, 14, 7, 0)
  local function agent(over)
    local a = { name = "m", missed = "once" }
    for k, v in pairs(over or {}) do a[k] = v end
    return a
  end

  t.test("a slot seen within the grace period isn't missed", function()
    t.eq(missed.decide(agent(), slot, 1, slot + 60, slot, GRACE), nil)
    t.eq(missed.decide(agent { missed_within = 60 }, slot, 1, slot + GRACE, slot, GRACE), nil,
      "not even when missed_within is shorter")
    t.eq(missed.decide(agent(), slot, 1, slot + 400, slot + 200, GRACE), nil, "measured from slot + jitter")
  end)

  t.test("missed: once without missed_within runs however late", function()
    local action, why = missed.decide(agent(), slot, 1, slot + 30 * 86400, slot, GRACE)
    t.eq(action, "run")
    t.ok(why:find("missed the run due", 1, true), why)
  end)

  t.test("missed: skip skips", function()
    local action, why = missed.decide(agent { missed = "skip" }, slot, 1, slot + 600, slot, GRACE)
    t.eq(action, "skip")
    t.ok(why:find("(missed: skip)", 1, true), why)
  end)

  t.test("missed_within: runs inside the window, skips past it", function()
    local a = agent { missed_within = 7200 }
    t.eq((missed.decide(a, slot, 1, slot + 3600, slot, GRACE)), "run", "1h late")
    t.eq((missed.decide(a, slot, 1, slot + 7200, slot, GRACE)), "run", "exactly at the edge")
    local action, why = missed.decide(a, slot, 1, slot + 7201, slot, GRACE)
    t.eq(action, "skip", "just past")
    t.ok(why:find("past missed_within (2h00m)", 1, true), why)
    t.ok(why:find("2h00m late", 1, true), why)
  end)

  t.test("missed_within with several missed slots looks at the latest only", function()
    -- An hourly agent, off for a day: 24 slots passed, the latest 30 min ago. The older ones don't matter.
    local a = agent { missed_within = 3600 }
    local action, why = missed.decide(a, slot, 24, slot + 1800, slot, GRACE)
    t.eq(action, "run")
    t.ok(why:find("missed 24 runs, the last due", 1, true), why)
    action, why = missed.decide(a, slot, 24, slot + 5400, slot, GRACE)
    t.eq(action, "skip", "the latest is 90 min old")
    t.ok(why:find("missed 24 runs", 1, true) and why:find("past missed_within (1h00m)", 1, true), why)
  end)

  t.test("the window is measured from the slot, not slot + jitter", function()
    local a = agent { missed_within = 3600 }
    -- Jitter 50 min: ready at 07:50; seen at 08:10 is 20 min past ready (missed) and 70 min past the slot.
    t.eq((missed.decide(a, slot, 1, slot + 4200, slot + 3000, GRACE)), "skip")
  end)
end
