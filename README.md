# rex-agent-scheduler

Scheduled coding agents on your own machine or VM, run in Rex: each run opens as a Rex tab you can watch live and take
over when it's stuck, with every schedule's next run, last result and history in one place.

Status: early. The scheduler, run wrapper and actions work on a test server; not yet in daily use.

## Why

Hosted schedulers (cloud scheduled tasks, GitHub Actions) can't reach your machine (SSH to a homelab, local repos,
logged-in CLIs) and give you no live terminal. cron and systemd timers can, but runs are invisible: no status, no
history, and a stuck agent times out with nobody noticing.

## Install

Clone the repo (no build step; it's Lua run by Rex, plus two POSIX shell scripts), then add two lines to the Rex
server's `~/.config/rex/init.lua` (this example assumes the repo is at `~/github/rex-agent-scheduler`):

```lua
package.path = os.getenv("HOME") .. "/github/rex-agent-scheduler/?.lua;" .. package.path
require("rex_agent_scheduler").setup{}
```

Then `rex config reload` (or restart the server). `setup{}` defines the actions and starts the scheduler in the
background; it starts again with every server start. Options, all optional:

| Option | Default | |
| --- | --- | --- |
| `agents_dir` | `~/.config/rex/agents` | Where the agent files are. |
| `state_dir` | `~/.local/state/rex-agent-scheduler` | Last-run times, history, final screens, `scheduler.log`. |
| `session` | `scheduled-agents` | The Rex session the runs open in. |
| `server` | rex's default | This server's address, if it doesn't listen on the default socket. |
| `start` | `true` | `false` defines the actions without starting the scheduler. |

Needs: Rex (tested with 1.0.2-preview.2), `sh`, `base64`, `cksum`; `flock` where available (Linux), else a lock
directory is used (macOS).

## Agents

One file per agent: `~/.config/rex/agents/<name>.md`. The frontmatter is the schedule and how to run it; the body is
the prompt.

```markdown
---
schedule: "0 7 * * SUN"     # cron, in the Rex server's local time zone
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
| `schedule` | required | Cron: minute hour day-of-month month day-of-week; `*`, `a-b`, `a,b`, `*/n`, `a-b/n`, names (`JAN`, `SUN`), `@daily`/`@hourly`/`@weekly`/`@monthly`/`@yearly`. Local time of the Rex server (`tz` isn't supported yet). |
| `agent` | `claude` | The command. `claude ...` gets the prompt as its first message, plus `-n "<name> <date>"` and a `--session-id` (kept in the history, for `claude --resume`). `codex ...` and `gemini ...` get the prompt as their last argument, so use their non-interactive forms (`codex exec ...`, `gemini -p`) or they won't exit. Any other command gets `PROMPT_FILE` and `PROMPT` in its environment. |
| `dir` | `~` | Working directory. |
| `timeout` | `2h` | After this the run is marked failed (`timeout`); the agent is left running in its tab. `90m`, `1h30m`, `45s`, `1d`; a bare number is minutes. |
| `idle` | `10m` | For agents other than Claude: after this long with no change on screen, the tab is marked blocked (waiting for input). |
| `missed` | `once` | Runs missed while the server was off or asleep: `once` runs once when the scheduler is back; `skip` records them as skipped. |
| `notify` | `failure` | When to run `notify_command`: `always`, `failure`, `never`. |
| `notify_command` | none | Runs as `CMD "<name>: <status>" "<message>"`, with `REX_AGENT_NAME`, `REX_AGENT_STATUS`, `REX_AGENT_EXIT_CODE` and `REX_AGENT_RUN_DIR` set. Rex's own alerts (below) don't need it. |
| `description` | none | Free text. |

Unknown keys are errors, so a typo doesn't silently change what runs. Agent file errors show in the `agents` picker,
in `rex do agents_list`, and in `scheduler.log`. See `examples/agents/hello.md`.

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
  `interrupted` (the tab closed or the server restarted mid-run), `skipped`.
- **One run at a time** per agent: a slot that comes due while the previous run is still going is skipped (and
  recorded).

## Actions

In the command palette (category Scheduled Agents), on keys (`rex.bind`), or from the CLI with `rex do`:

| Action | |
| --- | --- |
| `agents` | Scheduled Agents…: pick an agent (schedule, next run, last result), then Run now, Pause/Resume, History (pick a run to read its final screen), Show tab, Edit. From the CLI it prints the overview. |
| `agents_list` | Every agent: schedule, next run, paused, running, last result; and file errors. |
| `agents_run_now name=X` | Start a run now. |
| `agents_pause name=X` / `agents_resume name=X` | Stop and restart scheduled runs. Slots that pass while paused aren't caught up. |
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
- `bin/rex-agent-run` runs in each tab: reports Program Status, runs the agent, watches for the end (Claude's own
  `done`), the timeout and silence, writes `result` and `screen.txt` to the run's folder, and leaves a shell.
- `rex_agent_scheduler/`: `cron.lua` (parsing and next run, DST-aware), `agentfile.lua`, `store.lua` (state files,
  history, pruning), `runner.lua` (opening tabs, folding results), `config.lua`.

## Tests

```sh
TZ=America/New_York rex do tests/run.lua
```

Unit tests for cron (including daylight saving), agent files, state and history pruning, and folding results. They
need a Rex server to run `rex do` against but only touch a temporary directory. The daylight-saving tests are skipped
in other time zones.
