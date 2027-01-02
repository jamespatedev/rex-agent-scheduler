# rex-agent-scheduler

[![Test](https://github.com/jamespatedev/rex-agent-scheduler/actions/workflows/test.yml/badge.svg)](https://github.com/jamespatedev/rex-agent-scheduler/actions/workflows/test.yml)

Scheduled coding agents on your own machine or VM, run in Rex: each run opens as a Rex tab you can watch live and take
over when it's stuck, with every schedule's next run, last result and history in one place.

Status: early. The scheduler, run wrapper, actions and status panel (both kinds) work on a test server; not yet in
daily use.

## Why

Hosted schedulers (cloud scheduled tasks, GitHub Actions) can't reach your machine (SSH to a homelab, local repos,
logged-in CLIs) and give you no live terminal. cron and systemd timers can, but runs are invisible: no status, no
history, and a stuck agent times out with nobody noticing.

## Install

Clone the repo (no build step needed; it's Lua run by Rex, plus POSIX shell scripts), then add two lines to the Rex
server's `~/.config/rex/init.lua` (this example assumes the repo is at `~/github/rex-agent-scheduler`):

```lua
package.path = os.getenv("HOME") .. "/github/rex-agent-scheduler/?.lua;" .. package.path
require("rex_agent_scheduler").setup{}
```

Then `rex config reload` (or restart the server). `setup{}` defines the actions and starts the scheduler in the
background; it starts again with every server start.

Optionally, build the [status panel](#status-panel) as a Rex block type (needs Go 1.24 or later):

```sh
go build -o bin/rex-agents-plugin ./cmd/rex-agents-plugin
```

and `rex config reload` again. Rebuild after pulling changes to `cmd/`, then restart the plugin:
`rex api call server.plugin_restart '{"name":"rex-agent-scheduler"}'`.

Options, all optional:

| Option | Default | |
| --- | --- | --- |
| `agents_dir` | `~/.config/rex/agents` | Where the agent files are. |
| `state_dir` | `~/.local/state/rex-agent-scheduler` | Last-run times, history, final screens, `scheduler.log`. |
| `session` | `scheduled-agents` | The Rex session the runs open in. |
| `server` | rex's default | This server's address, if it doesn't listen on the default socket. |
| `max_parallel` | `0` (no limit) | At most this many runs at once. A scheduled run that would go past it waits (in agent name order) and starts when a place frees up; waiting doesn't count as missed. "Run now" isn't limited. |
| `panel` | `true` | `false`: don't open the [status panel](#status-panel) when the scheduler starts (the `agents_panel` action still opens it). `"shell"`: use the shell panel even when the plugin is built. |
| `start` | `true` | `false` defines the actions without starting the scheduler. |

Needs: Rex (tested with 1.0.2-preview.2 and preview.3, and 1.1.0-preview.5 for the plugin), `sh`, `base64`, `cksum`;
`flock` where available (Linux), else a lock directory is used (macOS). Go 1.24 or later only to build the plugin.

- **Time zone**: an agent without `tz:` runs on the Rex server's local time: its `TZ` variable, else the system's
  zone. Cloud VMs often run on UTC; give agents a `tz:`, or set the machine's zone
  (`sudo timedatectl set-timezone America/New_York`) and restart the Rex server, which reads the zone when it starts.
- **Environment of the agents**: Rex starts each run tab with the login shell's environment, so `agent: claude` finds
  `claude` (and mise tools, etc.) even when the server itself runs with a bare `PATH`, as under systemd.
- **Errors**: if `setup` can't define the actions or start the scheduler, it writes the reason to the server's
  stderr (`rex server logs`, or the journal under systemd) and raises it. A `pcall` around the `require` and
  `setup` keeps the rest of init.lua working; log the error there too, since a failed `require` (wrong path) never
  reaches `setup`:

  ```lua
  local ok, err = pcall(function() require("rex_agent_scheduler").setup{} end)
  if not ok then io.stderr:write("init.lua: rex-agent-scheduler: ", tostring(err), "\n") end
  ```

The scheduler's own log is `scheduler.log` in the state directory.

## Agents

One file per agent: `~/.config/rex/agents/<name>.md`. The frontmatter is the schedule and how to run it; the body is
the prompt.

```markdown
---
schedule: "0 7 * * SUN"     # cron
tz: America/New_York        # optional; default: the Rex server's local time
agent: claude --permission-mode auto
dir: ~/github
timeout: 2h
missed: once
notify: failure
---
You are the weekly dependency agent. ...
```

| Key | Default | |
| --- | --- | --- |
| `schedule` | required | Cron: minute hour day-of-month month day-of-week; `*`, `a-b`, `a,b`, `*/n`, `a-b/n`, names (`JAN`, `SUN`), `@daily`/`@hourly`/`@weekly`/`@monthly`/`@yearly`. In the agent's `tz`, else the Rex server's local time. |
| `agent` | `claude` | The command. The prompt is added as its last argument; put a `{prompt}` word where it should go instead, or `{prompt_file}` for the prompt file's path (then the prompt isn't added). `PROMPT` and `PROMPT_FILE` are also in its environment. Harnesses other than Claude must run in their run-once form or they never exit: see [Harnesses](#harnesses). |
| `dir` | `~` | Working directory. |
| `tz` | the server's zone | Time zone the schedule is read in, an IANA name such as `America/New_York`; daylight saving time is handled (a time that doesn't exist that day is skipped, one that happens twice runs once). The run's tab gets it as `TZ`. Uses the system's zone files through `zdump`. |
| `timeout` | `2h` | After this the run is marked failed (`timeout`); the agent is left running in its tab. `90m`, `1h30m`, `45s`, `1d`; a bare number is minutes. |
| `idle` | `10m` | For agents other than Claude: after this long with no change on screen, the tab is marked blocked (waiting for input). |
| `missed` | `once` | Runs missed while the server was off or asleep: `once` runs once when the scheduler is back; `skip` records them as skipped. A run counts as missed when it is more than 5 minutes late when the scheduler first sees it. |
| `missed_within` | none | With `missed: once`: catch a missed run up only if it is still within this long of its due time (`2h`, `90m`); an older one is recorded as skipped, with the reason in the history. Only the latest missed run counts, however many were missed. Unset: caught up however late. A run under 5 minutes late always runs. |
| `precheck` | none | A command run with `sh -c` before the agent, in the run's directory and environment (input from `/dev/null`); e.g. `test -d .git && git fetch -q`. If it exits non-zero the agent isn't started and the run fails with reason `precheck` and the last 5 lines of its output (in the history, so don't let it print secrets); `notify` and `retries` apply as for any failure. It counts toward `timeout`. |
| `notify` | `failure` | When to run `notify_command`: `always`, `failure`, `never`. |
| `notify_command` | none | Runs as `CMD "<name>: <status>" "<message>"`, with `REX_AGENT_NAME`, `REX_AGENT_STATUS`, `REX_AGENT_EXIT_CODE` and `REX_AGENT_RUN_DIR` set. Rex's own alerts (below) don't need it. |
| `keep_screen` | `true` | `false`: don't save the run's final screen (`screen.txt`). See [Security](#security). |
| `retries` | `0` | Run a failed or timed-out scheduled run again, up to this many times (0-10). Not for "run now". |
| `retry_delay` | `10m` | Wait between a failure and its retry. |
| `overlap` | `skip` | When a slot comes due while the previous run is still going: `skip` the new slot, or `replace` the previous run (its tab is closed). |
| `jitter` | `0` | Start up to this long after the slot (a fixed delay per slot, so a restart doesn't change it), to spread out agents due at the same time; e.g. `5m`. |
| `description` | none | Free text. |

Unknown keys are errors, so a typo doesn't silently change what runs. Agent file errors show in the `agents` picker,
in `rex do agents_list`, and in `scheduler.log`. See `examples/agents/hello.md`.

## Harnesses

Any command works. For the coding-agent CLIs below the scheduler checks that the command runs in its run-once
(headless) form, so a file that would start an interactive session nobody answers is an error instead of a 2-hour
timeout. Only Claude stays open after its run (the scheduler sees Claude report that it finished its turn, so it
needs no headless flag and gets a name and a `--session-id` for `claude --resume`); the others exit when they're
done, and the tab drops to a shell where you can continue with the tool's own resume option.

| Harness | `agent:` example | Docs | |
| --- | --- | --- | --- |
| Claude Code | `claude --permission-mode auto` | [docs](https://code.claude.com/docs/en/cli-reference) | Interactive; ends when Claude finishes its turn. |
| Codex CLI | `codex exec --sandbox workspace-write` | [docs](https://learn.chatgpt.com/docs/non-interactive-mode) | Read-only sandbox unless `--sandbox workspace-write`. Needs `dir` to be in a Git repository, or `--skip-git-repo-check`. |
| Antigravity CLI | `agy --dangerously-skip-permissions -p` | [docs](https://antigravity.google/docs/cli/headless/) | Replaces Gemini CLI for individual accounts. Without the flag, tools that would ask are decided by your permission settings. |
| Gemini CLI | `gemini --yolo -p` | [docs](https://geminicli.com/docs/cli/headless/) | Paid / API-key accounts. |
| OpenCode | `opencode run --auto` | [docs](https://opencode.ai/docs/cli/) | Without `--auto`, `run` rejects every request that needs approval. |
| Cursor CLI | `agent --force -p` | [docs](https://cursor.com/docs/cli/headless) | Now Grok Build, whose docs the link opens; `agent` (or `cursor-agent`) still works. `--force` lets it run commands. |
| Grok Build | `grok --always-approve -p` | [docs](https://docs.grok.com/build/cli/headless-scripting) | `-p` takes the prompt, so it goes last. |
| GitHub Copilot CLI | `copilot --allow-all-tools -p` | [docs](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-programmatic-reference) | Needs `--allow-all-tools` (or `--allow-tool ...`) to run tools unattended. |
| Amp | `amp --dangerously-allow-all -x` | [docs](https://ampcode.com/docs/cli/execute-mode) |  |
| Pi | `pi -p` | [docs](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/cli.md) |  |
| oh-my-pi | `omp -p` | [docs](https://github.com/can1357/oh-my-pi/blob/main/docs/cli-reference.md) | Approves tools by default; `--approval-mode` restricts it. |
| Qwen Code | `qwen --yolo -p` | [docs](https://qwenlm.github.io/qwen-code-docs/en/users/features/headless) |  |
| Kimi Code CLI | `kimi -p` | [docs](https://moonshotai.github.io/kimi-code/en/reference/kimi-command.html) | `-p` approves tools itself and refuses `--yolo` and `--auto`. |
| Mistral Vibe | `vibe --auto-approve -p` | [docs](https://docs.mistral.ai/vibe/code/cli/work-with-cli) | Without `--auto-approve`, calls that need approval are denied. |
| Factory Droid | `droid exec --auto medium` | [docs](https://docs.factory.com/droid-exec/overview) |  |
| Goose | `goose run -t` | [docs](https://goose-docs.ai/docs/guides/running-tasks) | `-t` takes the prompt, so it goes last. |
| Crush | `crush run` | [docs](https://github.com/charmbracelet/crush/releases/tag/v0.50.0) | Doesn't ask for permissions in `run`. `-y` is accepted since 1.0 but isn't needed. |
| Kilo CLI | `kilo run --auto` | [docs](https://kilo.ai/docs/code-with-ai/platforms/cli-reference) |  |
| Kiro CLI | `kiro-cli chat --no-interactive --trust-all-tools` | [docs](https://kiro.dev/docs/cli/headless/) |  |
| Auggie CLI | `auggie --print` | [docs](https://docs.augmentcode.com/cli/reference) | `--permission` rules restrict its tools. |
| Cline CLI | `cline --yolo` | [docs](https://docs.cline.bot/cli/cli-reference) | Runs once when given a prompt; not with `-i`. In a folder it doesn't trust yet it needs `CLINE_TRUST_WORKSPACE=1`. |
| Aider | `aider --yes-always --message` | [docs](https://aider.chat/docs/scripting.html) | `--message` takes the prompt: last, or `-m {prompt}`. |

Permission flags are examples (each tool's docs, January 2027); pick what you're comfortable with for an unattended
run. Only Claude has been tried end to end; for the rest, argument passing was tested with stand-in commands. A tool
not listed here (or a script) just gets the prompt as its last argument; if it reads the prompt some other way, use
`{prompt}`/`{prompt_file}`, e.g. `agent: sh -c 'my-tool < "$PROMPT_FILE"'`. The list is kept current by hand: see
[Maintenance](#maintenance).

## Runs

- **A tab per agent** in the `scheduled-agents` session, named after the agent; a new run closes the previous run's
  tab. The tab is an ordinary Rex terminal: watch it, type into it, take it over.
- **Status** in Rex's own UI: the run reports Program Status (OSC 7501), so tab headers, the session picker, the
  sidebar's Activity view and notifications show it working, blocked, done, or failed. Claude reports its own status
  (working, blocked on a permission, done).
- **When a run ends**: when the agent exits; for Claude, when it finishes its turn (it stays open, so you can read
  the result or carry on the conversation); or at the timeout. The tab then keeps a shell.
- **History** per agent: `runs.jsonl` (start, end, duration, status, exit code, trigger, Claude session id) and each
  run's final screen (last 500 lines), for the last 30 runs within 90 days. Statuses: `done`, `failed`, `timeout`,
  `interrupted` (the tab closed or the server restarted mid-run), `replaced` (`overlap: replace`), `skipped`.
  Triggers: `schedule`, `missed`, `retry`, `manual`. A `reason` says why when it isn't plain from the status:
  `precheck` (a failed precheck), `missed` (skipped by `missed: skip` or `missed_within`), `overlap` (skipped
  because the previous run was still going).
- **Retries**: with `retries: N`, a scheduled run that fails or times out runs again after `retry_delay`, up to N
  more times; the history shows each attempt, and `notify_command` runs once, when no retry is left. A new slot
  coming due replaces a retry still waiting; pausing cancels it.
- **One run at a time** per agent: a slot that comes due while the previous run is still going is skipped and
  recorded (`overlap: skip`), or the previous run is stopped and the new one starts (`overlap: replace`).

## Status panel

The first tab of the `scheduled-agents` session, `≡ Agents`, is a live view of every agent, redrawn every 5 seconds:

```
Scheduled agents                                       scheduler running · 06:39
1 of 3 failed: bad; 1 agent file has an error

  AGENT NEXT RUN         NOW                LAST RUN
  bad   06:40 (in <1m)                      failed just now · 1s · exit 3
› ok    12:00 (in 5h)                       done 8m ago · 1s
  slow  06:40 (in <1m)   running 20s        interrupted just now · 2m

1 agent file has an error:
  /home/me/.config/rex/agents/broken.md: schedule "every day": want 5 fields …

ok: Says hello once a day
Schedule  0 7 * * *  (America/New_York)
Next run  Mon 2026-12-14 07:00 America/New_York
Command   sh -c 'echo hello'
…
↑↓ move  enter tab  r run  p pause  h history  n next  v screen  e edit  q quit
```

The panel comes in two kinds, which show the same screen:

- **The plugin panel**, a Rex block type of its own (`com.github.jamespatedev.agents.panel`), once
  `bin/rex-agents-plugin` is built (see [Install](#install)). `setup{}` declares it with `rex.plugin{}`. It offers
  actions for the app's command palette (category Scheduled Agents: Run Agent Now, Pause or Resume Agent,
  Show Agent's Tab, Show Agent History, Show Upcoming Runs, Show Last Run's Screen, Edit Agent, Refresh the Panel),
  and programs can call its methods: `rex block call -b BLOCK state`, `run_now '{"name":"ok"}'`, `select`, `view`,
  `toggle_pause`, `show_tab`, `open_screen`, `edit`, `refresh`; or perform an action with
  `rex do -b BLOCK com.github.jamespatedev.agents.history`. It keeps the selected agent and the view when the plugin
  restarts.
- **The shell panel**, `bin/rex-agents-panel` in a terminal tab: the fallback when the plugin isn't built, or with
  `setup{ panel = "shell" }`.

`agents_panel` replaces a panel of the other kind (the shell panel once the plugin is built, and the plugin panel
after you go back to the shell one).

- **Keys**: `↑`/`↓` (or `j`/`k`) pick an agent; `enter` switches to its latest run's tab; `r` runs it now; `p`
  pauses or resumes it; `h` and `n` show its history or upcoming runs below the table; `v` opens its last run's
  saved screen in `$PAGER`; `e` edits its file in `$VISUAL`/`$EDITOR` (the shell panel uses its own tab; the plugin
  panel opens a new tab); `q` closes the panel.
- **In Rex's own UI**: the shell panel reports the combined health as Program Status (OSC 7501), so its
  tab header and the session picker show it without opening the tab: `error` when the scheduler isn't running (no
  tick for 100 s), an agent file has an error, or an agent's last run failed (and no retry is waiting); `working`
  while a run is in progress; `idle` when all is well. Each agent also gets its own status record (id = the agent's
  name), for terminals that list them. A report is sent only when it changes, so a failure doesn't re-notify every
  refresh. Rex 1.1.0-preview.4 keeps no Program Status for plugin blocks, so the plugin panel puts the health in
  its tab's label instead: `≡ Agents ✗` on an error, `≡ Agents …` while a run is going, plain `≡ Agents` otherwise.
  The session picker shows the label, but a label change doesn't notify you and there are no per-agent records; use
  `panel = "shell"` if you rely on them. Each run's own tab reports its status either
  way, and `notify:` in the agent file is unaffected.
- **Opening it**: the scheduler opens it when it starts, unless `setup{ panel = false }`; after `q`, run the
  `agents_panel` action (palette: Scheduled Agents: Status Panel), which also switches to it if it's open. A key:
  `rex.bind("shift+cmd+a", "agents_panel")` in init.lua.
- The table shows times in the server's time zone so they line up; the detail pane and upcoming runs use each
  agent's own `tz:`.

## Actions

In the command palette (category Scheduled Agents), on keys (`rex.bind`), or from the CLI with `rex do`:

| Action | |
| --- | --- |
| `agents` | Scheduled Agents…: pick an agent (schedule, next run, last result), then Run now, Pause/Resume, History (pick a run to read its final screen), Show tab, Edit. From the CLI it prints the overview. |
| `agents_panel` | Open the [status panel](#status-panel), or switch to it. |
| `agents_list` | Every agent: schedule, next run, paused, running, last result; and file errors. |
| `agents_run_now name=X` | Start a run now. |
| `agents_pause name=X` / `agents_resume name=X` | Stop and restart scheduled runs. Slots that pass while paused aren't caught up. |
| `agents_next name=X [count=N]` | The next N scheduled runs (default 5), in the agent's time zone: a quick check of a cron expression. |
| `agents_history name=X [limit=N]` | Past runs, newest first. |
| `agents_edit name=X` | Open the file in `$VISUAL`/`$EDITOR` in a new tab of the current session (`-s` from the CLI). |
| `agents_show name=X` | Show the latest run's tab in the app. |

The actions are defined by the server that loads `init.lua`. Rex for Mac runs palette actions from its own bundled
server's `init.lua`, so for agents on another host (a VM) use `rex -S HOST do agents_list` etc.; the runs themselves
show in that host's `scheduled-agents` session in the app as usual.

## How it works

- `rex_agent_scheduler.lua` (required from init.lua) defines the actions and runs `bin/rex-agent-scheduler-start`,
  which starts `rex do scheduler.lua` detached. init.lua can't run timers itself, and runs before the server listens,
  so the starter retries the connection for up to 60 s.
- `scheduler.lua` ticks every 30 s: reads the agent files, folds finished runs into history, and starts the agents
  whose next slot (after `agents/<name>/last`) has passed. A slot more than 5 minutes old when first seen counts as
  missed. It keeps one copy per state dir (a lock; a `rex config reload` doesn't start a second one) and exits when
  its server stops answering; the next server start launches a new one.
- `panel.lua` draws the status panel's screen once and reports Program Status. Both kinds of panel run it with
  `rex do` on each key and every 5 s: `bin/rex-agents-panel` (a loop that reads keys in a terminal) and
  `cmd/rex-agents-plugin` (Go, standard library only). The scheduler writes `heartbeat` in the state directory each
  tick, which is how the panel knows it's running.
- The plugin speaks Rex's block plugin protocol, which Rex doesn't document yet (its SDK is unpublished); the comments
  in `cmd/rex-agents-plugin/protocol.go` and `terminal.go` describe what it relies on. In short: newline-delimited
  JSON on two pipes (`hello`/`welcome`, then requests with replies and events with acks), and per block a terminal
  stream on a Unix socket, framed as type, length and payload. Rex runs the terminal emulator, so the plugin writes
  the same bytes the shell panel prints, and `rex capture`, `rex send-key` and the terminal methods work on its block.
- `bin/rex-agent-run` runs in each tab: reports Program Status, runs the precheck and then the agent, watches for the end (Claude's own
  `done`), the timeout and silence, writes `result` and `screen.txt` to the run's folder, and leaves a shell.
- `rex_agent_scheduler/`: `cron.lua` (parsing and next run, DST-aware), `missed.lua` (catching up or skipping a missed run), `agentfile.lua`, `harness.lua` (the harness table and its checks), `store.lua` (state files,
  history, pruning), `runner.lua` (opening tabs, folding results), `status.lua` (each agent's state and the combined
  health), `panel.lua` (the panel's layout), `config.lua`.

## Tests

```sh
TZ=America/New_York rex do tests/run.lua
go test ./...
```

Unit tests for cron (including daylight saving), agent files, the panel block's pure parts and the panel's data, missed runs (`missed`, `missed_within`), the precheck (through the real run wrapper, with a stand-in agent), the harness table and its checks, state and history
pruning, folding results, and the status panel (health, layout at several sizes, the Program Status reports). They need a Rex server to run `rex do` against but only touch a temporary directory.
`go test ./...` tests the plugin: the protocol over real pipes and a Unix socket, keys, snapshots, and the actions,
with a stand-in for the `rex` command (no Rex server).
The daylight-saving tests are skipped in other time zones.

`tests/check-harness-docs.sh` checks that every harness's docs page still loads (network; see Maintenance).

## Security

- **An agent file is a program.** The scheduler runs its `agent` command as you, unattended, with the permission
  flags the file gives it (`--permission-mode`, `--yolo`, `--allow-all-tools`, ...). Anyone who can write to the
  agents directory, or run actions on your Rex server, can run code as you. Keep the directory yours, and give each
  agent the narrowest permissions that do the job (a sandbox, a tool allowlist) rather than "allow everything".
- **Agents get your environment.** Run tabs start with your login shell's environment, so whatever your shell exports
  (API keys, tokens) is visible to the agent and anything it runs.
- **What's kept on disk**, in the state directory (`~/.local/state/rex-agent-scheduler`, made private with
  `chmod 700`): each run's prompt, the last 500 lines of its final screen, and the history, for the last 30 runs within 90
  days. A screen can hold anything the agent printed, secrets included: set `keep_screen: false` for agents that
  handle secrets. Don't put secrets in prompts; agent files are plain text.
- **Notifications** (`notify_command`) get the agent's name, status and a one-line message, not its output.

## Maintenance

Instructions for whoever keeps this repo current, person or agent: mainly the harness list. Coding-agent CLIs change their flags often,
and a wrong entry means a run that never ends or never gets its prompt; they also add features the scheduler could
use. Check about once a month, when a harness ships a major version, or when a run of one times out unexpectedly.

1. Run `tests/check-harness-docs.sh`. For a page that no longer answers 200, find the tool's current page for its
   run-once (headless) mode, on its own site or repo, not a mirror.
2. For each entry in `rex_agent_scheduler/harness.lua`, read its `docs` page and compare:
   - the run-once form (`needs`): the subcommand or flag that makes it run one prompt and exit;
   - how it takes the prompt: as a positional argument, or as an option's value (`last = true`, the option must be
     the last word);
   - the `example`, including the flag that lets it work unattended (permissions, sandbox);
   - whether the tool still exists under that name (Gemini CLI became Antigravity CLI, `agy`, in 2026; Cursor's
     `cursor-agent` became `agent`). Keep an old name while it still works.
3. Look for widely used coding-agent CLIs that aren't listed (vendor docs, recent comparisons). Add one only if it has
   a run-once mode that exits when done; a GUI or a wrapper around other agents (such as T3 Code) isn't a harness.
4. Update the entry with its docs link, the table in [Harnesses](#harnesses) (same order), and the tests in
   `tests/harness_test.lua` when a rule changes. Run the tests and the docs check.
5. Note features the scheduler could use, and propose them separately (an issue or the pull request's description,
   not the same change). The ones that matter:
   - Program Status (OSC 7501): a harness that reports `done` when it finishes its turn can stay open after its run
     like Claude does (see `bin/rex-agent-run`), instead of having to exit;
   - choosing or printing a session id: the history could record it, so the run can be resumed (Claude's
     `--session-id`);
   - a resume or continue option, for the "carry on in the tab" hint after a run.
6. Say what you couldn't verify (a tool you couldn't install and run, a page that contradicts itself) in the commit
   or pull request. Keep these changes separate from changes to how the scheduler runs agents.

An unattended agent doing this opens a pull request with its changes and doesn't merge it; if nothing changed, it
reports that in one line.

**After a Rex update**, check the plugin panel, since it relies on an undocumented protocol: `go test ./...`, then
`rex api call server.status` lists the plugin, `rex block ls -s scheduled-agents` shows the panel `running` (not
`unavailable`), and `rex capture -b BLOCK` shows its screen. The server log names a plugin that crashed or answered
wrongly. If it broke, `setup{ panel = "shell" }` works around it while the plugin is fixed. Also check whether Rex
has published its block plugin SDK or docs, or started keeping Program Status for plugin blocks.

## License

MIT: see [LICENSE](LICENSE).
