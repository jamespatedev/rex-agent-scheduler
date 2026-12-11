-- Settings shared by the scheduler and the actions, and loading the agent files.

local agentfile = require("rex_agent_scheduler.agentfile")
local store = require("rex_agent_scheduler.store")

local M = {}

M.SESSION_LABEL = "scheduled-agents"

function M.default_agents_dir()
  local base = os.getenv("XDG_CONFIG_HOME")
  if not base or base == "" then base = (os.getenv("HOME") or "") .. "/.config" end
  return base .. "/rex/agents"
end

-- opts: { agents_dir?, state_dir?, session?, server? }; repo: this repository's directory.
function M.build(opts, repo)
  opts = opts or {}
  local function nonempty(v) return v ~= nil and v ~= "" and v or nil end
  return {
    repo = repo,
    agents_dir = agentfile.expand_home(nonempty(opts.agents_dir) or M.default_agents_dir()),
    state_dir = agentfile.expand_home(nonempty(opts.state_dir) or store.default_dir()),
    session_label = nonempty(opts.session) or M.SESSION_LABEL,
    server = nonempty(opts.server),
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
