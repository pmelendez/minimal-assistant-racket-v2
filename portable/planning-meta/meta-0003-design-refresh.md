# Meta-prompt 0003 — design refresh (audit against the design bundle)

## Generation instructions (keep verbatim)

Create a planning doc at `planning/0003-<short-description>.md`, targeting the
agent written in `{{LANG}}`. Read the language profile (`langs/<lang>.toml`) first and write the doc
in that language's terms: resolve all tooling references from its glossary and
apply its idiom notes. The doc must contain **no placeholder tokens**.

Use this exact section structure, in order: one-paragraph intent → **Step 0 —
Fetch and read the design bundle** → **Step 1 — Gap analysis** (with the table
below) → **Step 2 — Implementation** → **Invariants to honor** → **Deliverables**
→ **Manual smoke tests** → an empty **Findings** section under a `<!-- findings
-->` marker. You may add detail; do not weaken or drop any locked item below.

> **Cross-language consistency note:** to keep runs comparable, every language run
> must point at the **same** design bundle URL and use the **same** gap-analysis
> table. Bake the fixed bundle URL into the generated doc. The Findings section is
> a per-run *output* — generate it empty.

---

## The idea

Audit the live terminal-native design bundle and bring the agent's core file into
full compliance with whatever the bundle specifies that the current
implementation hasn't yet covered. Make the *smallest* change per confirmed gap;
do not rewrite adjacent code. All rendering changes preserve the invariants
(cursor discipline, live-region idempotence, HTTP-never-draws, cancellation
reach, terminal cleanup).

The fixed design bundle URL for this experiment:

```
<DESIGN_BUNDLE_URL>
```

### Locked goals
- Fetch and fully read the design bundle entry point (and any files it
  references) before touching code. If it can't be fetched, stop and ask the user
  for the design content.
- Produce a gap analysis from the table below: validate or invalidate each row
  against the actual bundle, and add any sections the bundle covers that aren't
  listed. Record results in the Findings section with `confirmed` /
  `not-applicable` / `deferred` status.
- Implement each confirmed gap with the minimal compliant change.

### Locked gap-analysis table (use verbatim)

| Area | Current state | Likely gap |
|------|---------------|------------|
| Palette tokens | small set of named color bindings | additional/renamed tokens |
| Glyphs | working glyph set (user, agent, thinking, tool bar, error, cursor, code-bar, braille) | fuller set / substituted Unicode points |
| Response inline formatting | fenced code blocks only; bold/italic/inline-code literal | inline markdown treatment |
| Code block styling | dim `· lang` header, indented body, no bg/bar | left gutter / bg tint / exact indent |
| Tool line | single collapsed dim bullet | different collapsed form / expansion rule |
| Thinking block | spinner (active) or dot (done) + faint prose | distinct treatment / suppression |
| Turn separator | fixed-width hairline, blank line each side | terminal-width / different separator |
| Banner / wordmark | `<glyph> thread · model` | revised copy / glyph / layout |
| Input field | short prefix glyph + buffer (wider in debug) | placeholder / max-width / prefix glyph |
| Error display | error-colored bold, wrapped | softer inline style / side gutter |
| Autocomplete menu | highlight glyph accent, name muted, summary faint | revised colors / glyph / row layout |
| Spacing / rhythm | blank line after banner; blanks around separator | tighter/looser vertical rhythm |

### Locked non-goals (what not to change)
- The section-banner ordering in the core file.
- The per-turn state record fields or the subprocess-exec / streaming-completion
  signatures, unless the bundle explicitly covers them.
- The `commands/` extension contract — modules that work today must keep working.
- The debug instrumentation points from 0002.

### Locked invariants
- No terminal writes during streaming — renderers only build string lists.
- Cursor/column discipline — every move needing column 0 emits `CR` itself.
- Single file, no new dependencies (an included style/token module is fine).
- Live-region idempotence — re-trace the `"abcdefghij"` smoke test after changes.
- Renderers keep the one-string-per-visual-line, no-embedded-newlines contract;
  palette changes go through named bindings, not inline RGB; timing changes go
  through the animation constants, not call sites.

### Locked smoke-test oracles
1. Startup banner renders with no artifacts on the first line.
2. A prose reply matches the bundle's spacing and colors.
3. A code block's header and body match the bundle spec.
4. A shell-command tool line renders correctly.
5. A thinking block's colors and glyphs match.
6. A `--debug` run still renders debug blocks cleanly after the hairline.
7. The `/` autocomplete menu colors match the updated palette.
8. A mid-session terminal resize leaves no stale live-region content next turn.
