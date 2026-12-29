-- Settings shared by the scheduler and the actions, and loading the agent files.

local agentfile = require("rex_agent_scheduler.agentfile")
local clock = require("rex_agent_scheduler.clock")
local store = require("rex_agent_scheduler.store")

local M = {}

M.SESSION_LABEL = "scheduled-agents"

function M.default_agents_dir()
  local base = os.getenv("XDG_CONFIG_HOME")
  if not base or base == "" then base = (os.getenv("HOME") or "") .. "/.config" end
  return base .. "/rex/agents"
end

-- opts: { agents_dir?, state_dir?, session?, server?, max_parallel?, panel?, panel_kind? }; repo: this repository's
-- directory. panel: false (don't open the status panel when the scheduler starts), "shell" (open the shell panel,
-- even when the plugin is built), else open it. panel_kind: "plugin" or "shell", which setup{} works out; left out,
-- the plugin's panel is used when Rex offers it.
function M.build(opts, repo)
  opts = opts or {}
  local function nonempty(v) return v ~= nil and v ~= "" and v or nil end
  return {
    repo = repo,
    agents_dir = agentfile.expand_home(nonempty(opts.agents_dir) or M.default_agents_dir()),
    state_dir = agentfile.expand_home(nonempty(opts.state_dir) or store.default_dir()),
    session_label = nonempty(opts.session) or M.SESSION_LABEL,
    server = nonempty(opts.server),
    max_parallel = math.max(0, math.floor(tonumber(opts.max_parallel) or 0)), -- 0: no limit
    panel = opts.panel ~= false and opts.panel ~= "false", -- open the status panel when the scheduler starts
    panel_kind = (opts.panel == "shell" and "shell") or nonempty(opts.panel_kind) or "auto",
    plugin = repo .. "/bin/rex-agents-plugin", -- the panel as a block plugin, once built (see README.md)
    wrapper = repo .. "/bin/rex-agent-run",
    starter = repo .. "/bin/rex-agent-scheduler-start",
    scheduler = repo .. "/scheduler.lua",
  }
end

-- Paths of the agent files, sorted.
function M.agent_paths(cfg)
  local out = store.sh('for f in "$1"/*.md; do [ -f "$f" ] && printf "%s\\n" "$f"; done; true', cfg.agents_dir) or ""
  local paths = {}
  for p in out:gmatch("[^\n]+") do paths[#paths + 1] = p end
  table.sort(paths)
  return paths
end

-- Returns agents (a list, by name), by_name, and errors (a list of messages, one per file that didn't parse).
function M.load_agents(cfg)
  local agents, by_name, errors = {}, {}, {}
  for _, path in ipairs(M.agent_paths(cfg)) do
    local a, err = agentfile.read(path)
    if a then
      -- The agent's time zone: its own (tz:), else the process's local time.
      local c, cerr = clock.get(a.tz)
      if not c then a, err = nil, string.format("%s: tz: %s", path, cerr) else a.clock = c end
    end
    if a then
      agents[#agents + 1] = a
      by_name[a.name] = a
    else
      errors[#errors + 1] = err
    end
  end
  return agents, by_name, errors
end

-- The directory this file's repository is in (rex_agent_scheduler/config.lua -> repo).
function M.repo_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  local dir = path:match("^(.*)/rex_agent_scheduler/[^/]+$")
  return dir
end

return M
