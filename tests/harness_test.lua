local harness = require("rex_agent_scheduler.harness")

return function(t)
  t.group("harness")

  t.test("words", function()
    t.eq(table.concat(harness.words([[a 'b c' "d \"e\"" f\ g  {prompt}]]), "|"), [[a|b c|d "e"|f g|{prompt}]])
    t.eq(#harness.words("   "), 0)
  end)

  t.test("detect", function()
    t.eq(harness.detect("/opt/bin/pi -p"), "pi")
    t.eq(harness.detect("cursor-agent -p --force"), "cursor-agent")
    t.eq(harness.detect("'kiro-cli' chat --no-interactive"), "kiro-cli")
    t.eq(harness.detect("sh -c 'opencode run'"), "command")
  end)

  t.test("every example passes its own check", function()
    for _, h in ipairs(harness.LIST) do
      local ok, err = harness.check(h.example)
      t.ok(ok, h.name .. ": " .. tostring(err))
    end
  end)

  t.test("interactive forms are errors", function()
    for _, cmd in ipairs({ "codex", "codex --full-auto", "gemini", "opencode", "agent --force", "copilot",
      "amp", "pi", "qwen", "droid", "goose run", "goose -t", "crush", "kilo", "kiro-cli chat", "aider",
      "grok --always-approve", "omp", "kimi", "vibe --auto-approve", "auggie" }) do
      local ok, err = harness.check(cmd)
      t.ok(not ok and err:find("run-once form", 1, true), cmd .. " should fail: " .. tostring(err))
    end
  end)

  t.test("an option that takes the prompt must be last, unless {prompt} says where", function()
    local ok, err = harness.check("gemini -p --yolo")
    t.ok(not ok and err:find("put -p last", 1, true), tostring(err))
    t.ok(harness.check("gemini --yolo -p"))
    t.ok(harness.check("gemini -p {prompt} --yolo"))
    t.ok(harness.check("aider -m {prompt} --yes-always"))
    t.ok(harness.check("pi -p --model x"), "pi's -p takes no value")
    t.ok(harness.check("auggie --print --show-cost"), "auggie's --print takes no value")
    for _, cmd in ipairs({ "grok -p --always-approve", "kimi -p --model x", "vibe -p --auto-approve" }) do
      t.ok(not harness.check(cmd), cmd .. " should fail: -p takes the prompt")
    end
  end)

  t.test("every harness links its docs", function()
    local names = {}
    for _, h in ipairs(harness.LIST) do
      t.ok(type(h.docs) == "string" and h.docs:match("^https://%S+$"), h.name .. " has no docs link")
      t.ok(h.label and h.example and h.example:match("^%S+") == h.name, h.name .. ": label and example")
      t.ok(not names[h.name], h.name .. " is listed twice")
      names[h.name] = true
    end
  end)

  t.test("claude and unknown commands are never checked", function()
    t.ok(harness.check("claude"))
    t.ok(harness.check("~/bin/my-agent.sh"))
  end)
end
