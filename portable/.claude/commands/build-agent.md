---
description: Build the portable terminal-agent for a language, running every task as an independent Claude session
argument-hint: <lang> [--method a|b] [--from <id>] [--fresh] [--model <m>]
allowed-tools: Bash(python3 portable/run.py:*), Read
---

## What this command does

Launches the portable agent build defined in `portable/`. The runner
`portable/run.py` drives it by spawning **one independent `claude -p` session per
task** — the base build, then planning steps `0001`→`0004` (and with
`--method b`, it regenerates each planning doc from its meta-prompt first). State
flows between tasks through the workspace files, not conversation context, so each
task starts fresh.

Your job is to **launch the runner, watch it, and report** — do NOT implement any
agent code yourself, and do NOT run the planning steps inline in this session.

Arguments passed to this command: `$ARGUMENTS`
(first token is the language, e.g. `racket`; everything after is forwarded to
`run.py` verbatim).

## Steps

1. If `$ARGUMENTS` is empty, print the usage line and stop:
   `/build-agent <lang> [--method a|b] [--fresh] [--from <id>] [--model <m>]`

2. **Preview the plan** (spends no tokens):
   ```
   python3 portable/run.py $ARGUMENTS --dry-run
   ```
   Show the user the resulting task list and which workspace it will use.

3. **Execute the full run:**
   ```
   python3 portable/run.py $ARGUMENTS
   ```
   It may take a while — each task is a separate headless session that edits files
   and compile-checks. Let it run to completion; do not interrupt it. The runner
   checkpoints the workspace with a git commit after every task and stops on the
   first failure.

4. **Report.** Read the manifest at
   `portable/runs/<lang>/<method>/manifest.json` (method dir is `a` unless
   `--method b` was passed) and summarize: each task's pass/fail, its duration and
   commit sha, and the path to its log under `portable/runs/<lang>/<method>/logs/`.
   If a task failed, point the user at its log and give them the exact resume
   command: `/build-agent <lang> [same flags] --from <failed-id>`.

5. Remind the user that the **interactive smoke tests were not run** (they need a
   live terminal + Ollama). The built agent is at
   `portable/runs/<lang>/<method>/<core file>` for them to run by hand.
