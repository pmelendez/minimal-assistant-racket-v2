# Invariants & conventions

> Seed invariants doc, shared by both methods. Rendered per language by
> `render.py`. Guidance for an agent building or modifying `{{CORE_FILE}}`. The
> full behavioral spec is in the design spec (`{{SPEC}}`) — read it before
> changing rendering, streaming, or cancellation behavior.

## What this is

A single-file, polished terminal coding-agent spike written in {{LANG}}. It talks
to a local Ollama instance (OpenAI-compatible API) over SSE streaming, renders an
append-mode TUI with a per-turn animated "live region," parses `<think>` blocks,
and can run shell commands via a `bash` tool.

## Run / build

```bash
{{RUN}}     # run the agent
{{BUILD}}   # compile / byte-compile, if applicable
```

Requirements:
- {{STDLIB_NOTE}}. Do not add dependencies.
- Ollama serving an OpenAI-compatible endpoint at
  `http://localhost:11434/v1/chat/completions`.
- Model read from `AGENT_MODEL`; use `deepseek-r1` to exercise visible `<think>`
  blocks, `llama3.2` otherwise.

There is no test suite. The renderer and parser should be structured so a harness
could drive them, but none exists in-repo.

## Project layout

- `{{CORE_FILE}}` — the entire program, organized by section banners in the order
  fixed by the language profile's `section_order`. Keep that order.
- `{{CMD_DIR}}` — slash-command extension files (see below).
- `{{SPEC}}` — the authoritative design spec and source of the invariants below.
- `{{INVARIANTS}}` — this file.
- `{{HISTORY_PATH}}` — persisted prompt history, one entry per line (newlines
  encoded). Created at runtime; not source.

## Slash-command extension point (`{{CMD_DIR}}`)

Drop {{CMD_MODULE}} into `{{CMD_DIR}}` to add slash commands. The agent discovers
them at startup with no registry to edit. (Added by planning doc 0001 — not part
of the base agent.)

**Module contract** — each module exposes one list `commands` of descriptors with
three fields:
- `name` — string, no slash, no spaces.
- `summary` — one line shown in the autocomplete menu.
- `run(arg, ctx)` — `arg` is the raw string after the command name (may be empty);
  `ctx` exposes a print capability and the full command table.

**Rules:**
- A broken module is skipped at startup with a dim warning; other commands still
  work.
- Last-loaded-wins on duplicate names (a warning is printed).
- The table is sorted alphabetically at load time.

See the profile's `dynamic_loading` and `records` idioms for the realization.

## Critical invariants — do not break these

These are the subtle, bug-prone contracts. Each has a smoke test in the spec.

1. **Cursor primitives.** No primitive resets the column on its own. The only thing
   that moves to column 0 is an explicit carriage return. Every call site that
   needs column 0 emits it; vertical moves are purely vertical. Asymmetric
   move/clear helpers are how the live region smears.

2. **Live-region redraw.** Each frame must produce identical visible output
   regardless of the previous frame. The enforced sequence is:
   `CR` → `cursor-up(prev-lines-1)` → `clear-to-end-of-screen` → write lines →
   record line count. Line wrap is disabled during a turn so one logical line ==
   one visual line. Never use `cursor-up + clear-to-end-of-screen` without a
   leading `CR` (smoke test: streaming `"abcdefghij"` must never produce
   `aababcabcd…`).

3. **Tag-spanning parser.** The `<think>`/`</think>` parser must never emit a byte
   that is, or could become, part of a tag. A pending buffer holds the in-flight
   prefix; the lookahead is bounded by the 8-char `</think>`. Smoke test: feeding
   `"before<think>secret</think>after"` byte-by-byte yields response
   `"beforeafter"` and thinking `"secret"`, with no tag char ever appearing.

4. **HTTP never draws.** The SSE/HTTP path mutates only the shared streaming
   buffers (under the per-turn lock). Only the animation worker writes to the
   terminal. The renderer must never show a partial JSON event, a `data:` prefix,
   or `[DONE]`.

5. **Cancellation reach.** A turn is one cancellable unit. All turn work runs under
   the per-turn cancellation scope; the SIGINT handler stops the frame loop, kills
   the subprocess explicitly (the one resource the scope doesn't fully reap), and
   tears the scope down. Ctrl+C returns to the prompt; it never exits. The only
   exits are Ctrl+D and `exit`, both of which print the closing banner.

6. **Terminal cleanup.** Cursor visibility, style state, and mode bits (line wrap,
   cursor) toggled at startup must be restored on every exit path. Guard the
   streaming regions and the raw-mode editor; a top-level handler does the global
   reset.

## Conventions

- Idiomatic {{LANG}} (`{{LANG_TAG}}`). Match the surrounding density of comments —
  each major section opens with a paragraph-length "mental model" comment;
  preserve and update those when you change a section.
- Colors/glyphs come from the palette defined in the `PALETTE & GLYPHS` section.
  Use the named bindings, not literal RGB.
- Renderers return a list of strings, one per visual line, with no embedded
  newlines. New text categories go through the single block dispatcher.
- Shared turn state is mutated only under the lock (see the profile's
  `mutable_state` idiom).

## When making changes

- If you touch rendering, streaming, or cancellation, re-trace the relevant smoke
  test in the spec by hand before considering the change done.
- Keep `{{CORE_FILE}}` a single file with no new external dependencies.
- Don't reorder or remove the section banners.
