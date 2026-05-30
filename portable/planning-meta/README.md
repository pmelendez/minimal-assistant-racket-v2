# Method B — meta-prompt planning (regenerate per language)

Instead of substituting tokens into fixed docs (Method A), each meta-prompt here
is an *intent brief* that instructs the model to **generate** a full,
language-specific planning doc. This mirrors how the original Racket planning was
authored. See `../README.md` for the full workflow.

```bash
python3 ../render.py <lang> --meta   # writes ../build/<lang>/planning-meta/...
```

Each rendered `meta-000N` is run (with `../langs/<lang>.toml` in context) to
generate a `planning/000N-*.md` doc in the target language; freeze those, then
build from them.

## Two methods, one controlled input

Both methods read the **same** language profile (`../langs/<lang>.toml`) and the
**same** seed (`../seed/`). The only difference is *how the planning doc is
produced* — substitution (A) vs generation (B). So an A-vs-B difference in the end
result is attributable to the method itself, not to different conventions.

| | Method A (`planning-agnostic/`) | Method B (here) |
|---|---|---|
| Planning doc | fixed, identical across languages | generated fresh per language |
| LLM steps before build | 0 (mechanical substitution) | 1 (generation) |
| Variance | minimal — best for comparing languages | higher — reproduces the original flow |
| Good for | comparing **languages** | comparing **methods** / reproducing the original |

## What a meta-prompt locks vs. delegates

To keep generated docs comparable, each meta-prompt **locks the non-negotiables**
— goals, non-goals, key contracts, invariants, and the smoke-test *oracles* (the
exact observable pass/fail outcomes) — and **delegates** the elaboration
(structure, wording, code sketches) to generation. That delegation is the variance
you study when comparing B to A.

`META-TEMPLATE.md` is the blank meta-prompt to clone for a new feature.
