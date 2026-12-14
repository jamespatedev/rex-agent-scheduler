-- The status panel: what it shows (built from status.overview) and how it's laid out. panel.lua (the script the
-- panel's tab runs on each refresh) gathers the data and prints render()'s lines; nothing here talks to Rex.

local clock = require("rex_agent_scheduler.clock")
local status = require("rex_agent_scheduler.status")

local M = {}

local SGR = {
  reset = "\27[0m", bold = "\27[1m", dim = "\27[2m", rev = "\27[7m",
  red = "\27[31m", green = "\27[32m", yellow = "\27[33m", cyan = "\27[36m",
}
M.SGR = SGR

-- Columns a string takes (UTF-8 characters; every one is taken as one column).
function M.width(s)
  local n = 0
  for i = 1, #s do
    local b = s:byte(i)
    if b < 128 or b >= 192 then n = n + 1 end
  end
  return n
end

-- s cut to w columns (ending in "…" when cut), then padded with spaces to w when pad is set.
function M.fit(s, w, pad)
  s = tostring(s or ""):gsub("[%c]", " ")
  if w <= 0 then return "" end
  if M.width(s) > w then
    local out, n, i = {}, 0, 1
    while i <= #s and n < w - 1 do
      local b = s:byte(i)
      local len = b < 128 and 1 or b < 224 and 2 or b < 240 and 3 or 4
      out[#out + 1] = s:sub(i, i + len - 1)
      n, i = n + 1, i + len
    end
    s = table.concat(out) .. "…"
  end
  if pad then s = s .. string.rep(" ", w - M.width(s)) end
  return s
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

function M.b64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local q = {}
    for k = 3, 0, -1 do
      local v = math.floor(n / 64 ^ k) % 64
      q[#q + 1] = B64:sub(v + 1, v + 1)
    end
    if not b then q[3], q[4] = "=", "=" elseif not c then q[4] = "=" end
    out[#out + 1] = table.concat(q)
  end
  return table.concat(out)
end

-- One Program Status report (OSC 7501). id: a child record (nil for the panel's own); title: its label.
function M.report(state, msg, id, title)
  local parts = { "state=" .. state, "app=rex-agent-scheduler" }
  if id then parts[#parts + 1] = "id=" .. id end
  if title then parts[#parts + 1] = "title=" .. M.b64(M.fit(title, 120)) end
  if msg then parts[#parts + 1] = "msg=" .. M.b64(M.fit(msg, 500)) end
  return "\27]7501;" .. table.concat(parts, ":") .. "\27\\"
end

-- An agent's name as a record id ([A-Za-z0-9_.+-], at most 32).
function M.record_id(name)
  return (name:gsub("[^%w_.+-]", "_"):sub(1, 32))
end

-- (Not os.date's %a and %b: Rex's Lua doesn't give the right names.)
local DAYS = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

local function day_number(c, t)
  local d = c.date(t)
  return math.floor(clock.timegm { year = d.year, month = d.month, day = d.day, hour = 12 } / 86400)
end

-- A time, short, in the agent's zone: "14:00", "tomorrow 07:00", "Sun 07:00", "Dec 28 07:00".
function M.short_time(t, c, now)
  c = c or clock.localtime
  local days = day_number(c, t) - day_number(c, now)
  local hm = c.strftime("%H:%M", t)
  if days == 0 then return hm end
  if days == 1 then return "tomorrow " .. hm end
  if days == -1 then return "yesterday " .. hm end
  local d = c.date(t)
  if days > 0 and days < 7 then return DAYS[d.wday] .. " " .. hm end
  return MONTHS[d.month] .. " " .. d.day .. " " .. hm
end

local function duration(s)
  if not s then return nil end
  return (require("rex_agent_scheduler.runner").fmt_duration(s))
end

local LAST_COLOR = { done = "green", failed = "red", timeout = "red", interrupted = "red" }

-- The table's cells for one agent summary s (status.summary), with the agent's clock c.
function M.row(s, c, now)
  local state = status.agent_state(s)
  local next_text, now_text, now_color = "", "", nil
  if s.paused then
    next_text, now_text, now_color = "paused", "paused", "dim"
  elseif s.next_run then
    next_text = M.short_time(s.next_run, c, now)
    if s.next_run - now < 43200 then next_text = next_text .. " (" .. status.ago_until(s.next_run, now) .. ")" end
  else
    next_text = "never"
  end
  if s.running then
    now_text = "running " .. duration(math.max(0, now - (s.running.started_at or now)))
    now_color = "yellow"
  elseif state == "retrying" then
    now_text = string.format("retry %d/%d at %s", s.retry.attempt or 2, s.retry.of or 2,
      M.short_time(s.retry.at or now, c, now))
    now_color = "yellow"
  end
  local last_text, last_color = "no runs yet", "dim"
  if s.last then
    local bits = { s.last.status, status.ago(s.last.ended_at, now) }
    local d = duration(s.last.duration)
    if d and s.last.status ~= "skipped" then bits[#bits + 1] = "· " .. d end
    if s.last.status == "failed" and s.last.exit_code then bits[#bits + 1] = "· exit " .. s.last.exit_code end
    last_text, last_color = table.concat(bits, " "), LAST_COLOR[s.last.status] or "dim"
  end
  -- For the agent's Program Status record: absolute times, so it changes only when something happens.
  local msg
  if s.running then
    msg = "running since " .. M.short_time(s.running.started_at or now, c, now)
  elseif state == "retrying" then
    msg = now_text
  elseif s.paused then
    msg = "paused"
  elseif s.last then
    msg = string.format("%s %s%s", s.last.status, M.short_time(s.last.ended_at or now, c, now),
      s.last.message and s.last.message ~= "" and (": " .. s.last.message) or "")
  else
    msg = s.next_run and ("first run " .. M.short_time(s.next_run, c, now)) or "no runs"
  end
  return {
    name = s.name,
    state = state,
    msg = msg,
    cells = { s.name, next_text, now_text, last_text },
    colors = { state == "failed" and "red" or nil, s.paused and "dim" or nil, now_color, last_color },
  }
end

local HEAD = { "AGENT", "NEXT RUN", "NOW", "LAST RUN" }

M.KEYS = "↑↓ move  enter tab  r run  p pause  h history  n next  v screen  e edit  q quit"

-- The panel's lines. data: { health = {state, msg}, scheduler = {running, last_tick}, rows = {M.row...},
-- errors = {..}, detail = {title, lines = {..}}, note, now, version }; opts: { width, height, selected, color }.
function M.render(data, opts)
  local W = math.max(20, opts.width or 80)
  local H = math.max(8, opts.height or 24)
  local color = opts.color ~= false
  local function paint(name, s)
    if not color or not name or s == "" then return s end
    return SGR[name] .. s .. SGR.reset
  end
  local lines = {}
  local function add(s) lines[#lines + 1] = s end

  -- Title and the scheduler's state.
  local right = data.scheduler.running and "scheduler running" or "scheduler NOT running"
  right = right .. " · " .. os.date("%H:%M", data.now)
  local title = "Scheduled agents"
  right = M.fit(right, W - #title - 1)
  add(paint("bold", title) .. string.rep(" ", math.max(1, W - #title - M.width(right)))
    .. paint(data.scheduler.running and "dim" or "red", right))
  local hc = data.health.state == "error" and "red" or data.health.state == "working" and "yellow" or "green"
  add(paint(hc, M.fit(data.health.msg, W)))
  add("")

  -- The table: the name column as wide as the longest name (at most 28), then next run and now; the last run
  -- gets the rest. On a narrow screen the middle columns shrink first.
  local nw = #HEAD[1]
  for _, r in ipairs(data.rows) do nw = math.max(nw, M.width(r.cells[1])) end
  local widths = { math.min(nw, 28), 16, 18, 0 }
  local function rest() return W - 2 - 3 - widths[1] - widths[2] - widths[3] end
  for _, i in ipairs { 3, 2, 1 } do
    if rest() < 16 then widths[i] = math.max(8, widths[i] - (16 - rest())) end
  end
  widths[4] = math.max(0, rest())
  local function line(cells, colors, selected)
    local parts = {}
    for i = 1, 4 do
      local cell = M.fit(cells[i], widths[i], true)
      parts[i] = selected and cell or paint(colors and colors[i], cell)
    end
    local s = (selected and "› " or "  ") .. table.concat(parts, " ")
    if selected and color then s = SGR.rev .. s .. SGR.reset end
    return s
  end
  add(paint("dim", line(HEAD)))

  -- Below the table: errors, the detail pane, the note and the keys. The table gets what's left (at least 3 rows),
  -- scrolled to keep the selected row in view.
  local below = {}
  if #data.errors > 0 then
    below[#below + 1] = ""
    below[#below + 1] = paint("red", #data.errors == 1 and "1 agent file has an error:"
      or string.format("%d agent files have errors:", #data.errors))
    for _, e in ipairs(data.errors) do below[#below + 1] = paint("red", "  " .. M.fit(e, W - 2)) end
  end
  local footer = {}
  if data.note and data.note ~= "" then footer[#footer + 1] = paint("cyan", M.fit(data.note, W)) end
  footer[#footer + 1] = paint("dim", M.fit(M.KEYS, W))

  local n = #data.rows
  local room = H - #lines - #below - #footer - 1
  -- Leave the detail pane a few lines when there's room for at least 3 rows besides.
  local table_rows = math.max(1, math.min(n, room - 4 >= 3 and room - 4 or room))
  if n == 0 then
    add(paint("dim", "  No agents yet: add a .md file to the agents folder."))
  else
    local sel = math.max(1, math.min(opts.selected or 1, n))
    local first = math.max(1, math.min(sel - math.floor(table_rows / 2), n - table_rows + 1))
    for i = first, math.min(n, first + table_rows - 1) do
      add(line(data.rows[i].cells, data.rows[i].colors, i == sel))
    end
    if table_rows < n then add(paint("dim", string.format("  (%d of %d; ↑↓ to scroll)", table_rows, n))) end
  end
  for _, s in ipairs(below) do add(s) end

  -- The detail pane, in what's left.
  local left = H - #lines - #footer - 1
  if data.detail and left >= 3 then
    add("")
    add(paint("bold", M.fit(data.detail.title, W)))
    for i, s in ipairs(data.detail.lines) do
      if i > left - 2 then break end
      add(M.fit(s, W))
    end
  end
  while #lines > H - #footer do table.remove(lines) end -- a short screen: cut from the bottom of the body
  while #lines < H - #footer do add("") end
  for _, s in ipairs(footer) do add(s) end
  return lines
end

return M
