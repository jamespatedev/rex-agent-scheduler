-- What to do with a slot that came due while the scheduler wasn't running (the server was down or asleep).
--
-- A slot is missed when it is more than `grace` seconds old when the scheduler first sees it. Only the latest
-- passed slot counts (cron.due returns it and how many passed): a missed run is caught up at most once. It is run
-- (missed: once) unless the agent has missed_within and the slot is older than that, or missed: skip; then it is
-- recorded as skipped.

local cron = require("rex_agent_scheduler.cron")
local runner = require("rex_agent_scheduler.runner")

local M = {}

-- a: the parsed agent; slot: the latest passed slot; n: how many slots passed since the last one handled;
-- seen_at: when the scheduler first saw it ready (now, or when it started waiting for a place); ready: slot plus
-- jitter. Returns nil when the slot isn't missed (run it as scheduled), or "run" or "skip", and why.
function M.decide(a, slot, n, seen_at, ready, grace)
  if seen_at - ready <= grace then return nil end
  local due = cron.format(slot, a.clock) or "?"
  local why
  if n == 1 then
    why = string.format("missed the run due %s while the scheduler wasn't running", due)
  else
    why = string.format("missed %s runs, the last due %s, while the scheduler wasn't running",
      n >= 1000 and "1000+" or tostring(n), due)
  end
  if a.missed == "skip" then return "skip", why .. " (missed: skip)" end
  local age = seen_at - slot
  if a.missed_within and age > a.missed_within then
    return "skip", string.format("%s; %s late, past missed_within (%s)", why, runner.fmt_duration(age),
      runner.fmt_duration(a.missed_within))
  end
  return "run", why
end

return M
