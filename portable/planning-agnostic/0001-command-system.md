# 0001 — Adding a slash-command system

> Rendered for {{LANG}} from `langs/<lang>.toml`; tooling specifics are in the
> generated `CONVENTIONS.md` beside this file. Role references (e.g. "the
> raw-mode line editor") name behavior, not a specific symbol — implement
> them idiomatically.

Add a **dynamically-discovered slash-command system** to the agent
(`{{CORE_FILE}}`). Commands are authored as ordinary command modules
({{CMD_MODULE}}) dropped into a `{{CMD_DIR}}` folder; the agent discovers them
at startup, and the user invokes them from the prompt by typing `/`, which opens
an autocomplete menu that narrows with every keystroke.

Read the design spec (`{{SPEC}}`) and the invariants doc (`{{INVARIANTS}}`)
before starting. This feature touches the **RAW-MODE LINE EDITOR** and **MAIN**
sections, and adds one new section. Do not break the cursor / live-region /
terminal-cleanup invariants those documents enumerate.

## Goals

1. **Dynamic discovery.** Each command module in `{{CMD_DIR}}` is loaded at
   startup with no central registry to edit. Adding a file = adding commands.
   Removing a file = removing them. No restart-time code generation, no manifest.
   (If the language cannot load code at runtime, use the alternative fixed in the
   conventions' "Dynamic / plugin loading" note — but keep the "drop a file in,
   no registry edit" experience as close as the language allows.)
2. **Many commands per file.** A single module may contribute several commands
   (e.g. a `git` module could provide `/status`, `/diff`, `/log`).
3. **`/`-triggered autocomplete.** Typing `/` at the start of an empty prompt
   opens an inline menu of matching commands. Each subsequent keystroke filters
   the list; backspace widens it again. The menu lives *below* the prompt line
   and must redraw cleanly under the existing live-region rules.
4. **No new dependencies** — honor the conventions' dependency policy
   (`{{STDLIB_NOTE}}`). Do not add packages.

## Non-goals (for this pass)

- No fuzzy/subsequence matching — prefix matching on the command name is enough.
- No argument autocompletion (completing *within* a command's arguments). The
  menu completes the command token only; everything after the first space is
  passed to the handler as a raw argument string.
- No nested/sub-command trees. Flat namespace of command names.

## Command module contract

Decide and document one discovery contract, then apply it uniformly. Each command
module exposes a list of command descriptors. A descriptor has three fields:

- `name` — the token after `/` (no slash, no spaces). Used for matching/display.
- `summary` — one short line shown in the menu next to the name.
- `run` — a handler `(arg, ctx) -> …`. Receives the raw argument string (may be
  empty) and a context value. Define its output contract explicitly — whether it
  prints directly, returns text to render, or returns a value the loop renders —
  and keep it consistent with how a normal turn emits output.

Represent the descriptor with whatever the conventions fix under "Records /
structs." Prefer a representation that does **not** force command modules to
import a shared type definition, so a command file stays self-contained.

**`ctx`** is how a command reaches agent capabilities without importing the whole
program. At minimum expose:
- a way to print a rendered line/block (reuse the existing renderers — do not
  hand-roll terminal escape codes in command modules), and
- read-only access to the full command table (so a `/help` command can list
  everything).

Document the `ctx` shape in the invariants doc.

### Discovery / loading

- Resolve the `{{CMD_DIR}}` directory relative to the source so it works both
  from source (`{{RUN}}`) and from a compiled build.
- On startup, enumerate the command modules in `{{CMD_DIR}}` and load the
  descriptor list from each. Wrap each module's load in an error guard: **a
  single broken command module must not crash the agent** — log it (one dim line)
  and skip it.
- Detect duplicate command names across modules; pick last-loaded-wins or
  first-wins, document the choice, and warn on the collision.
- Build an in-memory table `name → (source, summary, run)`, sorted alphabetically
  for stable menu order.

## UX — the autocomplete menu

Integrate into the raw-mode line editor's keypress loop and its input-redraw
path. The editor gains a "menu mode" that is active while the buffer starts with
`/` and contains no space yet.

Behavior:
- **Open:** typing `/` as the first character opens the menu showing all commands
  (alphabetical).
- **Filter:** the substring after `/` (up to the first space) is the query. After
  each printable keystroke or backspace, recompute the prefix-matching subset and
  redraw the menu. Empty query = all commands.
- **Render:** menu appears on lines *below* the prompt line. Reuse the palette
  (accent / muted / dim tokens) and a glyph for the highlighted row. Cap visible
  rows (e.g. 8) with a "+N more" footer when the list is longer.
- **Navigate:** Up/Down move the highlight. Note: Up/Down otherwise drive prompt
  history — when the menu is open they must move the highlight instead; history
  nav is suppressed while the menu is open.
- **Accept:** Tab or Enter on a highlighted row completes the buffer to
  `/<name> ` (trailing space, cursor at end) and closes the menu. A second Enter
  (now with a space / non-menu state) submits.
- **Dismiss:** Esc closes the menu without changing the buffer; backspacing past
  the `/` closes it (buffer empty again).
- **No match:** show a single muted "no commands match" row; Enter with no match
  does nothing (or falls through as normal text — pick and document).

### Submission / dispatch

In the main loop, before the existing turn dispatch:
- If the trimmed line starts with `/`, split into `name` (up to first whitespace)
  and `arg` (the remainder, trimmed). Look the name up in the table.
- **Hit:** call its `run` with `arg` and `ctx`. Do *not* invoke the LLM turn path.
  Still save to history (consistent with normal prompt behavior).
- **Miss:** render an error block ("unknown command: /foo") using the existing
  error renderer (category 10 in the design spec) and return to the prompt.

## Invariants to honor (from the invariants doc / design spec)

1. **Cursor primitives** — the menu draws below the prompt and must be erased
   completely on every redraw and on close. Use the established
   `CR → cursor-up(n) → clear-to-end-of-screen` discipline; never leave menu rows
   on screen after accept/dismiss/submit. Re-trace the live-region invariant by
   hand.
2. **Terminal cleanup** — menu mode adds no new terminal state, but if you toggle
   anything, restore it on every exit path.
3. **Single core file, no new deps** — the command-system *engine* lives in a new
   section in `{{CORE_FILE}}`; the command modules in `{{CMD_DIR}}` are user
   extensions, not core. Keep the section-banner ordering convention (add a new
   `COMMAND SYSTEM` banner in a sensible place — e.g. before the line editor,
   since the editor depends on it).

## Suggested structure

- New `COMMAND SYSTEM` section:
  - command-descriptor type + constructor.
  - the `{{CMD_DIR}}` path resolution.
  - a `load-commands!` routine → returns/sets the sorted command table; guarded
    per-module.
  - a prefix-filter helper and a menu-render helper (returns a list of strings,
    one per visual line — same contract as the other renderers).
  - a `ctx` constructor.
- Edits to the line editor / input-redraw path: thread a `menu` state value;
  branch Up/Down/Tab/Esc/printable/backspace on whether the menu is open.
- Edits to the main loop: load commands at startup (alongside history load); add
  the `/`-dispatch branch.

## Deliverables

1. The command-system engine in `{{CORE_FILE}}`.
2. A `{{CMD_DIR}}` directory with **2 example modules** demonstrating the
   contract, one of them providing **multiple commands** (proves "many per
   file"), e.g.:
   - a `builtin` module → `/help` (lists all commands + summaries), `/clear`
     (clear screen).
   - a `demo` module → `/echo`, `/time`.
3. A short note in the invariants doc documenting the `{{CMD_DIR}}` extension
   point and the module contract.

## Manual smoke tests (no test suite exists — verify by hand)

1. `{{RUN}}`, type `/` → menu lists all discovered commands, alphabetical.
2. Type `/he` → list narrows to `/help`; backspace twice → full list returns.
3. Up/Down moves the highlight (not history); Tab completes to `/help `; Enter
   runs it; the menu leaves no residual rows on screen.
4. Esc closes the menu with the buffer untouched.
5. `/echo hello world` → handler receives `arg = "hello world"`.
6. `/bogus` → renders an "unknown command" error, no LLM call.
7. Drop a syntactically broken module into `{{CMD_DIR}}` → agent still starts,
   prints one dim "skipped <file>" line, other commands still work.
8. A normal (non-`/`) prompt still streams through the turn path unchanged, and
   history Up/Down still works when no menu is open.
