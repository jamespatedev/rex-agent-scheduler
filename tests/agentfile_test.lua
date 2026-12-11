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
    t.fails("tz isn't supported yet", agentfile.parse("---\nschedule: '@daily'\ntz: UTC\n---\nHi\n", "x"))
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
    t.eq(agentfile.preset("~/bin/my-agent.sh --flag"), "command")
  end)
end
