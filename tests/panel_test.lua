local clock = require("rex_agent_scheduler.clock")
local panel = require("rex_agent_scheduler.panel")
local status = require("rex_agent_scheduler.status")

return function(t)
  t.group("status and panel")
  local now = t.at(2026, 12, 14, 10, 0)

  local function agent(name, extra)
    local s = { name = name, schedule = "0 7 * * *", paused = false, next_run = now + 3600, next_run_text = "Mon 11:00" }
    for k, v in pairs(extra or {}) do s[k] = v end
    return s
  end
  local function ov(agents, errors, running)
    return { agents = agents, errors = errors or {}, scheduler = { running = running ~= false, last_tick = now } }
  end

  t.test("panel options", function()
    local config = require("rex_agent_scheduler.config")
    local cfg = config.build({}, "/repo")
    t.eq(cfg.panel, true)
    t.eq(cfg.panel_kind, "auto")
    t.eq(cfg.plugin, "/repo/bin/rex-agents-plugin")
    cfg = config.build({ panel = false }, "/repo")
    t.eq(cfg.panel, false)
    t.eq(cfg.panel_kind, "auto")
    cfg = config.build({ panel = "false" }, "/repo") -- from the scheduler's arguments
    t.eq(cfg.panel, false)
    cfg = config.build({ panel = "shell" }, "/repo")
    t.eq(cfg.panel, true)
    t.eq(cfg.panel_kind, "shell")
    t.eq(config.build({ panel_kind = "plugin" }, "/repo").panel_kind, "plugin")
    t.eq(config.build({ panel = "shell", panel_kind = "plugin" }, "/repo").panel_kind, "shell")
  end)

  t.test("panel tab label", function()
    local runner = require("rex_agent_scheduler.runner")
    t.eq(runner.panel_label("error"), "≡ Agents ✗")
    t.eq(runner.panel_label("working"), "≡ Agents …")
    t.eq(runner.panel_label("idle"), "≡ Agents")
    for _, l in ipairs({ "≡ Agents", "≡ Agents ✗", "≡ Agents …" }) do t.eq(runner.is_panel_label(l), true) end
    for _, l in ipairs({ "≡ Agentsx", "≡ Agent", "nightly", "" }) do t.eq(runner.is_panel_label(l), false) end
    t.eq(runner.is_panel_label(nil), false)
  end)

  t.test("agent states", function()
    t.eq(status.agent_state(agent("a")), "new")
    t.eq(status.agent_state(agent("a", { last = { status = "done" } })), "ok")
    t.eq(status.agent_state(agent("a", { last = { status = "timeout" } })), "failed")
    t.eq(status.agent_state(agent("a", { last = { status = "failed" }, retry = { at = now + 60 } })), "retrying")
    t.eq(status.agent_state(agent("a", { last = { status = "failed" }, paused = true })), "paused")
    t.eq(status.agent_state(agent("a", { last = { status = "failed" }, running = { started_at = now } })), "running")
  end)

  t.test("a skipped slot doesn't hide a failure", function()
    local store = require("rex_agent_scheduler.store")
    local cron = require("rex_agent_scheduler.cron")
    local tmp = assert(store.sh("mktemp -d"), "mktemp"):gsub("%s+$", "")
    local st = store.agent(tmp, "a")
    st.append { run_id = "1", status = "failed", started_at = now - 120, ended_at = now - 100, duration = 20 }
    st.append { run_id = "2-skipped", status = "skipped", started_at = now - 60, ended_at = now - 60, duration = 0 }
    local s = status.summary({ state_dir = tmp }, { name = "a", schedule = "* * * * *",
      cron = assert(cron.parse("* * * * *")) }, now)
    t.eq(s.last.status, "failed")
    t.eq(s.skipped_at, now - 60)
    t.eq(status.agent_state(s), "failed")
    store.sh('rm -rf "$1"', tmp)
  end)

  t.test("health", function()
    local h = status.health(ov { agent("a", { last = { status = "done" } }), agent("b", { next_run = now + 600, next_run_text = "Mon 10:10" }) }, now)
    t.eq(h.state, "idle")
    t.eq(h.msg, "2 agents, all well; next: b, Mon 10:10")
    h = status.health(ov { agent("a", { running = { started_at = now } }), agent("b") }, now)
    t.eq(h.state, "working")
    t.eq(h.msg, "Running: a")
    h = status.health(ov({ agent("a", { last = { status = "failed" } }), agent("b", { running = { started_at = now } }),
      agent("c", { last = { status = "interrupted" } }) }, { "x.md: bad" }), now)
    t.eq(h.state, "error")
    t.eq(h.msg, "2 of 3 failed: a, c; 1 agent file has an error")
    h = status.health(ov({ agent("a") }, {}, false), now)
    t.eq(h.state, "error")
    t.eq(h.msg, "The scheduler isn't running")
    t.eq(status.health(ov {}, now).msg, "No agents")
  end)

  t.test("fit and width", function()
    t.eq(panel.width("abc"), 3)
    t.eq(panel.width("a…b"), 3)
    t.eq(panel.fit("abcdef", 4), "abc…")
    t.eq(panel.fit("ab", 4, true), "ab  ")
    t.eq(panel.fit("é€xyz", 3), "é€…")
    t.eq(panel.fit("a\tb\nc", 10), "a b c")
  end)

  t.test("base64 and reports", function()
    t.eq(panel.b64(""), "")
    t.eq(panel.b64("f"), "Zg==")
    t.eq(panel.b64("fo"), "Zm8=")
    t.eq(panel.b64("foo"), "Zm9v")
    t.eq(panel.b64("2 of 3 failed: a"), "MiBvZiAzIGZhaWxlZDogYQ==")
    t.eq(panel.report("idle", "foo"), "\27]7501;state=idle:app=rex-agent-scheduler:msg=Zm9v\27\\")
    t.eq(panel.report("error", "foo", "a", "a"),
      "\27]7501;state=error:app=rex-agent-scheduler:id=a:title=YQ==:msg=Zm9v\27\\")
    t.eq(panel.record_id("repo-updates.v2"), "repo-updates.v2")
    t.eq(panel.record_id(string.rep("x", 40)), string.rep("x", 32))
  end)

  t.test("short times", function()
    local c = clock.localtime
    t.eq(panel.short_time(t.at(2026, 12, 14, 14, 5), c, now), "14:05")
    t.eq(panel.short_time(t.at(2026, 12, 15, 7, 0), c, now), "tomorrow 07:00")
    t.eq(panel.short_time(t.at(2026, 12, 13, 7, 0), c, now), "yesterday 07:00")
    t.eq(panel.short_time(t.at(2026, 12, 19, 7, 0), c, now), "Sat 07:00")
    t.eq(panel.short_time(t.at(2026, 12, 28, 7, 0), c, now), "Dec 28 07:00")
    t.eq(panel.short_time(t.at(2027, 1, 2, 7, 0), c, now), "Jan 2 07:00")
  end)

  t.test("rows", function()
    local r = panel.row(agent("a", { last = { status = "done", ended_at = now - 7200, duration = 840 } }), nil, now)
    t.eq(r.cells[2], "11:00 (in 60m)")
    t.eq(r.cells[3], "")
    t.eq(r.cells[4], "done 2h ago · 14m")
    t.eq(r.colors[4], "green")
    t.eq(r.msg, "done 08:00")
    r = panel.row(agent("a", { last = { status = "failed", ended_at = now - 60, duration = 30, exit_code = 2 } }),
      nil, now)
    t.eq(r.cells[4], "failed just now · 30s · exit 2")
    t.eq(r.colors[1], "red")
    t.eq(r.msg, "failed 09:59")
    r = panel.row(agent("a", { running = { started_at = now - 720 } }), nil, now)
    t.eq(r.cells[3], "running 12m")
    t.eq(r.msg, "running since 09:48")
    r = panel.row(agent("a", { paused = true, next_run = nil }), nil, now)
    t.eq(r.cells[2], "paused")
    t.eq(r.cells[4], "no runs yet")
    t.eq(r.msg, "paused")
    t.eq(panel.row(agent("a", { next_run = t.at(2026, 12, 15, 7, 0) }), nil, now).cells[2], "tomorrow 07:00")
    t.eq(panel.row(agent("a", { next_run = now + 30 }), nil, now).cells[2], "10:00 (in <1m)")
    r = panel.row(agent("a", { retry = { at = now + 600, attempt = 2, of = 3 }, last = { status = "failed",
      ended_at = now - 60, duration = 5 } }), nil, now)
    t.eq(r.cells[3], "retry 2/3 at 10:10")
  end)

  t.test("render fits the screen", function()
    local agents = {}
    for i = 1, 30 do agents[i] = agent(string.format("agent-%02d", i), { last = { status = "done", ended_at = now } }) end
    local o = ov(agents, { "/x/bad.md: schedule: bad" })
    local rows = {}
    for i, s in ipairs(o.agents) do rows[i] = panel.row(s, nil, now) end
    for _, size in ipairs { { 80, 24 }, { 120, 50 }, { 40, 12 }, { 200, 10 } } do
      local lines = panel.render({ health = status.health(o, now), scheduler = o.scheduler, rows = rows,
        errors = o.errors, detail = { title = "agent-20", lines = { "one", "two" } }, now = now },
        { width = size[1], height = size[2], selected = 20, color = false })
      t.eq(#lines, math.max(8, size[2]), "lines at " .. size[1] .. "x" .. size[2])
      local shown = false
      for _, l in ipairs(lines) do
        t.ok(panel.width(l) <= math.max(20, size[1]), string.format("line wider than %d: %q", size[1], l))
        if l:find("› agent-20", 1, true) then shown = true end
      end
      t.ok(shown, "the selected row is in view at " .. size[1] .. "x" .. size[2])
      t.ok(lines[#lines]:find("q quit", 1, true) or size[1] < 80, "the keys are on the last line at " .. size[1])
    end
  end)
end
