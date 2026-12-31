-- The precheck, through the real run wrapper (bin/rex-agent-run) with a stand-in agent, then folded like the
-- scheduler does.
local store = require("rex_agent_scheduler.store")
local runner = require("rex_agent_scheduler.runner")

return function(t, repo)
  t.group("precheck")
  local tmp = assert(store.sh("mktemp -d"), "mktemp"):gsub("%s+$", "")
  -- macOS's mktemp gives /var/...; the wrapper's pwd says /private/var/...
  tmp = assert(store.sh('cd "$1" && pwd -P', tmp)):gsub("%s+$", "")
  local wrapper = repo .. "/bin/rex-agent-run"
  local work = tmp .. "/work"
  store.mkdir(work)
  local agent_script = tmp .. "/agent.sh"
  store.write(agent_script, '#!/bin/sh\nprintf "%s|%s" "$(pwd)" "$1" > "$RAN"\n')
  store.sh('chmod +x "$1"', agent_script)

  -- Runs the wrapper for agent `name` with this precheck and returns the agent's state and the run's folder.
  local function run(name, precheck)
    local st = store.agent(tmp, name)
    st.ensure()
    local now = os.time()
    local id = store.new_run_id(now)
    local dir = st.run_dir(id)
    store.mkdir(dir)
    store.write(dir .. "/prompt.md", "the prompt\n")
    local vars = {
      NAME = name, RUN_ID = id, AGENT = agent_script, PRESET = "command", TIMEOUT = 60, IDLE = 60,
      PROMPT_FILE = dir .. "/prompt.md", STARTED_AT = now, KEEP_SCREEN = "true", PRECHECK = precheck,
    }
    local lines = {}
    for k, v in pairs(vars) do lines[#lines + 1] = k .. "=" .. store.shq(tostring(v)) end
    store.write(dir .. "/run.vars", table.concat(lines, "\n") .. "\n")
    store.write(dir .. "/run.json", rex.json.encode({ run_id = id, trigger = "schedule", started_at = now,
      scheduled_for = now, attempt = 1 }))
    st.set_current(id)
    local r = assert(rex.exec({ wrapper, dir }, {
      cwd = work,
      env = { REX_BLOCK = false, REX_AGENT_TTY = "/dev/null", REX_AGENT_POLL = "1", SHELL = "true",
        RAN = tmp .. "/" .. name .. ".ran", CHECK_SEES = "visible" },
    }))
    return st, dir, r
  end

  t.test("a failing precheck: the agent isn't started; failed, reason precheck, output tail", function()
    local st, dir = run("pre-fail",
      'echo "dir=$(pwd) env=$CHECK_SEES prompt=$PROMPT"; for i in 1 2 3 4 5 6; do echo "line $i"; done; exit 4')
    t.eq(store.exists(tmp .. "/pre-fail.ran"), false, "agent not started")
    local result = store.parse_kv(store.read(dir .. "/result"))
    t.eq(result.status, "failed")
    t.eq(result.exit_code, "4")
    t.eq(result.reason, "precheck")
    t.eq(result.message, "precheck exited with status 4: line 2 line 3 line 4 line 5 line 6", "the last 5 lines")
    local out = store.read(dir .. "/precheck.txt") or ""
    t.ok(out:find("dir=" .. work .. " env=visible prompt=the prompt", 1, true),
      "runs in the run's directory and environment: " .. out)

    -- Folded with notify: failure and no retries: one notification, and the reason is in the history.
    local note = tmp .. "/notified"
    local script = tmp .. "/notify.sh"
    store.write(script, "#!/bin/sh\nprintf '%s|%s' \"$1\" \"$REX_AGENT_EXIT_CODE\" > " .. note .. "\n")
    store.sh('chmod +x "$1"', script)
    local e = runner.fold({ state_dir = tmp }, "pre-fail",
      { name = "pre-fail", notify = "failure", notify_command = script, retries = 0 })
    t.eq(e.status, "failed")
    t.eq(e.reason, "precheck")
    t.eq(st.history()[1].reason, "precheck", "kept in runs.jsonl")
    local got
    for _ = 1, 20 do
      got = store.read(note)
      if got then break end
      rex.sleep(0.1)
    end
    t.eq(got, "pre-fail: failed|4")
  end)

  t.test("a failing precheck is retried like any failure", function()
    local st = run("pre-retry", "exit 1")
    local e = runner.fold({ state_dir = tmp }, "pre-retry",
      { name = "pre-retry", notify = "failure", retries = 2, retry_delay = 60 })
    t.eq(e.reason, "precheck")
    t.ok(e.retry_at, "a retry is due")
    local r = st.retry()
    t.ok(r, "retry recorded")
    t.eq(tonumber(r.attempt), 2)
  end)

  t.test("a passing precheck: the agent runs as usual", function()
    local _, dir, r = run("pre-ok", "echo all good")
    t.eq(store.read(tmp .. "/pre-ok.ran"), work .. "|the prompt", "agent ran in dir with the prompt")
    local result = store.parse_kv(store.read(dir .. "/result"))
    t.eq(result.status, "done")
    t.eq(result.reason, "")
    t.ok(r.stdout:find("all good", 1, true), "precheck output shown in the tab")
  end)

  t.test("no precheck: the agent runs", function()
    local _, dir = run("pre-none", "")
    t.eq(store.exists(dir .. "/precheck.txt"), false)
    t.eq(store.parse_kv(store.read(dir .. "/result")).status, "done")
  end)

  store.sh('rm -rf -- "$1"', tmp)
end
