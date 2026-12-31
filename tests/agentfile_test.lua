local agentfile = require("rex_agent_scheduler.agentfile")

return function(t)
  t.group("agentfile")
  local home = os.getenv("HOME")

  t.test("a full file", function()
    local a = assert(agentfile.parse(table.concat({
      "---",
      'schedule: "0 7 * * SUN"     # cron, local time',
      "agent: claude --permission-mode auto",
      "dir: ~/github",
      "timeout: 1h30m",
      "missed: skip",
      "notify: always",
      "notify_command: ~/bin/notify.sh",
      "idle: 20m",
      "description: 'Weekly # deps'",
      "",
      "# a comment",
      "---",
      "",
      "You are the weekly dependency agent.",
      "",
      "Second paragraph.",
      "",
    }, "\n"), "repo-updates"))
    t.eq(a.name, "repo-updates")
    t.eq(a.schedule, "0 7 * * SUN")
    t.eq(a.agent, "claude --permission-mode auto")
    t.eq(a.preset, "claude")
    t.eq(a.dir, home .. "/github")
    t.eq(a.timeout, 5400)
    t.eq(a.idle, 1200)
    t.eq(a.missed, "skip")
    t.eq(a.notify, "always")
    t.eq(a.notify_command, home .. "/bin/notify.sh")
    t.eq(a.description, "Weekly # deps", "a # inside quotes is kept")
    t.eq(a.prompt, "You are the weekly dependency agent.\n\nSecond paragraph.")
    t.ok(a.cron and a.cron.hour[7], "schedule is parsed")
  end)

  t.test("defaults", function()
    local a = assert(agentfile.parse("---\nschedule: '@daily'\n---\nDo it.\n", "x"))
    t.eq(a.agent, "claude")
    t.eq(a.dir, home)
    t.eq(a.timeout, 7200)
    t.eq(a.idle, 600)
    t.eq(a.missed, "once")
    t.eq(a.notify, "failure")
    t.eq(a.notify_command, nil)
    t.eq(a.keep_screen, true)
    t.eq(a.tz, nil)
  end)

  t.test("retries, overlap and jitter", function()
    local a = assert(agentfile.parse(
      "---\nschedule: '@daily'\nretries: 2\nretry_delay: 90s\noverlap: replace\njitter: 5m\n---\nHi\n", "x"))
    t.eq(a.retries, 2)
    t.eq(a.retry_delay, 90)
    t.eq(a.overlap, "replace")
    t.eq(a.jitter, 300)
    local d = assert(agentfile.parse("---\nschedule: '@daily'\n---\nHi\n", "x"))
    t.eq(d.retries, 0); t.eq(d.retry_delay, 600); t.eq(d.overlap, "skip"); t.eq(d.jitter, 0)
    t.fails("retries must be a whole number", agentfile.parse("---\nschedule: '@daily'\nretries: 11\n---\nHi\n", "x"))
    t.fails("retries must be a whole number", agentfile.parse("---\nschedule: '@daily'\nretries: -1\n---\nHi\n", "x"))
    t.fails("overlap must be one of replace, skip",
      agentfile.parse("---\nschedule: '@daily'\noverlap: queue\n---\nHi\n", "x"))
    t.fails("jitter: bad duration", agentfile.parse("---\nschedule: '@daily'\njitter: soon\n---\nHi\n", "x"))
  end)

  t.test("missed_within and precheck", function()
    local a = assert(agentfile.parse(
      "---\nschedule: '@daily'\nmissed_within: 2h\nprecheck: test -d .git && git fetch -q\n---\nHi\n", "x"))
    t.eq(a.missed_within, 7200)
    t.eq(a.precheck, "test -d .git && git fetch -q", "an unquoted command is kept whole")
    local d = assert(agentfile.parse("---\nschedule: '@daily'\n---\nHi\n", "x"))
    t.eq(d.missed_within, nil, "unset: missed runs are caught up however late")
    t.eq(d.precheck, nil)
    t.eq(assert(agentfile.parse("---\nschedule: '@daily'\nmissed_within: 90\n---\nHi\n", "x")).missed_within,
      5400, "a bare number is minutes")
    t.eq(assert(agentfile.parse("---\nschedule: '@daily'\nprecheck: ''\n---\nHi\n", "x")).precheck, nil)
    t.fails("missed_within: bad duration",
      agentfile.parse("---\nschedule: '@daily'\nmissed_within: a while\n---\nHi\n", "x"))
    t.fails("missed_within must be longer than 0",
      agentfile.parse("---\nschedule: '@daily'\nmissed_within: 0\n---\nHi\n", "x"))
    t.fails("missed_within has no effect with missed: skip",
      agentfile.parse("---\nschedule: '@daily'\nmissed: skip\nmissed_within: 1h\n---\nHi\n", "x"))
  end)

  t.test("keep_screen", function()
    t.eq(assert(agentfile.parse("---\nschedule: '@daily'\nkeep_screen: false\n---\nHi\n", "x")).keep_screen, false)
    t.fails("keep_screen must be one of false, true", agentfile.parse("---\nschedule: '@daily'\nkeep_screen: no\n---\nHi\n", "x"))
  end)

  t.test("CRLF line endings", function()
    local a = assert(agentfile.parse("---\r\nschedule: 0 7 * * *\r\n---\r\nHi\r\n", "x"))
    t.eq(a.schedule, "0 7 * * *")
    t.eq(a.prompt, "Hi")
  end)

  t.test("errors", function()
    t.fails("must start with a --- line", agentfile.parse("schedule: x\n", "x"))
    t.fails("no closing --- line", agentfile.parse("---\nschedule: @daily\n", "x"))
    t.fails("x.md:2: unknown key \"schedul\"", agentfile.parse("---\nschedul: @daily\n---\nHi\n", "x"))
    t.fails("schedule is required", agentfile.parse("---\nagent: claude\n---\nHi\n", "x"))
    t.fails("want 5 fields", agentfile.parse("---\nschedule: 0 7 *\n---\nHi\n", "x"))
    t.fails("missed must be one of once, skip", agentfile.parse("---\nschedule: '@daily'\nmissed: all\n---\nHi\n", "x"))
    t.fails("bad time zone", agentfile.parse("---\nschedule: '@daily'\ntz: ../etc/passwd\n---\nHi\n", "x"))
    t.eq(assert(agentfile.parse("---\nschedule: '@daily'\ntz: Europe/London\n---\nHi\n", "x")).tz, "Europe/London")
    t.fails("prompt", agentfile.parse("---\nschedule: '@daily'\n---\n\n", "x"))
    t.fails("timeout: bad duration", agentfile.parse("---\nschedule: '@daily'\ntimeout: 2 hours\n---\nHi\n", "x"))
    t.fails("set twice", agentfile.parse("---\nschedule: '@daily'\nschedule: '@hourly'\n---\nHi\n", "x"))
    t.fails("unterminated quote", agentfile.parse("---\nschedule: \"@daily\n---\nHi\n", "x"))
    t.fails("expected \"key: value\"", agentfile.parse("---\njust words\n---\nHi\n", "x"))
    t.fails("the name must be", agentfile.parse("---\nschedule: '@daily'\n---\nHi\n", "bad name"))
  end)

  t.test("durations", function()
    t.eq(agentfile.duration("90"), 5400, "bare number is minutes")
    t.eq(agentfile.duration("45s"), 45)
    t.eq(agentfile.duration("2h"), 7200)
    t.eq(agentfile.duration("1d2h"), 93600)
    t.fails("bad duration", agentfile.duration("2x"))
    t.fails("empty duration", agentfile.duration(""))
  end)

  t.test("presets", function()
    t.eq(agentfile.preset("claude"), "claude")
    t.eq(agentfile.preset("/usr/local/bin/claude --model opus"), "claude")
    t.eq(agentfile.preset("codex exec --full-auto"), "codex")
    t.eq(agentfile.preset("gemini -p"), "gemini")
    t.eq(agentfile.preset("opencode run"), "opencode")
    t.eq(agentfile.preset("~/bin/my-agent.sh --flag"), "command")
  end)

  t.test("a harness in its interactive form is an error", function()
    local a, err = agentfile.parse("---\nschedule: '@daily'\nagent: opencode\n---\nDo it.\n", "x")
    t.eq(a, nil)
    t.ok(err:find("agent: OpenCode only exits when done", 1, true), err)
    t.ok(agentfile.parse("---\nschedule: '@daily'\nagent: opencode run\n---\nDo it.\n", "x"))
  end)
end
