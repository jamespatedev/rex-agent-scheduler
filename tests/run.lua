-- Unit tests. Run with any Rex server (they only use a temporary directory):
--
--   TZ=America/New_York rex do tests/run.lua
--
-- The daylight-saving tests need TZ=America/New_York and are skipped otherwise.

local src = debug.getinfo(1, "S").source:gsub("^@", "")
local repo = src:match("^(.*)/tests/[^/]+$") or "."
package.path = repo .. "/?.lua;" .. repo .. "/tests/?.lua;" .. package.path

local t = require("testlib")
require("clock_test")(t)
require("cron_test")(t)
require("agentfile_test")(t)
require("harness_test")(t)
require("store_test")(t)
require("missed_test")(t)
require("precheck_test")(t, repo)
require("panel_test")(t)

local passed, failed = t.summary()
print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then rex.stop(1) end
