# 0002 — Debug mode

> Rendered for {{LANG}} from `langs/<lang>.toml`; tooling specifics are in the
> generated `CONVENTIONS.md` beside this file. Role references (e.g. "the
> raw-mode line editor") name behavior, not a specific symbol — implement
> them idiomatically.

Add a **debug mode** that prints the raw API payloads and tool execution I/O in a
clearly formatted block after each event, so it is easy to inspect exactly what
is going over the wire without wading through the live renderer.

Read `{{CORE_FILE}}`, the design spec (`{{SPEC}}`), and the invariants doc
(`{{INVARIANTS}}`) before starting. Debug output must never corrupt the TUI or
interfere with the live region; it is always printed *outside* a streaming turn.

## Goals

1. **Three activation surfaces.** All three must activate the same underlying
   flag; any one is sufficient.
   - `AGENT_DEBUG=1` — environment variable, checked at startup.
   - `--debug` — CLI flag.
   - `/debug` — slash command (toggles on/off at runtime, prints a confirmation
     line).
2. **Formatted debug blocks.** When debug mode is active, print a dim block after
   each of the following events:
   - **Request sent** — the full JSON body posted to the model endpoint,
     pretty-printed.
   - **Raw model response** — the concatenated raw string returned by the
     streaming-completion function, labelled.
   - **Tool call received** — for each accumulated tool call, print its id, name,
     and raw `arguments` string.
   - **Tool execution input** — the shell command string passed to the
     subprocess-exec function, before the subprocess runs.
   - **Tool execution output** — the full output string returned after the
     subprocess exits.
3. **Never interleave with streaming.** All debug output is emitted *after* the
   turn returns control (i.e. after turn-commit), or, if deferred per-event,
   written to a secondary sink that flushes only after the animation thread has
   stopped. The simpler path: accumulate debug entries on the per-turn state
   record, then drain them in turn-commit before the hairline separator.
4. **Readable formatting.** Each debug block has:
   - A one-line dim header: `  ◆ debug · <label>` (diamond glyph, faint + muted
     palette).
   - The body, indented two spaces, in dim style.
   - A blank line after.
   JSON values must be pretty-printed (use the conventions' JSON pretty-print
   idiom).
5. **Zero cost when inactive.** When the flag is off, the accumulation and
   formatting code paths are completely bypassed — no allocations, no
   pretty-printing calls. Defer body construction lazily (a thunk / closure /
   deferred value, per the language) so it is never built when debug is off.

## Non-goals (for this pass)

- No log file — debug output goes to stdout only (the current terminal session).
- No per-category filtering (e.g. "show only tool calls"). One flag covers all.
- No machine-readable JSON output mode.
- No redacting secrets from request bodies.

## Implementation sketch

### 1 — debug flag

A single mutable flag in the global config section (near the model/endpoint
config), initialized at startup from *either* the env var (`AGENT_DEBUG=1`) *or*
the presence of `--debug` in the process arguments. Expose a predicate
(`debug?`) and a mutator (`set-debug!`). Reading the argument vector at startup
is fine. Remove `--debug` before handing the remainder to any other arg parser,
or ignore unknown flags gracefully.

### 2 — accumulation on the per-turn state record

Add a mutable `debug-log` field to the per-turn state record (default empty). A
helper appends a `(label, body)` entry, but **only constructs the body when debug
is active** — pass the body as a deferred value so pretty-printing never runs
when the flag is off.

### 3 — instrumentation points

- **Before the HTTP POST** in the streaming-completion function: log the request
  body, pretty-printed.
- **After streaming-completion returns** (in the agent loop): log the raw content
  string and each accumulated tool call.
- **Before the subprocess-exec function runs** the subprocess: log the command.
- **After the subprocess-exec function returns**: log the output string.

All four live in the agent loop or the subprocess-exec function; no other
sections need touching.

### 4 — drain in turn-commit

After the hairline separator emit, before returning, iterate the per-turn
`debug-log` and print each block. The block printer:
- emits the dim header line (`◆ debug · <label>`),
- emits each body line indented two spaces in dim,
- ends on its own line (trailing newline), emitting no carriage return or cursor
  movement.

### 5 — `/debug` command

Add a `/debug` command module (in `{{CMD_DIR}}`) providing a single command that
toggles the flag and prints a confirmation ("debug mode ON" / "debug mode OFF")
via the command `ctx`'s print capability. It must toggle the **same** flag the
core uses — expose `set-debug!`/`debug?` through the `ctx`, or via whatever
mechanism the command system already uses to reach agent state.

## Invariants to honor (from the invariants doc / design spec)

1. **No terminal writes during streaming** — accumulate, never print, while the
   animation thread is running. The drain happens in turn-commit, after the
   animation thread exits and after the final settled frame.
2. **Cursor/column discipline** — the block printer must end on its own line; it
   does not emit CR or cursor movement.
3. **Single core file** — all engine changes live in `{{CORE_FILE}}`. Only the
   `/debug` command lives in `{{CMD_DIR}}`.
4. **No new dependencies** — JSON pretty-printing uses the already-available JSON
   facility (`{{STDLIB_NOTE}}`).

## Suggested section placement

- Flag + helpers go in the global config section (near the existing
  model/endpoint config).
- The accumulation helper and block printer go in a short new subsection under
  **AGENT LOOP**, just above the agent-loop driver.
- The per-turn state record change (add `debug-log` field) goes with the other
  record fields.

## Deliverables

1. Debug flag, `debug?` predicate, `set-debug!` mutator in `{{CORE_FILE}}`.
2. `--debug` flag parsed from the process arguments at startup.
3. `AGENT_DEBUG=1` env-var check at startup (same activation as `--debug`).
4. `debug-log` field on the per-turn state record; the accumulation helper.
5. Four instrumentation points in the agent loop / subprocess-exec function.
6. The block printer and drain loop in turn-commit.
7. A `/debug` toggle command module in `{{CMD_DIR}}`.

## Manual smoke tests

1. `AGENT_DEBUG=1 {{RUN}}` — ask a simple question; confirm the request and raw
   response debug blocks appear after the hairline separator.
2. Run with `--debug` — same check via CLI flag.
3. Ask the agent to run a shell command (e.g. "list files here"); confirm tool
   call, tool input, and tool output blocks appear.
4. Without any flag, confirm no debug output appears and no perf regression is
   visible.
5. `/debug` while running without a flag — confirm the toggle prints "debug mode
   ON" and subsequent turns emit blocks; `/debug` again confirms "debug mode OFF"
   and blocks stop.
6. Verify the live region and hairline separator are unaffected — no residual
   lines, cursor lands cleanly on the prompt after the debug blocks.
