# Meta-prompt NNNN — <feature short name>

> Blank meta-prompt template. Clone to `meta-NNNN-<short-description>.md`. Fill
> the **Idea** section with the feature intent. Keep the generation instructions
> below verbatim so every generated doc has the same shape.

## Generation instructions (keep verbatim)

Create a planning doc at `planning/NNNN-<short-description>.md`, targeting the
agent written in `{{LANG}}`. Read the language profile (`langs/<lang>.toml`) first and write the doc
in that language's terms: resolve all tooling references (file names, run/build
commands, libraries, the dependency policy) from its glossary and apply its idiom
notes. The doc you produce must contain **no placeholder tokens** — it is ready to
hand to an implementer.

Use this exact section structure, in order:

1. A one-paragraph intent statement (what the feature is and where it lives).
2. **Goals** — the locked goals below, elaborated.
3. **Non-goals (for this pass)** — the locked non-goals below.
4. **Contract(s)** — the data/behavior contracts, made concrete for `{{LANG}}`.
5. **Invariants to honor** — the locked invariants below, traced against the
   relevant smoke-test oracle.
6. **Suggested structure** — your elaboration: where in the core file the changes
   go, helper breakdown, idiomatic realization. (This is the part you author.)
7. **Deliverables** — a concrete checklist.
8. **Manual smoke tests** — the locked oracles below, plus any you add.

Do not weaken or drop any locked item. You may add detail, structure, and
language-specific guidance; you may not change the observable outcomes.

---

## The idea

<One to three paragraphs of feature intent, in plain language.>

### Locked goals
- …

### Locked non-goals
- …

### Locked contracts
- …

### Locked invariants
- …

### Locked smoke-test oracles (the observable pass/fail outcomes)
- …
