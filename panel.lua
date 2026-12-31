-- panel.lua: draws the status panel once. Both panels run it on each refresh and key: bin/rex-agents-panel (in a
-- terminal tab) and bin/rex-agents-plugin (the panel as a Rex block type, cmd/rex-agents-plugin):
--
--   rex do panel.lua tmp=DIR [agents_dir=...] [state_dir=...] [width=80] [height=24] [selected=1]
--     [view=details|history|next] [label=1]
--
-- It prints the screen and reports the agents' combined health as Program Status (OSC 7501), on the panel's own
-- record and one record per agent, only when it changes. It leaves the panel's state in DIR: names (one line per
-- agent: name, paused 0/1, file, last run's screen, its tab's session and window, tab-separated), status and records (what was last reported). DIR/note
-- holds a line to show under the table (the result of the last key).
--
-- label=1 (the plugin panel, whose Program Status Rex doesn't keep): the panel's tab label carries the health
-- instead ("≡ Agents ✗" on an error, "≡ Agents …" while a run is going), set only when it changes (DIR/label).

local src = debug.getinfo(1, "S").source:gsub("^@", "")
local repo = rex.args.repo or src:match("^(.*)/[^/]+$") or "."
package.path = repo .. "/?.lua;" .. package.path

local config = require("rex_agent_scheduler.config")
local cron = require("rex_agent_scheduler.cron")
local panel = require("rex_agent_scheduler.panel")
local runner = require("rex_agent_scheduler.runner")
local status = require("rex_agent_scheduler.status")
local store = require("rex_agent_scheduler.store")

local cfg = config.build(rex.args, repo)
local tmp = rex.args.tmp or error("tmp= is required", 0)
local view = rex.args.view or "details"
local now = os.time()

local agents, _, errors = config.load_agents(cfg)
local ov = status.overview(cfg, now, agents, errors)
local health = status.health(ov, now)

local rows = {}
-- The table is in the server's time zone, so its times line up; the detail pane uses the agent's own.
for i, s in ipairs(ov.agents) do rows[i] = panel.row(s, nil, now) end
local sel = math.max(1, math.min(tonumber(rex.args.selected) or 1, #rows))

-- The selected agent, in more detail.
local detail = nil
local a, s = agents[sel], ov.agents[sel]
if a then
  local function when(t) return cron.format(t, a.clock) or "?" end
  local lines = {}
  if view == "history" then
    local hist = store.agent(cfg.state_dir, a.name).history()
    for i = #hist, 1, -1 do
      local e = hist[i]
      lines[#lines + 1] = string.format("%-26s %-11s %6s  %-8s %s", when(e.started_at), e.status or "?",
        e.status == "skipped" and "" or runner.fmt_duration(e.duration), e.trigger or "", e.message or "")
    end
    if #lines == 0 then lines[1] = "No runs yet." end
    detail = { title = a.name .. ": history, newest first (v: the last run's screen)", lines = lines }
  elseif view == "next" then
    for _, t in ipairs(cron.upcoming(a.cron, now, 20, a.clock)) do
      lines[#lines + 1] = string.format("%-26s %s", when(t), status.ago_until(t, now))
    end
    detail = { title = a.name .. ": upcoming runs (" .. a.schedule .. ")" .. (s.paused and ", paused" or ""),
      lines = lines }
  else
    lines[#lines + 1] = "Schedule  " .. a.schedule .. (a.tz and ("  (" .. a.tz .. ")") or "  (the server's time zone)")
    lines[#lines + 1] = "Next run  " .. s.next_run_text
    lines[#lines + 1] = "Command   " .. a.agent
    lines[#lines + 1] = "Folder    " .. a.dir
    lines[#lines + 1] = "File      " .. a.path
    if s.last then
      local l = s.last
      lines[#lines + 1] = string.format("Last run  %s, %s%s%s", l.status, when(l.ended_at),
        (l.attempt or 1) > 1 and string.format(", attempt %d", l.attempt) or "",
        l.message and l.message ~= "" and (": " .. l.message) or "")
    end
    if s.retry then lines[#lines + 1] = "Retry     attempt " .. (s.retry.attempt or 2) .. " at " .. when(s.retry.at) end
    detail = { title = a.name .. (a.description and a.description ~= "" and (": " .. a.description) or ""),
      lines = lines }
  end
end

local lines = panel.render({
  health = health, scheduler = ov.scheduler, rows = rows, errors = ov.errors, detail = detail,
  note = store.trim(store.read(tmp .. "/note") or ""), now = now,
-- One column short of the screen: a line that fills the last column leaves the cursor waiting to wrap, and clearing
-- to the end of the line from there erases that column.
}, { width = (tonumber(rex.args.width) or 80) - 1, height = tonumber(rex.args.height), selected = sel })

-- For the keys: each agent's name, whether it's paused, its file and its last run's screen.
local names = {}
for i, x in ipairs(ov.agents) do
  local screen = ""
  if x.last and x.last.run_id then
    local p = store.agent(cfg.state_dir, x.name).run_dir(x.last.run_id) .. "/screen.txt"
    if store.exists(p) then screen = p end
  end
  -- The latest run's tab: the current run's, else the last one that had a tab.
  local st, info = store.agent(cfg.state_dir, x.name), nil
  if st.current() then
    local raw = store.read(st.run_dir(st.current()) .. "/run.json")
    info = raw and rex.json.decode(raw)
  end
  if not info then
    local hist = st.history()
    for j = #hist, 1, -1 do
      if hist[j].window_id then info = hist[j]; break end
    end
  end
  info = info or {}
  names[i] = table.concat({ x.name, x.paused and "1" or "0", agents[i].path, screen, info.session_id or "",
    info.window_id or "" }, "\t")
end
store.write(tmp .. "/names", table.concat(names, "\n") .. (#names > 0 and "\n" or ""))

-- Program Status, only what changed: the panel's own record, then one per agent (cleared when the agent goes).
local out = {}
local root = panel.report(health.state, health.msg)
if root ~= store.read(tmp .. "/status") then
  out[#out + 1] = root
  store.write(tmp .. "/status", root)
end
local AGENT_STATE = { running = "working", failed = "error" }
local before = {}
for line in (store.read(tmp .. "/records") or ""):gmatch("[^\n]+") do
  local id, rep = line:match("^(%S+) (.*)$")
  if id then before[id] = rep end
end
local recs, now_ids = {}, {}
for i, x in ipairs(ov.agents) do
  local id = panel.record_id(x.name)
  local state = status.agent_state(x)
  local rep = panel.report(AGENT_STATE[state] or "idle", rows[i].msg, id, x.name)
  if before[id] ~= rep then out[#out + 1] = rep end
  recs[#recs + 1] = id .. " " .. rep
  now_ids[id] = true
end
for id in pairs(before) do
  if not now_ids[id] then out[#out + 1] = "\27]7501;state=clear:id=" .. id .. "\27\\" end
end
store.write(tmp .. "/records", table.concat(recs, "\n") .. "\n")

if tostring(rex.args.label) == "1" then
  local want = runner.panel_label(health.state)
  if want ~= store.read(tmp .. "/label") then
    local session, window = runner.find_panel(cfg)
    if window and rex.call("session.set_window_label", { session_id = session, window_id = window, label = want }) then
      store.write(tmp .. "/label", want)
    end
  end
end

io.write(table.concat(out), "\27[H", table.concat(lines, "\27[K\r\n"), "\27[K\27[J")
io.stdout:flush()
