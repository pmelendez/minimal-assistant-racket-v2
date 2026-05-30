# 0003 — Design refresh (audit against the design bundle)

> Rendered for {{LANG}} from `langs/<lang>.toml`; tooling specifics are in the
> generated `CONVENTIONS.md` beside this file. Role references (e.g. "the
> raw-mode line editor") name behavior, not a specific symbol — implement
> them idiomatically.

Audit the live **terminal-native design bundle** and bring `{{CORE_FILE}}` into
full compliance with whatever the bundle specifies that the current
implementation has not yet covered.

Read the invariants doc (`{{INVARIANTS}}`) and the design spec (`{{SPEC}}`)
before writing a line of code. All rendering changes must preserve the invariants
those documents describe (cursor discipline, live-region idempotence,
HTTP-never-draws, cancellation reach, terminal cleanup).

> **Note for cross-language runs:** this doc is the one most likely to drift
> between languages, because it audits against an *external* design source and
> records findings inline. To keep runs comparable, point every language at the
> **same** bundle URL/content and the same gap-analysis table below. The Findings
> section is an *output* of each run — start it empty (see the marker at the end)
> so each language records its own, and compare findings across languages
> afterward.

---

## Step 0 — Fetch and read the design bundle

The bundle is hosted at the URL fixed for this experiment (supply it here — keep
it identical across all language runs):

```
<DESIGN_BUNDLE_URL>
```

A query parameter selects the entry point (an `index.html` that functions as the
README and master index). Fetch it (plain GET; if the endpoint requires an API
key, retry with the appropriate auth header). Read the full entry point before
touching code. The bundle may reference additional files (palette tokens,
component specs, animation timing sheets); fetch those the same way.

If the bundle cannot be fetched, stop and ask the user to supply the design
content directly before proceeding with any implementation.

---

## Step 1 — Gap analysis

After reading the bundle, compare each spec section against the current
implementation. The table below lists the areas most likely to have gaps;
validate or invalidate each entry against the actual bundle, and add any sections
the bundle covers that are not listed.

| Area | Current state | Likely gap |
|------|---------------|------------|
| **Palette tokens** | a small set of named color bindings in the palette section | Bundle may define additional tokens (selection, warning, success, surface) or rename existing ones |
| **Glyphs** | the working glyph set (user prompt, agent, thinking, tool bar, error, cursor, code-bar, braille) | Bundle may specify a fuller set or substitute specific Unicode points |
| **Response inline formatting** | fenced code blocks only — bold, italic, inline code rendered as literal characters | Bundle may specify inline markdown treatment |
| **Code block styling** | dim `· lang` header, indented body, no background or left bar | Bundle may specify a left gutter, background tint, or exact indentation |
| **Tool line** | single collapsed dim bullet (`ran <cmd> · 0.4s`) | Bundle may specify a different collapsed form or when/whether to expand |
| **Thinking block** | spinner (active) or dot (done) leading faint prose | Bundle may specify a distinct treatment or suppression in certain modes |
| **Turn separator** | a fixed-width hairline rule, one blank line each side | Bundle may set the width to terminal columns, or specify a different separator |
| **Banner / wordmark** | `<glyph> thread · model` — accent glyph, bold name, faint model | Bundle may revise wordmark copy, glyph, or layout |
| **Input field** | a short prefix glyph + buffer (wider in debug mode) | Bundle may specify placeholder text, max-width, or a different prefix glyph |
| **Error display** | error-colored bold message, wrapped | Bundle may use a softer inline style or a side gutter |
| **Autocomplete menu** | highlight glyph in accent, name in muted, summary in faint | Bundle may revise colors, highlight glyph, or row layout |
| **Spacing / rhythm** | blank line after banner; blank lines around the separator | Bundle may define a tighter or looser vertical rhythm |

Record your gap findings as a short **Findings** section in this file (append
below the `<!-- findings -->` marker) so the diff is auditable.

---

## Step 2 — Implementation

For each confirmed gap:

1. Make the smallest change that brings the implementation into compliance —
   resist rewriting adjacent code unless the bundle explicitly specifies it.
2. Update the named bindings in the palette section rather than inlining raw RGB
   literals at call sites. If the bundle introduces new tokens, add them there
   and reference them by name everywhere.
3. Renderers that change signature or behavior must still satisfy the
   **one-string-per-visual-line, no embedded newlines** contract so all existing
   call sites continue to work.
4. For inline markdown (if confirmed): add a small inline-render helper that
   returns a styled string, and call it from the response line renderer and any
   other plain-text render path the bundle says should support it. Do not pull in
   an external Markdown library — implement only the subset the bundle specifies.
5. For any animation timing changes: update the constants near the top of the
   **ANIMATIONS & LIVE REGION** section; do not hard-code new timings at call
   sites.

### What not to change

- The section-banner ordering in `{{CORE_FILE}}` (from the invariants doc).
- The per-turn state record fields or the subprocess-exec / streaming-completion
  signatures unless the bundle explicitly covers them.
- The `{{CMD_DIR}}` extension contract — command modules that work today must
  still work after this change.
- Any of the debug instrumentation points added in 0002.

---

## Invariants to honor (from the invariants doc / design spec)

1. **No terminal writes during streaming** — renderers only build string lists;
   only the animation thread writes to the terminal.
2. **Cursor/column discipline** — no new terminal primitive may leave the cursor
   at an indeterminate column. Every move that needs column 0 must emit `CR`
   itself.
3. **Single file, no new dependencies** — all changes stay in `{{CORE_FILE}}`
   (and optionally a style/token module it includes — still no external
   packages).
4. **Live-region idempotence** — after any rendering change, mentally trace the
   `"abcdefghij"` smoke test from the design spec's live-region section to
   confirm no smear regression.

---

## Deliverables

1. A **Findings** section appended to this file listing every gap discovered,
   with `confirmed` / `not-applicable` / `deferred` status for each.
2. The implementation changes in `{{CORE_FILE}}` (and `{{CMD_DIR}}` if any
   command styling is touched).
3. No changes to any file outside those two locations unless the bundle
   explicitly requires it.

---

## Manual smoke tests

Run these after implementing, regardless of which gaps were confirmed:

1. Start `{{RUN}}` — banner renders, no terminal artifacts on the first line.
2. Send a simple prose reply — confirm spacing and colors match the bundle.
3. Ask for a code block — confirm the block header and body match the bundle.
4. Ask the agent to run a shell command — confirm the tool line renders
   correctly.
5. Trigger a thinking block — confirm thinking block colors and glyphs match.
6. Run with `--debug` — confirm debug blocks still render cleanly after the
   hairline separator without corrupting the layout.
7. Type `/` at the prompt — confirm the autocomplete menu colors match the
   updated palette.
8. Resize the terminal mid-session — confirm no stale content from the live
   region survives after the next turn.

---

<!-- findings -->

## Findings

> Append your per-run findings here. Each row: Area · Status
> (`confirmed → fixed` / `not-applicable` / `deferred`) · Notes. Start empty.
