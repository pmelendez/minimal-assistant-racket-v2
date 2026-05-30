# Meta-prompt 0004 — response format highlighting

## Generation instructions (keep verbatim)

Create a planning doc at `planning/0004-<short-description>.md`, targeting the
agent written in `{{LANG}}`. Read the language profile (`langs/<lang>.toml`) first and write the doc
in that language's terms: resolve all tooling references from its glossary and
apply its idiom notes. The doc must contain **no placeholder tokens**.

Use this exact section structure, in order: one-paragraph intent → **Goals** →
**Non-goals (for this pass)** → **Palette additions** → **Inline Markdown
rendering** → **Code block highlighting** (JSON / YAML / generic) → **Code block
frame** → **Changes to the response-segment parser** → **Invariants to honor** →
**Suggested implementation order** → **Manual smoke tests**. You may add detail;
do not weaken or drop any locked item below.

---

## The idea

Add syntax highlighting and Markdown inline formatting to the agent response
renderer. When the LLM returns code, JSON, YAML, or Markdown-structured prose,
the terminal renders it with palette-appropriate color cues instead of a flat dim
block. The feature is entirely inside the text-type renderers section and touches
the response-segment parser, the response line renderer, and the code-segment
branch — no line editor, HTTP, or animation-thread changes.

### Locked goals
- **Inline Markdown:** bold (`**…**`/`__…__`), italic (`*…*`/`_…_`), inline code
  (`` `…` ``), and ATX headers (`#`/`##`/`###`) are visually distinct.
- **Fenced code highlighting:** JSON and YAML get per-token color; all other
  languages get a lighter generic pass (strings, numbers, comments).
- **Zero new dependencies:** standard string/regex facilities only; no packages,
  no external processes.
- **Palette consistency:** all new colors come from palette constants; no raw RGB
  outside the palette section. Add exactly two: `str-c = (152 190 140)` (muted
  green, string values), `num-c = (190 160 110)` (warm amber, numbers/booleans).

### Locked non-goals
- No full per-language keyword sets — generic highlighting is enough.
- No nested inline Markdown (bold+italic together) — one level.
- No tables, blockquotes, or ordered lists — ATX headers and spans only.
- No strict error recovery for malformed JSON/YAML — best-effort, never abort
  rendering on a parse failure.

### Locked contracts
- **Inline helper** `render-inline-md(line) -> styled line`: applies bold →
  italic → inline-code transforms in order, each wrapping the captured group with
  style codes + trailing reset; left-to-right first-match wins on overlap.
- **ATX headers** handled in the parser, not inline: a line matching
  `^#{1,3}\s+(.*)` becomes a `header(level, text)` segment; rendered with a base
  indent + level indent (0/2/4) + accent + bold, no glyph, blank line after.
- **Per-language dispatch** `highlight-code-line(lang, line)` → json / yaml(yml)
  / generic. Each returns a single styled string of the **same printable width**
  as the input (only style codes added, no characters inserted/removed).
- **JSON tokens:** object key (`"…":`) accent; string value str-c; number num-c;
  bool/null bold+accent-dim; structural (`{}[]:,`) muted. Longest-match
  left-to-right scan; quoted-string scanner handles `\"` escapes.
- **YAML (first match):** comment line → full dim; `key:` → key accent, `:`
  muted; `- ` bullet → `-` accent-dim; bare string → str-c; number/bool → num-c
  or bold. Scalars after `key:` reuse the JSON value scan.
- **Generic (incl. empty lang):** `"…"`/`'…'` → str-c; `//`/`#`/`--` to EOL →
  dim; numeric → num-c; else default.
- **Code frame:** code-bg fill extends each line to column 70 (pad then reset);
  the left-border glyph gains accent-dim foreground.
- **Parser:** add the `header(level, text)` segment to the existing
  `text` / `code-open(lang)` / `code(s)` segment set.

### Locked invariants
- Column math: the word-wrap helper may receive strings already containing style
  codes — the visual-length measure must strip terminal escapes before counting.
- No embedded newlines — one input line → one output line.
- Reset discipline — every highlight function ends with a reset.
- The response line renderer still returns a list of strings, one per visual
  line.

### Locked smoke-test oracles
1. Markdown with headers/emphasis → headers accent+bold; `**bold**` bold;
   `_italic_` italic; `` `inline` `` accent-dim.
2. JSON example → keys accent, string values str-c green, numbers num-c,
   structural chars muted.
3. YAML example → keys accent, comments dim, booleans bold.
4. Python/shell snippet → strings and comments tinted; no crash on unknown lang.
5. Long mixed prose+code stream → end-of-line cursor animation still blinks; no
   stale style sequences after finalize.
6. Plain prose with no Markdown → output identical to before; no stray `*`/`_`
   left unprocessed.
