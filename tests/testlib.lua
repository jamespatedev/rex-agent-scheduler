-- A minimal test harness.
local M = {}
local passed, failed = 0, 0
local group = ""

function M.group(name) group = name end

local function show(v)
  if type(v) == "number" and v > 1e9 then return string.format("%d (%s)", v, os.date("%Y-%m-%d %H:%M %Z", v)) end
  if type(v) == "string" then return string.format("%q", v) end
  return tostring(v)
end

function M.test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
  else
    failed = failed + 1
    print(string.format("FAIL %s: %s\n     %s", group, name, tostring(err)))
  end
end

function M.eq(got, want, what)
  if got ~= want then
    error(string.format("%s: got %s, want %s", what or "value", show(got), show(want)), 2)
  end
end

function M.ok(v, what)
  if not v then error((what or "expected a true value"), 2) end
  return v
end

-- Expects fn's first result to be nil and its error to contain `pattern` (plain text).
function M.fails(pattern, v, err)
  if v ~= nil then error("expected an error containing " .. show(pattern) .. ", got a result", 2) end
  if not tostring(err):find(pattern, 1, true) then
    error(string.format("error %s doesn't contain %s", show(err), show(pattern)), 2)
  end
end

function M.at(y, mo, d, h, mi)
  return os.time { year = y, month = mo, day = d, hour = h or 0, min = mi or 0, sec = 0 }
end

function M.summary() return passed, failed end

return M
