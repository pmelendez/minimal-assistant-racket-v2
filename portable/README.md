# Portable agent experiment

Repeat the build of this terminal coding-agent in multiple languages, two ways,
and compare the results apples-to-apples. The original Racket build came from a
seed spec plus a series of planning docs; this directory makes both **language**
and **authoring method** swappable while holding everything else fixed.

## Layout

```
portable/
  langs/
    racket.toml        ← filled reference profile (the original build)
    _template.toml     ← clone this per new language; author BY HAND
  seed/
    SPEC.md            ← agnostic design spec  (the prompt.md equivalent)
    INVARIANTS.md      ← agnostic invariants    (the AGENTS.md equivalent)
  planning-agnostic/   ← Method A: fixed feature docs (0001–0004)
  planning-meta/       ← Method B: meta-prompts that regenerate feature docs
  render.py            ← deterministic {{TOKEN}} substitution (stdlib only)
  build/<lang>/        ← generated, ready to hand to the model (git-ignorable)
```

## The three variables, held one at a time

- **Language** — lives entirely in `langs/<lang>.toml`. Everything else is shared.
- **Method** — A (fixed docs, substitution) vs B (regenerate per language). Both
  read the *same* profile + seed, so any A-vs-B difference is the method itself.
- Everything else (model, temperature, doc order, seed) you pin by hand.

`render.py` resolves `{{TOKEN}}`s by literal substitution — **no model involved**,
so the agnostic→concrete step is byte-identical every run. That removes the one
LLM-judgment step that would otherwise leak variance into the comparison.

## Quickstart

```bash
# Method A for Racket (seed + fixed planning docs):
python3 render.py racket
#   -> build/racket/seed/{SPEC,INVARIANTS}.md
#   -> build/racket/planning-agnostic/0001..0004
#   -> build/racket/CONVENTIONS.md   (human-readable view of the profile)

# Add Method B (also render the meta-prompts):
python3 render.py racket --meta

# Verify a profile resolves every token without writing files:
python3 render.py racket --check
```

Requires only the Python standard library (3.11+ for `tomllib`). No install.

## Running a full build (`run.py`)

`render.py` produces the docs; `run.py` executes the build by driving **Claude
Code** — one independent `claude -p` session per task. State passes between tasks
through the **files in the workspace**, not conversation history, so each session
starts with fresh context (reads the current core file + its one planning doc,
makes its change, exits). That is the whole point: no context bloat across tasks.

```bash
python3 run.py racket --dry-run     # preview the task plan + a sample prompt; runs nothing
python3 run.py racket               # Method A: base build, then 0001→0004, in one go
python3 run.py racket --method b    # Method B: generate each planning doc, then build it
python3 run.py racket --from 0003   # resume from a step (reuses the workspace + git history)
```

Per language/method it creates `runs/<lang>/<method>/`: a git repo whose working
tree is the agent being built, with a **checkpoint commit after every task**
(inspect per-task diffs with `git -C runs/<lang>/<method> log`), a `logs/` dir
(prompt + session output per task), and `manifest.json` (timing / exit status /
commit sha). A failed task stops the run and tells you the `--from` key to resume.

Tasks within a language are **sequential** (each edits the same core file). To
parallelize, launch `run.py` for different languages at once — separate
workspaces, no collision.

### Slash command

A Claude Code slash command that launches the run lives at
`portable/.claude/commands/build-agent.md`. Install it into the project's command
folder (run from the directory that contains `portable/`):

```bash
mkdir -p .claude/commands
ln -s ../../portable/.claude/commands/build-agent.md .claude/commands/build-agent.md
# (or `cp` instead of `ln -s` if you'd rather not symlink)
```

Then, from a Claude Code session at the project root:

```
/build-agent racket                 # preview the plan, then run Method A end-to-end
/build-agent racket --method b
/build-agent racket --from 0003      # resume after a fix
```

The command is a thin launcher: it shows the dry-run plan, runs `run.py` (which
spawns the independent per-task sessions), and summarizes the manifest. It must be
invoked from the directory where `portable/` lives.

Notes:
- Defaults to `--permission-mode bypassPermissions` so the run is unattended; the
  sessions edit files and run the compile step in an isolated workspace. Override
  with `--permission-mode acceptEdits` (will pause on non-edit actions) or set
  `--model`.
- Sessions are told **not** to run the interactive smoke tests (they need a live
  terminal + Ollama). They build and compile-check only; you run the smoke tests
  by hand against `runs/<lang>/<method>/<core file>`.

## Adding a language

1. `cp langs/_template.toml langs/<lang>.toml` and fill **every** field by hand —
   tokens and idiom notes. This is the one controlled input; deliberate authoring
   here is what keeps "the language" a variable instead of a random draw. Use
   `langs/racket.toml` as the worked example.
2. `python3 render.py <lang> --check` until all tokens resolve.
3. **Method A:** build the base agent from `build/<lang>/seed/`, then apply
   `build/<lang>/planning-agnostic/0001`→`0004` in order.
   **Method B:** run each `build/<lang>/planning-meta/meta-000N` (with the profile
   in context) to generate `planning/000N-*.md`, freeze them, then build.
4. Pin model, temperature (0 or fixed seed), and order across all runs.

## What you can measure

- **A across languages** → effect of the language (cleanest comparison).
- **B across languages** → same, plus generation variance (the original method).
- **A vs B, one language** → does regenerating planning per language actually
  move the end result, and how much.

## Caveat

The agnostic spec carries the original's DNA (single file, this exact TUI). That
bias is *constant* across languages, so it doesn't confound the comparison — but
you're measuring "how well does language X implement *this* design," not "what's
idiomatic in X." For apples-to-apples that's the right framing.

## The biggest cross-language risk

`planning-agnostic/0001` (and `meta-0001`) assume runtime code loading for the
`commands/` extension point — trivial in Racket, not free in compiled languages.
Decide that policy once, explicitly, in each profile's `dynamic_loading` idiom
before the first non-Racket run. It is the single largest threat to comparability.
