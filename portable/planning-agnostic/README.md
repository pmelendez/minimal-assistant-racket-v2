# Method A — agnostic planning (fixed docs + substitution)

The planning docs here (`0001`–`0004`) are the *final*, fully-elaborated feature
specs. They are identical for every language; the only language-specific things
are `{{TOKEN}}` placeholders, which `../render.py` resolves by literal
substitution from `../langs/<lang>.toml`.

See `../README.md` for the full workflow. In short:

```bash
python3 ../render.py <lang>        # writes ../build/<lang>/planning-agnostic/...
```

Then build the base agent from `build/<lang>/seed/`, and apply the rendered
`0001`→`0004` **in order**.

## Why this method

For comparing **languages**, this is the cleanest setup: zero LLM steps between
the agnostic doc and the doc an implementer reads, so the planning input is
byte-identical across languages. The only variable that changes is the language
profile.

## Conventions

- Role references (e.g. "the per-turn state record", "the raw-mode line editor")
  name *behavior*, not a specific symbol — each language names things
  idiomatically per its profile. Line-number and symbol-name references from the
  original Racket build were deliberately removed.
- Tooling facts are `{{TOKEN}}`s; every token is defined in the profile's
  `[tokens]` table and shown in the generated `CONVENTIONS.md`.
- `0003` audits an external design bundle and records *findings* — that section is
  a per-run output; keep the bundle URL identical across languages.

Authoring a new feature doc? Keep the same shape (intent → Goals → Non-goals →
contracts → Invariants → Suggested structure → Deliverables → Smoke tests) and
use `{{TOKEN}}`s for any tooling reference, adding new tokens to the profiles.
