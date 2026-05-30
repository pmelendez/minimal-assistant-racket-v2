# Meta-prompt 0002 — debug mode

## Generation instructions (keep verbatim)

Create a planning doc at `planning/0002-<short-description>.md`, targeting the
agent written in `{{LANG}}`. Read the language profile (`langs/<lang>.toml`) first and write the doc
in that language's terms: resolve all tooling references from its glossary and
apply its idiom notes. The doc must contain **no placeholder tokens**.

Use this exact section structure, in order: one-paragraph intent → **Goals** →
**Non-goals (for this pass)** → **Implementation sketch** → **Invariants to
honor** → **Suggested section placement** → **Deliverables** → **Manual smoke
tests**. You may add detail; do not weaken or drop any locked item below.

---

## The idea

Add a debug mode that prints the raw API payloads and tool-execution I/O in a
clearly formatted block after each event, so it's easy to inspect exactly what
goes over the wire without wading through the live renderer. Debug output must
never corrupt the TUI or interfere with the live region — it is always printed
*outside* a streaming turn.

### Locked goals
- **Three activation surfaces, one flag:** `AGENT_DEBUG=1` (env, at startup),
  `--debug` (CLI flag), and `/debug` (slash command, toggles at runtime and
  prints a confirmation). Any one is sufficient.
- **Formatted debug blocks** after each of: request sent (full JSON body,
  pretty-printed), raw model response (concatenated raw string, labelled), each
  tool call received (id, name, raw arguments string), tool execution input (the
  shell command, before it runs), tool execution output (full output string).
- **Never interleave with streaming:** all debug output is emitted after the turn
  returns control (drained in turn-commit, before the hairline separator), never
  while the animation thread is running.
- **Readable formatting:** each block has a one-line dim header `◆ debug ·
  <label>`, the body indented two spaces in dim, and a trailing blank line; JSON
  is pretty-printed.
- **Zero cost when inactive:** when the flag is off, accumulation and formatting
  are fully bypassed — build the block body lazily so pretty-printing never runs
  while debug is off.

### Locked non-goals
- No log file — stdout of the current session only.
- No per-category filtering — one flag covers all.
- No machine-readable output mode.
- No secret redaction.

### Locked contracts
- A single mutable debug flag with a predicate and a mutator, initialized at
  startup from `AGENT_DEBUG=1` OR `--debug`.
- A mutable `debug-log` field on the per-turn state record; an append helper that
  constructs the body only when debug is active (deferred body value).
- Four instrumentation points: before the HTTP POST (request body); after the
  streaming-completion call (raw content + each tool call); before the subprocess
  runs (command); after it returns (output).
- The `/debug` command toggles the **same** flag the core uses, reached through
  the command `ctx`.

### Locked invariants
- No terminal writes during streaming — accumulate, drain only in turn-commit.
- The block printer ends on its own line and emits no CR or cursor movement.
- All engine changes live in the core file; only the `/debug` command lives in
  `commands/`.
- No new dependencies — pretty-printing uses the already-available JSON facility.

### Locked smoke-test oracles
1. `AGENT_DEBUG=1` run, simple question → request + raw-response blocks appear
   after the hairline separator.
2. `--debug` run → same via CLI flag.
3. A shell-command request → tool call, tool input, tool output blocks appear.
4. No flag → no debug output, no visible perf regression.
5. `/debug` (no flag) prints "debug mode ON" and subsequent turns emit blocks;
   `/debug` again prints "debug mode OFF" and blocks stop.
6. Live region and hairline separator unaffected; cursor lands cleanly on the
   prompt after the debug blocks.
