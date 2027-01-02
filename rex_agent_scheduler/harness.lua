-- Coding-agent harnesses the scheduler knows, picked by the first word of the `agent` command (without its
-- directory).
--
-- Every agent gets the prompt as its last argument, unless the command has a `{prompt}` or `{prompt_file}` word,
-- which is replaced instead. Claude is special: it runs interactively and the scheduler ends the run when Claude
-- reports (Program Status) that it finished its turn. Every other harness has to exit when it's done, so it must
-- run in its run-once (headless) form; a harness started in its interactive interface would never exit and the run
-- would time out. `check` catches that for the harnesses below.
--
-- Each entry: `needs`, groups of words of which the command must contain at least one each; a group with
-- `last = true` is an option that takes the prompt as its value, so it must be the command's last word (or the
-- command must have a `{prompt}` word). `example` is shown in errors and the README. `docs` is the tool's page for
-- its run-once mode (or CLI reference): check the flags there when a tool changes; `tests/check-harness-docs.sh`
-- checks that every page still loads. Flags as of each tool's docs, January 2027.

local M = {}

M.LIST = {
  { name = "claude", label = "Claude Code", example = "claude --permission-mode auto",
    docs = "https://code.claude.com/docs/en/cli-reference" },
  { name = "codex", label = "Codex CLI", example = "codex exec --sandbox workspace-write",
    docs = "https://learn.chatgpt.com/docs/non-interactive-mode",
    needs = { { "exec" } } },
  { name = "agy", label = "Antigravity CLI", example = "agy --dangerously-skip-permissions -p",
    docs = "https://antigravity.google/docs/cli/headless/",
    needs = { { "-p", "--print", "--prompt", last = true } } },
  { name = "gemini", label = "Gemini CLI", example = "gemini --yolo -p",
    docs = "https://geminicli.com/docs/cli/headless/",
    needs = { { "-p", "--prompt", last = true } } },
  { name = "opencode", label = "OpenCode", example = "opencode run --auto",
    docs = "https://opencode.ai/docs/cli/",
    needs = { { "run" } } },
  { name = "agent", label = "Cursor CLI", example = "agent --force -p",
    docs = "https://cursor.com/docs/cli/headless",
    needs = { { "-p", "--print" } } },
  { name = "cursor-agent", label = "Cursor CLI", example = "cursor-agent --force -p",
    docs = "https://cursor.com/docs/cli/headless",
    needs = { { "-p", "--print" } } },
  { name = "grok", label = "Grok Build", example = "grok --always-approve -p",
    docs = "https://docs.grok.com/build/cli/headless-scripting",
    needs = { { "-p", "--single", last = true } } },
  { name = "copilot", label = "GitHub Copilot CLI", example = "copilot --allow-all-tools -p",
    docs = "https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-programmatic-reference",
    needs = { { "-p", "--prompt", last = true } } },
  { name = "amp", label = "Amp", example = "amp --dangerously-allow-all -x",
    docs = "https://ampcode.com/docs/cli/execute-mode",
    needs = { { "-x", "--execute", last = true } } },
  { name = "pi", label = "Pi", example = "pi -p",
    docs = "https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/cli.md",
    needs = { { "-p", "--print" } } },
  { name = "omp", label = "oh-my-pi", example = "omp -p",
    docs = "https://github.com/can1357/oh-my-pi/blob/main/docs/cli-reference.md",
    needs = { { "-p", "--print" } } },
  { name = "qwen", label = "Qwen Code", example = "qwen --yolo -p",
    docs = "https://qwenlm.github.io/qwen-code-docs/en/users/features/headless",
    needs = { { "-p", "--prompt" } } },
  { name = "kimi", label = "Kimi Code CLI", example = "kimi -p",
    docs = "https://moonshotai.github.io/kimi-code/en/reference/kimi-command.html",
    needs = { { "-p", "--prompt", last = true } } },
  { name = "vibe", label = "Mistral Vibe", example = "vibe --auto-approve -p",
    docs = "https://docs.mistral.ai/vibe/code/cli/work-with-cli",
    needs = { { "-p", "--prompt", last = true } } },
  { name = "droid", label = "Factory Droid", example = "droid exec --auto medium",
    docs = "https://docs.factory.com/droid-exec/overview",
    needs = { { "exec" } } },
  { name = "goose", label = "Goose", example = "goose run -t",
    docs = "https://goose-docs.ai/docs/guides/running-tasks",
    needs = { { "run" }, { "-t", "--text", last = true } } },
  { name = "crush", label = "Crush", example = "crush run",
    docs = "https://github.com/charmbracelet/crush/releases/tag/v0.50.0",
    needs = { { "run" } } },
  { name = "kilo", label = "Kilo CLI", example = "kilo run --auto",
    docs = "https://kilo.ai/docs/code-with-ai/platforms/cli-reference",
    needs = { { "run" } } },
  { name = "kiro-cli", label = "Kiro CLI", example = "kiro-cli chat --no-interactive --trust-all-tools",
    docs = "https://kiro.dev/docs/cli/headless/",
    needs = { { "--no-interactive" } } },
  { name = "auggie", label = "Auggie CLI", example = "auggie --print",
    docs = "https://docs.augmentcode.com/cli/reference",
    needs = { { "-p", "--print" } } },
  -- With a prompt, cline runs once unless it has -i or --tui, so there's no flag to need.
  { name = "cline", label = "Cline CLI", example = "cline --yolo",
    docs = "https://docs.cline.bot/cli/cli-reference" },
  { name = "aider", label = "Aider", example = "aider --yes-always --message",
    docs = "https://aider.chat/docs/scripting.html",
    needs = { { "-m", "--message", last = true } } },
}

M.BY_NAME = {}
for _, h in ipairs(M.LIST) do M.BY_NAME[h.name] = h end

-- Splits a command into words like sh does for quotes and backslashes (no expansions).
function M.words(cmd)
  local words, cur, i, n, inword = {}, {}, 1, #cmd, false
  while i <= n do
    local c = cmd:sub(i, i)
    if c == "'" then
      local j = cmd:find("'", i + 1, true) or (n + 1)
      cur[#cur + 1] = cmd:sub(i + 1, j - 1); inword = true; i = j
    elseif c == '"' then
      local j = i + 1
      while j <= n and cmd:sub(j, j) ~= '"' do
        if cmd:sub(j, j) == "\\" then j = j + 1 end
        j = j + 1
      end
      cur[#cur + 1] = cmd:sub(i + 1, j - 1):gsub('\\(["\\$`])', "%1"); inword = true; i = j
    elseif c == "\\" then
      cur[#cur + 1] = cmd:sub(i + 1, i + 1); inword = true; i = i + 1
    elseif c:match("%s") then
      if inword then words[#words + 1] = table.concat(cur); cur, inword = {}, false end
    else
      cur[#cur + 1] = c; inword = true
    end
    i = i + 1
  end
  if inword then words[#words + 1] = table.concat(cur) end
  return words
end

-- The harness name for a command ("claude", "opencode", ...), or "command" for anything else.
function M.detect(cmd)
  local first = M.words(cmd)[1] or ""
  first = first:match("([^/]+)$") or first
  return M.BY_NAME[first] and first or "command"
end

-- Checks that a known harness runs in its run-once form. Returns true, or nil and a message.
function M.check(cmd)
  local h = M.BY_NAME[M.detect(cmd)]
  if not h or not h.needs then return true end
  local words = M.words(cmd)
  local has, placeholder = {}, false
  for i = 2, #words do
    has[words[i]] = i
    if words[i] == "{prompt}" or words[i] == "{prompt_file}" then placeholder = true end
  end
  for _, group in ipairs(h.needs) do
    local at
    for _, w in ipairs(group) do at = at or has[w] end
    if not at then
      return nil, string.format("%s only exits when done in its run-once form; use e.g. %q (the prompt is added "
        .. "as the last argument), or the run will time out", h.label, h.example)
    end
    if group.last and not placeholder and at ~= #words then
      return nil, string.format("%s takes the prompt as the value of %s, so put %s last (e.g. %q) or put {prompt} "
        .. "where the prompt goes", h.label, words[at], words[at], h.example)
    end
  end
  return true
end

return M
