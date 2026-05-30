# 0004 — Response format highlighting

> Rendered for {{LANG}} from `langs/<lang>.toml`; tooling specifics are in the
> generated `CONVENTIONS.md` beside this file. Role references (e.g. "the
> raw-mode line editor") name behavior, not a specific symbol — implement
> them idiomatically.

Add **syntax highlighting and Markdown inline formatting** to the agent response
renderer in `{{CORE_FILE}}`. When the LLM returns code, JSON, YAML, or
Markdown-structured prose, the terminal should render it with palette-appropriate
color cues — not just a flat dim block.

Read the design spec (`{{SPEC}}`) and the invariants doc (`{{INVARIANTS}}`)
before starting. This feature is entirely inside the **TEXT TYPE RENDERERS**
section and touches the response-segment parser, the response line renderer, and
the code-segment branch of the render loop. No line editor, no HTTP, no animation
thread changes.

---

## Goals

1. **Inline Markdown styling** — bold, italic, inline code, and ATX headers are
   visually distinct within prose text segments.
2. **Fenced code block highlighting** — JSON and YAML blocks have per-token
   color. All other languages get a lighter generic pass (strings, numbers,
   comments) rather than a flat dim body.
3. **Zero new dependencies** — implement with the language's standard string /
   regex facilities only (`{{STDLIB_NOTE}}`). No packages, no external processes.
4. **Palette consistency** — all new colors come from the existing warm-dark
   palette constants. No raw RGB values are introduced outside the palette
   section.

## Non-goals (for this pass)

- Full language-aware keyword sets per language (Python, Rust, JavaScript…).
  Generic highlighting is enough; per-language keyword lists are a follow-up.
- Nested inline Markdown (e.g. bold + italic simultaneously). Handle one level.
- Table, blockquote, or ordered-list Markdown. ATX headers and spans only.
- Accurate error recovery for malformed JSON/YAML. Best-effort token coloring is
  acceptable; do not abort rendering on a parse failure.

---

## Palette additions

Add two new named colors in the palette section:

```
str-c = (152 190 140)   ; muted green — string values
num-c = (190 160 110)   ; warm amber — numbers / booleans
```

Use existing accent / accent-dim / muted / dim / bold / italic tokens for
everything else. No other additions.

---

## Inline Markdown rendering

A helper `render-inline-md : string -> string`.

Takes a single prose line (no embedded newlines) and returns a styled string
ready to write to the terminal. Apply these transforms in order:

| Pattern | Style |
|---|---|
| `**…**` or `__…__` | bold |
| `*…*` or `_…_` | italic |
| `` `…` `` | accent-dim foreground |

Implementation: scan for the outermost delimiters; each replacement wraps the
captured group in the relevant style codes + trailing reset. Because terminal
resets nest cleanly, order matters only for overlapping spans — overlaps are rare
enough in LLM output that left-to-right first-match wins is acceptable.

ATX headers (`# …`, `## …`, `### …`) are **not** inline — handle them in the
response-segment parser:
- A line matching `^#{1,3}\s` becomes a `header(level, text)` segment.
- Rendered as a base indent + level-dependent indent (0/2/4 spaces) + text styled
  with accent color + bold, no glyph. A blank line is emitted after.

All other text segments pass through `render-inline-md` before being handed to
the word-wrap helper.

---

## Code block highlighting

### Architecture

Replace the flat code-line render with a per-language dispatch:

```
highlight-code-line(lang, line):
  case lower(lang):
    "json"        -> highlight-json-line(line)
    "yaml" "yml"  -> highlight-yaml-line(line)
    else          -> highlight-generic-line(line)
```

Each function returns a single styled string **of the same printable width as the
input** — only style codes are added, no characters inserted or removed, so the
word-wrap column math stays correct.

### JSON highlighting

Tokenize each line with a simple left-to-right scanner over these token types:

| Token | Pattern | Color |
|---|---|---|
| Object key | `"…"` followed by `:` | accent |
| String value | `"…"` not followed by `:` | str-c |
| Number | `-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?` | num-c |
| Boolean / null | `true\|false\|null` | bold + accent-dim |
| Structural | `{` `}` `[` `]` `:` `,` | muted |

Scan left to right; match the longest applicable token at each position; wrap in
its style codes; advance past it. Characters that match nothing pass through
unstyled. A quoted-string scanner must handle `\"` escapes so a closing `"` inside
an escape does not terminate the token early.

### YAML highlighting

Line-by-line patterns (apply first match):

| Pattern | Color |
|---|---|
| Line starts with `#` (after optional whitespace) | full line dim (comment) |
| `key:` prefix (mapping key) | key portion in accent, `:` in muted |
| `- ` list bullet | `-` in accent-dim, rest normal |
| Bare string value | str-c |
| Number or boolean value (`true\|false\|null\|yes\|no`) | num-c or bold |

Values after `key:` get the same token scan as JSON values (reuse a
`highlight-scalar` helper).

### Generic highlighting

For all other `lang` values (including the empty string / unlabeled blocks):

| Pattern | Color |
|---|---|
| `"…"` or `'…'` string literal | str-c |
| `//`, `#`, `--` to end-of-line | dim (comment) |
| Numeric literal | num-c |
| Everything else | default (no extra styling beyond code-bg context) |

---

## Code block frame

The current renderer already adds a label line and an indent prefix. Extend it:

- The background of each code line extends to column 70 via the code-bg color
  applied to the entire padded line (pad with spaces to col 70, then reset). This
  matches the design spec category 5: "code-bg extending to col 70."
- The left-border glyph gains accent-dim foreground (it already uses dim; swap
  for palette consistency).

---

## Changes to the response-segment parser

Current segments: `text(s)`, `code-open(lang)`, `code(s)`. Add: `header(level,
text)`.

The parse pass already walks lines; add a branch before the `text` fallthrough:
a line matching `^(#{1,3})\s+(.*)` becomes `header(len(hashes), rest)`.

---

## Invariants to honor

1. **Column math** — the word-wrap helper receives strings that may already
   contain style codes. Ensure the visual-length measure strips terminal escape
   sequences before counting printable columns. If such a helper already exists,
   use it; otherwise add one narrow function and apply it only in word-wrap.
2. **No embedded newlines** — highlight functions must not insert newlines; one
   input line → one output line.
3. **Reset discipline** — every highlight function must end with a reset so the
   following line starts clean. Compose with the existing style helper where
   possible.
4. **Renderer returns a list of strings** — the response line renderer's contract
   is unchanged: returns a list of strings, one per visual line.

---

## Suggested implementation order

1. Add `str-c` / `num-c` to the palette; verify they render correctly in a quick
   one-line test.
2. Implement `render-inline-md`; wire it into the text branch of the response
   line renderer; smoke-test with `**bold** and _italic_ and \`code\``.
3. Add the `header` segment type; render it; smoke-test with `# Title`.
4. Implement `highlight-json-line`; test against a small JSON object.
5. Implement `highlight-yaml-line`; test against a small YAML snippet.
6. Implement `highlight-generic-line` as the fallback.
7. Wire `highlight-code-line` into the code branch of the render loop.
8. Add the code-bg fill (pad to col 70).

---

## Manual smoke tests

1. Ask the model to explain something in Markdown with headers and emphasis →
   headers render in accent+bold; `**bold**` is bold; `_italic_` is italic;
   `` `inline` `` is in accent-dim.
2. Ask for a JSON example → keys are accent, string values are str-c green,
   numbers are num-c, structural chars are muted.
3. Ask for a YAML example → keys are accent, comments dim, booleans bold.
4. Ask for a Python or shell snippet → strings and comments are tinted; no crash
   on unknown language.
5. Stream a long response with mixed prose and code blocks → cursor animation
   still blinks at end-of-last-line; no stale style sequences visible after the
   stream finalizes.
6. Ask a plain prose question with no Markdown → output looks identical to
   current (no spurious `*` or `_` characters left unprocessed).
