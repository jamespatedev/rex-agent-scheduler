local store = require("rex_agent_scheduler.store")
local runner = require("rex_agent_scheduler.runner")

return function(t)
  t.group("store")
  local tmp = assert(store.sh("mktemp -d"), "mktemp"):gsub("%s+$", "")
  local now = os.time()

  t.test("last, paused, current", function()
    local a = store.agent(tmp, "one")
    t.eq(a.last(), nil)
    a.set_last(1234567890)
    t.eq(a.last(), 1234567890)
    t.eq(a.paused(), false)
    a.pause(now)
    t.eq(a.paused(), true)
    a.resume()
    t.eq(a.paused(), false)
    t.eq(a.current(), nil)
    a.set_current("20261211T070000-0001")
    t.eq(a.current(), "20261211T070000-0001")
    a.set_current(nil)
    t.eq(a.current(), nil)
  end)

  t.test("run ids", function()
    local id = store.new_run_id(t.at(2026, 12, 11, 7, 0))
    t.ok(id:match("^20261211T070000%-%d%d%d%d$"), "id " .. id)
    t.eq(store.run_time(id), t.at(2026, 12, 11, 7, 0))
  end)

  t.test("shq and parse_kv", function()
    t.eq(store.shq("it's"), [['it'\''s']])
    local kv = store.parse_kv("status=done\nexit_code=0\nmessage=a=b c\n\njunk line\n")
    t.eq(kv.status, "done")
    t.eq(kv.exit_code, "0")
    t.eq(kv.message, "a=b c")
  end)

  t.test("prune keeps the last 30 runs within 90 days", function()
    local a = store.agent(tmp, "prune")
    a.ensure()
    -- 40 runs, a day apart, the oldest 100 days ago; each with a folder.
    for i = 1, 40 do
      local started = now - (100 - i + 1) * 86400
      local id = store.new_run_id(started)
      store.mkdir(a.run_dir(id))
      a.append({ run_id = id, started_at = started, status = "done" })
    end
    -- The current run's folder (not in history yet) and a fresh stray folder are kept.
    local cur = store.new_run_id(now - 3 * 86400) .. "x"
    store.mkdir(a.run_dir(cur))
    a.set_current(cur)
    local fresh = store.new_run_id(now)
    store.mkdir(a.run_dir(fresh))
    local dropped, removed = a.prune(now)
    local h = a.history()
    t.eq(#h, 30, "kept")
    t.eq(dropped, 10, "dropped from history")
    t.eq(removed, 10, "folders removed")
    t.ok(h[1].started_at >= now - 90 * 86400, "oldest kept is within 90 days")
    local listing = store.sh('ls -1 "$1" | wc -l', a.dir .. "/runs"):gsub("%s", "")
    t.eq(listing, "32", "30 kept + current + fresh")
  end)

  t.test("prune drops runs older than 90 days even when there are few", function()
    local a = store.agent(tmp, "old")
    a.append({ run_id = store.new_run_id(now - 91 * 86400), started_at = now - 91 * 86400, status = "done" })
    a.append({ run_id = store.new_run_id(now - 1 * 86400), started_at = now - 1 * 86400, status = "failed" })
    a.prune(now)
    local h = a.history()
    t.eq(#h, 1)
    t.eq(h[1].status, "failed")
  end)

  t.group("runner.fold")

  t.test("a finished run goes into history", function()
    local cfg = { state_dir = tmp }
    local a = store.agent(tmp, "fold")
    a.ensure()
    local id = store.new_run_id(now - 600)
    local dir = a.run_dir(id)
    store.mkdir(dir)
    store.write(dir .. "/run.json", rex.json.encode({ run_id = id, trigger = "schedule", started_at = now - 600,
      scheduled_for = now - 600, window_id = "window:x", block_id = "block:y", session_id = "session:z" }))
    store.write(dir .. "/result", "status=failed\nexit_code=3\nended_at=" .. (now - 60) ..
      "\nmessage=exited with status 3\nagent_session=\n")
    store.write(dir .. "/screen.txt", "last screen\n")
    a.set_current(id)
    local e = runner.fold(cfg, "fold", nil, now)
    t.ok(e, "folded")
    t.eq(a.current(), nil, "current cleared")
    local h = a.history()
    t.eq(#h, 1)
    t.eq(h[1].status, "failed")
    t.eq(h[1].exit_code, 3)
    t.eq(h[1].duration, 540)
    t.eq(h[1].trigger, "schedule")
    t.eq(h[1].window_id, "window:x")
    t.eq(h[1].screen, dir .. "/screen.txt")
    t.eq(h[1].agent_session, nil)
    t.eq(runner.fold(cfg, "fold", nil, now), nil, "nothing more to fold")
  end)

  t.test("a run still going is left alone; a dead one is interrupted", function()
    local cfg = { state_dir = tmp }
    local a = store.agent(tmp, "dead")
    a.ensure()
    local id = store.new_run_id(now - 600)
    local dir = a.run_dir(id)
    store.mkdir(dir)
    store.write(dir .. "/run.json", rex.json.encode({ run_id = id, started_at = now - 600 }))
    -- Our own shell's pid is alive while it runs: use a long sleep's.
    local h = assert(rex.exec.start({ "sleep", "30" }))
    store.write(dir .. "/pid", tostring(h.pid) .. "\n")
    a.set_current(id)
    t.eq(runner.fold(cfg, "dead", nil, now), nil, "alive: not folded")
    h:kill()
    h:wait(5)
    local e = runner.fold(cfg, "dead", nil, now)
    t.ok(e, "folded once the wrapper is gone")
    t.eq(e.status, "interrupted")
  end)

  t.test("notify_command runs on failure", function()
    local cfg = { state_dir = tmp }
    local a = store.agent(tmp, "notify")
    a.ensure()
    local out = tmp .. "/notified"
    local script = tmp .. "/notify.sh"
    store.write(script, "#!/bin/sh\nprintf '%s|%s|%s\\n' \"$1\" \"$2\" \"$REX_AGENT_STATUS\" > " .. out .. "\n")
    store.sh('chmod +x "$1"', script)
    local id = store.new_run_id(now - 60)
    store.mkdir(a.run_dir(id))
    store.write(a.run_dir(id) .. "/result", "status=timeout\nended_at=" .. now .. "\nmessage=timed out\n")
    a.set_current(id)
    runner.fold(cfg, "notify", { name = "notify", notify = "failure", notify_command = script }, now)
    local got
    for _ = 1, 20 do
      got = store.read(out)
      if got then break end
      rex.sleep(0.1)
    end
    t.eq(got, "notify: timeout|timed out|timeout\n")
  end)

  store.sh('rm -rf -- "$1"', tmp)
end
