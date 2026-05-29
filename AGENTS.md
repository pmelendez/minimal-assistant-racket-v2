# AGENTS.md

Guidance for AI agents working in this repository.

## What this is

A single-file, polished terminal coding-agent spike written in Racket. It talks
to a local Ollama instance (OpenAI-compatible API) over SSE streaming, renders an
append-mode TUI with a per-turn animated "live region," parses `<think>` blocks,
and can run shell commands via a `bash` tool.

The complete design spec lives in `prompt.md` — read it before changing rendering,
streaming, or cancellation behavior. It contains the contracts and smoke tests the
implementation is built to satisfy.

## Run / build

```bash
racket agent.rkt          # run the agent
raco make agent.rkt       # byte-compile (output in compiled/)
```

Requirements:
- Racket with the standard distribution only — **no external packages** beyond
  what ships with Racket (`net/http-easy`, `racket/json`, `racket/system`,
  `racket/format`, etc.). Do not add dependencies.
- Ollama serving an OpenAI-compatible endpoint at
  `http://localhost:11434/v1/chat/completions`.
- Model is read from `AGENT_MODEL` (see `MODEL` in `agent.rkt`); use
  `deepseek-r1` to exercise visible `<think>` blocks, `llama3.2` otherwise.

There is no test suite. The renderer and parser are `provide`d
(`(all-defined-out)`) so a harness could drive them, but none exists in-repo.

## Project layout

- `agent.rkt` — the entire program (~950 lines), organized by section banners:
  `ANSI HELPERS`, `PALETTE & GLYPHS`, `BANNER`, `STREAMING PARSER`,
  `TEXT TYPE RENDERERS`, `ANIMATIONS & LIVE REGION`, `HTTP + SSE`, `BASH TOOL`,
  `AGENT LOOP`, `PROMPT HISTORY`, `COMMAND SYSTEM`, `RAW-MODE LINE EDITOR`, `MAIN`.
  Keep this order.
- `commands/` — slash-command extension files (see below).
- `prompt.md` — the authoritative design spec and source of the invariants below.
- `.thread/history` — persisted prompt history, one entry per line (newlines
  encoded as `\n`). Created at runtime; not source.
- `hello.c`, `compiled/` — scratch / build artifacts, not part of the design.

## Slash-command extension point (`commands/`)

Drop any `*.rkt` file into `commands/` to add slash commands. The agent
discovers them at startup with no registry to edit.

**File contract** — each file must provide one binding `commands`, a list of
plain hashes:

```racket
#lang racket
(provide commands)
(define commands
  (list (hash 'name    "greet"          ; string, no slash, no spaces
              'summary "Say hello"      ; one line shown in the autocomplete menu
              'run     (lambda (arg ctx)
                         ; arg: raw string after the command name (may be "")
                         ; ctx: hash with keys 'print and 'commands
                         ((hash-ref ctx 'print) (string-append "hello " arg))))))
```

**`ctx` keys:**
- `'print` — `(-> string? void)`: output one line to the terminal.
- `'commands` — `(listof hash?)`: the full command table (used by `/help`).

**Rules:**
- A broken file is skipped at startup with a dim warning; other commands still work.
- Last-loaded-wins on duplicate names (a warning is printed).
- The table is sorted alphabetically at load time.

## Critical invariants — do not break these

These are the subtle, bug-prone contracts. Each has a smoke test in `prompt.md`.

1. **Cursor primitives.** No ANSI primitive resets the column on its own. The only
   thing that moves to column 0 is the explicit `CR`. Every call site that needs
   column 0 emits `CR` itself; `cursor-up` is purely vertical. Keep this symmetry —
   asymmetric move/clear helpers are how the live region smears.

2. **Live-region redraw.** Each frame must produce identical visible output
   regardless of the previous frame. The enforced byte sequence is:
   `CR` → `cursor-up(prev-lines-1)` → `CLR-EOS` → write lines → record line count.
   Line wrap is disabled (`\e[?7l`) during a turn so one logical line == one visual
   line. Never use the `cursor-up + clear-to-end-of-screen` anti-pattern without a
   leading `CR` (see `prompt.md` for why; smoke test: streaming `"abcdefghij"` must
   never produce `aababcabcd…`).

3. **Tag-spanning parser.** The `<think>`/`</think>` parser must never emit a byte
   that is, or could become, part of a tag. `pending` holds the in-flight prefix;
   the lookahead is bounded by the 8-char `</think>`. Smoke test: feeding
   `"before<think>secret</think>after"` byte-by-byte yields response `"beforeafter"`
   and thinking `"secret"`, with no tag char ever appearing in either buffer.

4. **HTTP never draws.** The SSE/HTTP code path mutates only the shared streaming
   buffers (under the per-turn lock). Only the animation thread writes to the
   terminal. The renderer must never show a partial JSON event, a `data:` prefix,
   or `[DONE]`.

5. **Cancellation reach.** A turn is one cancellable unit. All turn work runs under
   a per-turn `custodian`; the SIGINT/`exn:break` handler stops the frame loop,
   kills the subprocess explicitly (`kill-subproc!` via `current-subproc` — the
   subprocess is the one resource the custodian doesn't fully reap), and shuts the
   custodian. Ctrl+C returns to the prompt; it never exits. The only exits are
   Ctrl+D and `exit`, both of which print the closing banner.

6. **Terminal cleanup.** Cursor visibility, SGR state, and mode bits (line wrap,
   cursor) toggled at startup must be restored on every exit path. `dynamic-wind`
   guards the streaming regions and raw-mode editor; a top-level handler in
   `module+ main` does the global reset.

## Conventions

- `#lang racket`, idiomatic Racket. Match the surrounding density of comments —
  each major section opens with a paragraph-length "mental model" comment; preserve
  and update those when you change the section's behavior.
- Colors/glyphs come from the "Bare · stone" palette defined in `PALETTE & GLYPHS`.
  Use the named bindings (`ink`, `accent`, `muted`, etc.), not literal RGB.
- Renderers return a list of strings, one per visual line, with no embedded
  newlines. New text categories go through the single `render-block` dispatcher.
- Shared turn state is mutated only under `with-lock`.

## When making changes

- If you touch rendering, streaming, or cancellation, re-trace the relevant smoke
  test in `prompt.md` by hand before considering the change done.
- Keep `agent.rkt` a single file with no new external dependencies.
- Don't reorder or remove the section banners.
