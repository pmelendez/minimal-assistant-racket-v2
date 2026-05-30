# Meta-prompt 0001 — slash-command system

## Generation instructions (keep verbatim)

Create a planning doc at `planning/0001-<short-description>.md`, targeting the
agent written in `{{LANG}}`. Read the language profile (`langs/<lang>.toml`) first and write the doc
in that language's terms: resolve all tooling references (file names, run/build
commands, libraries, the dependency policy) from its glossary and apply its idiom
notes. The doc you produce must contain **no placeholder tokens**.

Use this exact section structure, in order: one-paragraph intent → **Goals** →
**Non-goals (for this pass)** → **Command module contract** → **UX — the
autocomplete menu** → **Invariants to honor** → **Suggested structure** →
**Deliverables** → **Manual smoke tests**. You may add detail and language-
specific guidance; do not weaken or drop any locked item below.

---

## The idea

Add a dynamically-discovered slash-command system to the agent. Commands are
authored as ordinary command modules dropped into a `commands/` folder; the agent
discovers them at startup with no central registry to edit. The user invokes them
by typing `/` at an empty prompt, which opens an inline autocomplete menu that
narrows as they type. A command runs locally — it does **not** hit the LLM.

This feature touches the raw-mode line editor and the main loop, and adds one new
core section. It must not break the cursor / live-region / terminal-cleanup
invariants the design spec and invariants doc enumerate.

### Locked goals
- **Dynamic discovery:** each module in `commands/` is loaded at startup; adding
  or removing a file adds or removes commands; no manifest, no codegen.
- **Many commands per file:** one module may contribute several commands.
- **`/`-triggered autocomplete:** `/` at the start of an empty prompt opens a menu
  of matching commands; each keystroke filters (prefix match), backspace widens;
  the menu lives *below* the prompt line and redraws under live-region rules.
- **No new dependencies** beyond the conventions' dependency policy.

### Locked non-goals
- No fuzzy/subsequence matching — prefix match on the command name only.
- No argument autocompletion — the menu completes the command token only;
  everything after the first space is passed to the handler as a raw string.
- No nested/sub-command trees — a flat namespace.

### Locked contracts
- **Command descriptor:** three fields — `name` (token after `/`, no slash/space),
  `summary` (one line for the menu), `run(arg, ctx)` (handler; `arg` is the raw
  string after the name, may be empty). Choose a representation that does not
  force command modules to import a shared type.
- **`ctx`:** at minimum exposes (a) a way to print a rendered line/block reusing
  the existing renderers — no hand-rolled escape codes in modules — and (b)
  read-only access to the full command table.
- **Discovery/loading:** resolve `commands/` relative to source; load each
  module's descriptors guarded by an error handler so **one broken module never
  crashes the agent** (log one dim line, skip); detect duplicate names with a
  documented winner + warning; build an alphabetically-sorted name→descriptor
  table.
- **Dispatch:** a trimmed line starting with `/` splits into name + arg; a hit
  runs the handler locally (no LLM turn) and is still saved to history; a miss
  renders an "unknown command" error block.

### Locked invariants
- Cursor primitives: the menu draws below the prompt and is fully erased on every
  redraw and on close — never leaves residual rows after accept/dismiss/submit.
- Up/Down move the menu highlight while the menu is open (history nav suppressed);
  Tab/Enter complete to `/<name> ` (trailing space) and close; Esc closes
  unchanged; backspacing past `/` closes.
- Single core file, no new deps; the command engine is core, the modules are user
  extensions; preserve the section-banner ordering.

### Locked smoke-test oracles
1. Type `/` → menu lists all commands alphabetically.
2. `/he` narrows to `/help`; backspacing restores the full list.
3. Up/Down moves the highlight (not history); Tab completes `/help `; Enter runs
   it; no residual menu rows remain.
4. Esc closes the menu with the buffer untouched.
5. `/echo hello world` → handler receives `arg = "hello world"`.
6. `/bogus` → "unknown command" error, no LLM call.
7. A broken module in `commands/` → agent still starts, prints one dim "skipped"
   line, other commands still work.
8. A normal prompt still streams through the turn path; history Up/Down still
   works when no menu is open.

### Required deliverables to call out
- The command engine in the core file.
- A `commands/` directory with **2 example modules**, one providing **multiple
  commands** (e.g. a builtin module with `/help` + `/clear`, a demo module with
  `/echo` + `/time`).
- A note in the invariants doc documenting the `commands/` extension point.
