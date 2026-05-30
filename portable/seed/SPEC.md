# Design spec — terminal coding-agent

> Seed design spec, shared by both methods. Rendered per language by `render.py`:
> tokens resolve from `langs/<lang>.toml`; see the generated `CONVENTIONS.md`
> beside this file. The base agent is built from this spec + the invariants doc
> (`{{INVARIANTS}}`); the numbered planning docs extend it.

Build a polished {{LANG}} coding-agent spike. Single file `{{CORE_FILE}}`,
runnable with `{{RUN}}`. Use `{{LANG_TAG}}`. Append-mode TUI — restrained
warm-dark palette, careful Unicode, considered whitespace, subtle motion.

## Setup
- A local Ollama instance serving an OpenAI-compatible endpoint at
  `http://localhost:11434/v1/chat/completions`, SSE streaming. Model `llama3.2`
  (or `deepseek-r1` for visible thinking blocks), read from `AGENT_MODEL`.
- Dependencies: {{STDLIB_NOTE}}.

## Palette (warm dark, 24-bit truecolor)
bg=(16,14,10), panel=(24,21,15), text=(235,228,210), dim=(138,130,112),
muted=(110,103,87), accent=(212,165,116), accent-dim=(138,109,74),
code-bg=(20,17,12), error=(196,84,74).

## Glyphs
User prompt ❯, agent ⟡, thinking ⌖, tool bar │, error ⚠, cursor ▎, breathing
dot ●, code-block bar ░, braille ⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏.

## ANSI primitives
You'll need helpers for: 24-bit foreground/background color, reset/bold/dim/
italic, hide/show cursor, synchronized output begin/end, cursor positioning
(absolute and/or relative), and clearing (line and screen-tail).

**Invariant on the cursor primitives**: any primitive — or any documented
combination of primitives — that moves the cursor must leave it at a
deterministic (row, column). Do not define one clear-primitive that includes a
carriage return and another that doesn't; asymmetries propagate into bugs at call
sites. Pick one convention (e.g. every move primitive also resets column to 0, OR
no primitive resets column and call sites are explicit) and apply it uniformly.

Color helpers required: a linear blend between two RGB triples at t ∈ [0,1]; a
sine-wave alpha 0..1 at a given Hz with phase tied to wall-clock milliseconds; and
a "breathing foreground" that returns the foreground-color escape for the
currently-lerped color.

## Startup banner
One line, 60 cols, in accent:
```
  ╭─ agent · llama3.2 ─────────────────────────────────
```
On exit:
```
  ╰─────────────────────────────────
```

## Text type taxonomy (10 categories)
A single block dispatcher on category:

1. **User input (live):** `  ❯ ` bold accent, input bright, ▎ cursor in accent.
2. **User committed:** `  ❯ <message>` with ❯ in accent-dim, message in main text.
3. **Agent thinking:** `  ⌖ thinking` (accent-dim italic), then `    <body>` in
   muted italic, indented 4.
4. **Agent response:** `  ⟡ <content>` with ⟡ in accent-dim, content in main text.
5. **Code block:** `  · <lang>` dim label, then lines with ░ left border in
   accent-dim and code-bg extending to col 70.
6. **Tool call header:** `  │ bash` (accent-dim).
7. **Tool command:** `  │ $ <command>` (main text on panel-bg).
8. **Tool execution:** `  │ <spinner> running (N.Ns)` (spinner accent, "running"
   dim, elapsed main).
9. **Tool output:** `  │ <line>` (dim on panel-bg, wrap col 70).
10. **Error:** `  ⚠ <message>` (error color, bold).

Turn separator: blank line, `  ─────` in dim, blank line — only between turns.

## Streaming parser for `<think>...</think>`

**Contract:**
- Per turn, two parallel buffers accumulate: thinking-content and
  response-content.
- Bytes inside `<think>...</think>` go to thinking-content. Bytes outside go to
  response-content. The tag bytes themselves never appear in either buffer.
- SSE chunks may split a tag across a chunk boundary. The parser must NEVER emit a
  character that is or could become part of a tag. If the tail of
  received-but-uncommitted input is a prefix of `<think>` or `</think>`, hold
  those bytes in a small lookahead buffer (max 8 chars, the length of `</think>`)
  until enough has arrived to commit them as tag (drop) or non-tag (flush to the
  active buffer).
- Implementation is naturally a state machine; suggested states `normal` and
  `thinking`.

**Smoke test (the oracle):** feed `"before<think>secret</think>after"` to the
parser one byte at a time. After the last byte, response-content must equal
`"beforeafter"` exactly and thinking-content must equal `"secret"` exactly. At no
intermediate step should any of the 15 tag characters appear in either output
buffer.

## Live region — idempotent redraw

This is the most subtle part of the program. Read the contract before writing any
rendering code.

**Contract:**
- After frame N renders, the visible screen state inside the live region must be
  identical regardless of what frame N-1 drew or where it left the cursor.
- Each frame: (a) position the cursor at the top-left of the live region — both
  row AND column, explicitly; (b) clear the entire live region from that position
  forward; (c) write the new content; (d) record whatever geometry frame N+1 needs
  to re-enter at the same top-left.
- Do not assume rendered content ends in a newline. Streaming half-lines is the
  common case.
- Soft-wrapping interacts badly with any redraw scheme that counts lines, because
  one logical line can occupy multiple visual lines. Either disable line wrap for
  the live region (`\e[?7l` at startup, `\e[?7h` at exit) or count visual lines,
  not newline characters.

**Anti-pattern to avoid:** `move-cursor-up(n) + clear-to-end-of-screen + render`.
Cursor-up preserves the column. Clear-to-end-of-screen only clears from the cursor
position forward. If the previous frame ended mid-line (the streaming case), these
two together strand all the content to the left of that column on the top line of
the live region — a smear of stale prefixes that grows as characters stream in.
This is the specific failure mode the contract above prevents.

**Smoke test (the oracle):** stream the string `"abcdefghij"` one character at a
time into an agent-response block. After the last character, the response line
must read exactly `  ⟡ abcdefghij` with no characters to the left of `  ⟡` and no
repeated prefixes anywhere on screen. If you see anything resembling
`aababcabcd…`, the redraw is wrong.

**Frame loop:** a per-turn animation worker under the per-turn cancellation scope,
~33ms tick. Each tick reads the streaming buffers, builds the live region
top-to-bottom (committed user → thinking → response → tools in progress → waiting
indicator), writes the frame atomically wrapped in synchronized-output begin/end,
flushes.

## Animations
1. **Idle wait** (no tokens yet): `  ● thinking...` — ● color lerped between
   accent-dim and accent at 1Hz; dots cycle `""` → `"."` → `".."` → `"..."` →
   `""` every 600ms total.
2. **Active thinking** (state=thinking, streaming): append ▎ to the last visible
   thinking line; ▎ alpha pulses at 2Hz between accent-dim and accent.
3. **Response streaming** (state=normal, streaming): leading ⟡ pulses accent-dim ↔
   accent at 1Hz. When the stream finishes, ⟡ settles to accent-dim.
4. **Tool execution:** braille frames cycle 80ms in accent; "running" in dim with
   a traveling shimmer where one character briefly brightens to main text,
   advancing left→right at 120ms per char; elapsed `(N.Ns)` in main text, updated
   every 100ms.

## HTTP + SSE

**Contract:**
- POST a JSON body to the chat completions endpoint with `stream: true` and the
  bash tool spec attached.
- Parse the response as Server-Sent Events. Each event is `data: <json>\n\n` or
  `data: [DONE]\n\n`.
- For each event, extract `delta.content` (assistant text) and `delta.tool_calls`
  (tool invocations) in arrival order, appending to the thread-safe streaming
  buffers the animation worker reads.
- The HTTP code path MUST NOT write to the terminal. Only the animation worker
  renders.
- The renderer must never display a partial JSON event, a `data:` prefix, or the
  `[DONE]` sentinel.

Read by SSE event boundary (`\n\n`), not by line, to keep events whole. See the
profile's `http` idiom for the language-specific realization.

## Bash tool
OpenAI-compatible tool, name `bash`, single arg `command` (string). Execute via
the profile's `subprocess` idiom as `sh -c "<command> 2>&1"` so stdout and stderr
combine into a single output stream. While the subprocess is alive, the rendered
tool block shows the executing spinner with elapsed time. As output arrives, it
streams as tool-output lines.

## Cancellation

**Contract:**
- A user turn is a single unit of cancellable work, encompassing the HTTP
  connection, the animation worker, and any tool subprocess.
- Ctrl+C during a turn kills all three together and returns control to the prompt.
  The program does NOT exit.
- Ctrl+C at the idle prompt is a no-op or a clean prompt redraw — never an exit.
- The only exits are Ctrl+D and typing `exit`. Both emit the closing banner.

Use the language's per-turn cancellation scope (see the profile's `cancellation`
idiom). The subprocess is the resource most likely to escape an automatic
teardown — kill it explicitly.

## Cleanup

**Contract:**
- The terminal cursor must be visible after the program exits, whether the exit
  was clean (Ctrl+D, `exit`), via SIGINT (shouldn't exit, but if it does), or via
  uncaught exception.
- Terminal color, style, and any mode bits (line wrap, cursor visibility) toggled
  at startup must be restored to their startup values.

Guard the streaming regions for hide/show cursor, and use an exit handler for the
global reset.

## File structure
Section banners as comments, in the order fixed by the profile's `section_order`.
The base agent uses at least:
```
;; ===== ANSI HELPERS =====
;; ===== PALETTE & GLYPHS =====
;; ===== BANNER =====
;; ===== STREAMING PARSER =====
;; ===== TEXT TYPE RENDERERS =====
;; ===== ANIMATIONS & LIVE REGION =====
;; ===== HTTP + SSE =====
;; ===== BASH TOOL =====
;; ===== AGENT LOOP =====
;; ===== MAIN =====
```
(The numbered planning docs add `PROMPT HISTORY`, `COMMAND SYSTEM`, and
`RAW-MODE LINE EDITOR`.)

Length ~600-800 lines, idiomatic {{LANG}}. No tests, minimal error handling beyond
cancellation.

## Before you write a line of code
Write a one-paragraph mental model of each of the following, and keep it in a
comment at the top of the relevant section. Implementing without these will
produce subtle bugs.

1. **Redraw invariant.** What property does your redraw guarantee, and what
   specific byte sequence enforces it? Trace it against the Live-region smoke test.
2. **Tag-spanning parser invariant.** What property does your parser guarantee
   about chunks that split a `<think>`/`</think>` tag, and how does the lookahead
   buffer enforce it? Trace it against the Streaming-parser smoke test.
3. **Cancellation reach.** Which resources does the per-turn cancellation scope
   actually free, and which need explicit handlers? In particular, is the
   subprocess inside the scope or outside it?
