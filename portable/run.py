#!/usr/bin/env python3
"""Drive a full agent build for one language via independent Claude Code sessions.

Each task (the base build, then each planning step) runs as its OWN `claude -p`
session — fresh context, no --resume. State passes between tasks through the
files in the workspace, not through conversation history. That is what keeps
context in check: a session reads the current core file + its one planning doc,
makes its change, and exits.

Sequence (per language):
    base                build the core file from the seed (SPEC + INVARIANTS)
    0001 .. 000N        apply each planning doc in order
  Method B inserts a `gen-000N` task before each `build-000N` that generates the
  planning doc from the meta-prompt first.

Workspace + outputs live in   runs/<lang>/<method>/
    <SPEC>, <INVARIANTS>, CONVENTIONS.md, planning/, planning-meta/(B)
    <CORE_FILE>, <CMD_DIR>/      (produced by the sessions)
    .git/                        (a checkpoint commit after every task)
    logs/NN-<task>.log           (prompt + session output)
    manifest.json                (per-task timing / exit status / commit sha)

Usage:
    python3 run.py <lang> [--method a|b] [--model <m>] [--permission-mode <m>]
                   [--steps base,0001,...] [--from <id>] [--only <id>]
                   [--fresh] [--dry-run] [--timeout <sec>]

Examples:
    python3 run.py racket --dry-run          # preview the plan, run nothing
    python3 run.py racket                    # Method A, all tasks, one go
    python3 run.py racket --method b         # regenerate planning, then build
    python3 run.py racket --from 0003        # re-run from step 0003 (reuses workspace)

Stdlib only (3.11+). Requires the `claude` CLI on PATH and a working render.
"""
import argparse
import json
import re
import shutil
import subprocess
import sys
import time
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent
CLAUDE = shutil.which("claude")

SYSTEM_ADDENDUM = (
    "This is an unattended, automated build run. Do not ask the user questions; "
    "make the changes and finish. Never run the manual/interactive smoke tests — "
    "they require a live terminal and a running Ollama instance that are not "
    "available here. Stay within the working directory."
)


def load_profile(lang):
    path = ROOT / "langs" / f"{lang}.toml"
    if not path.exists():
        sys.exit(f"error: no profile at langs/{lang}.toml")
    with path.open("rb") as f:
        return tomllib.load(f)


def discover_steps(lang):
    """[(id, slug)] from the agnostic planning filenames, e.g. 0001-command-system."""
    d = ROOT / "build" / lang / "planning-agnostic"
    steps = []
    for p in sorted(d.glob("0*.md")):
        m = re.match(r"(\d+)-(.+)", p.stem)
        if m:
            steps.append((m.group(1), m.group(2)))
    return steps


def render(lang, method):
    args = [sys.executable, str(ROOT / "render.py"), lang]
    if method == "b":
        args.append("--meta")
    subprocess.run(args, check=True)


# ── prompts ───────────────────────────────────────────────────────────────────

def build_check(tok):
    b = tok.get("BUILD", "n/a")
    return (f"run `{b}` and fix any errors it reports" if b and b != "n/a"
            else "there is no separate compile step")


def base_prompt(tok):
    return f"""You are building a terminal coding agent in {tok['LANG']}, in the current directory.

Read these two files in full first:
- {tok['SPEC']} — the authoritative design spec
- {tok['INVARIANTS']} — the invariants and conventions you must honor

Then implement the COMPLETE base agent as a single file `{tok['CORE_FILE']}`, exactly
per the spec: every behavioral contract, the cursor / live-region / streaming-parser /
cancellation / cleanup invariants, the section-banner order, and the paragraph-length
"mental model" comments the spec requires. Dependencies: {tok['STDLIB_NOTE']} — add
nothing else.

When the file is written, {build_check(tok)}.

End by printing a one-paragraph summary of what you built and any deviations."""


def step_prompt(tok, planning_rel, has_commands):
    extra = (f" and a `{tok['CMD_DIR']}` directory" if has_commands else "")
    return f"""You are extending an existing terminal coding agent in {tok['LANG']}, in the current directory.
The working tree already contains a built `{tok['CORE_FILE']}`{extra}. Implement ONE planning task.

Read these in full first:
- {planning_rel} — the task to implement
- {tok['INVARIANTS']} — the invariants you must not break
- {tok['SPEC']} — referenced for design contracts
- the current `{tok['CORE_FILE']}` — the code you are modifying

Implement exactly what {planning_rel} specifies: satisfy every item under its Goals,
Invariants to honor, and Deliverables, and produce any extension files it asks for
(e.g. under `{tok['CMD_DIR']}`). Keep `{tok['CORE_FILE']}` a single file; add no new
dependencies ({tok['STDLIB_NOTE']}); preserve the section-banner order.

When done, {build_check(tok)}.

End with a one-paragraph summary of exactly what changed."""


def gen_prompt(tok, meta_rel, out_rel):
    return f"""You are authoring a planning document, in the current directory.

Read:
- {meta_rel} — a meta-prompt with generation instructions and a locked feature brief
- CONVENTIONS.md — the {tok['LANG']} conventions (token values and idiom notes)

Follow the meta-prompt's generation instructions to produce a complete planning doc,
written in {tok['LANG']} terms with NO placeholder tokens, saved to exactly this path:
    {out_rel}

Do not implement any code — only write the planning document. End with a one-line confirmation."""


# ── workspace ─────────────────────────────────────────────────────────────────

def planning_rel(method, sid, slug):
    return f"planning/{sid}-{slug}.md" if method == "a" else f"planning/{sid}.md"


def git(ws, *args):
    return subprocess.run(
        ["git", "-C", str(ws),
         "-c", "user.name=portable-runner", "-c", "user.email=runner@local", *args],
        capture_output=True, text=True)


def setup_workspace(lang, method, tok, steps, fresh):
    ws = ROOT / "runs" / lang / method
    if fresh and ws.exists():
        shutil.rmtree(ws)
    (ws / "planning").mkdir(parents=True, exist_ok=True)
    (ws / "logs").mkdir(exist_ok=True)
    bld = ROOT / "build" / lang

    # Seed docs, named per the profile so doc references resolve.
    shutil.copy(bld / "seed" / "SPEC.md", ws / tok["SPEC"])
    shutil.copy(bld / "seed" / "INVARIANTS.md", ws / tok["INVARIANTS"])
    shutil.copy(bld / "CONVENTIONS.md", ws / "CONVENTIONS.md")

    if method == "a":
        for sid, slug in steps:
            shutil.copy(bld / "planning-agnostic" / f"{sid}-{slug}.md",
                        ws / "planning" / f"{sid}-{slug}.md")
    else:
        (ws / "planning-meta").mkdir(exist_ok=True)
        for p in (bld / "planning-meta").glob("*.md"):
            shutil.copy(p, ws / "planning-meta" / p.name)

    if not (ws / ".git").exists():
        git(ws, "init", "-q")
    git(ws, "add", "-A")
    git(ws, "commit", "-q", "-m", "inputs: seed + planning docs", "--allow-empty")
    return ws


# ── task model ────────────────────────────────────────────────────────────────

def build_tasks(method, steps):
    """Ordered [(key, kind, sid, slug)]. key drives --from/--only/--steps."""
    tasks = [("base", "build", None, None)]
    for sid, slug in steps:
        if method == "b":
            tasks.append((sid, "gen", sid, slug))
        tasks.append((sid, "build", sid, slug))
    return tasks


def select(tasks, args):
    keys_in_order = []
    for k, *_ in tasks:
        if k not in keys_in_order:
            keys_in_order.append(k)
    if args.steps:
        want = {s.strip() for s in args.steps.split(",")}
        return [t for t in tasks if t[0] in want]
    if args.only:
        return [t for t in tasks if t[0] == args.only]
    if args.__dict__["from"]:
        start = args.__dict__["from"]
        if start not in keys_in_order:
            sys.exit(f"error: --from {start} not in {keys_in_order}")
        cut = keys_in_order.index(start)
        allowed = set(keys_in_order[cut:])
        return [t for t in tasks if t[0] in allowed]
    return tasks


def run_claude(ws, prompt, log_path, model, perm, timeout):
    argv = [CLAUDE, "-p", "--permission-mode", perm,
            "--append-system-prompt", SYSTEM_ADDENDUM, "--output-format", "text"]
    if model:
        argv += ["--model", model]
    argv.append(prompt)
    with log_path.open("w") as log:
        log.write("=== PROMPT ===\n" + prompt + "\n\n=== OUTPUT ===\n")
        log.flush()
        proc = subprocess.Popen(argv, cwd=str(ws), stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True)
        try:
            for line in proc.stdout:
                log.write(line)
                log.flush()
                print("    " + line.rstrip())
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            log.write("\n[runner] TIMEOUT — killed\n")
            return 124
    return proc.returncode


def main():
    ap = argparse.ArgumentParser(description="Run a full agent build via independent Claude sessions.")
    ap.add_argument("lang")
    ap.add_argument("--method", choices=["a", "b"], default="a")
    ap.add_argument("--model", default=None)
    ap.add_argument("--permission-mode", default="bypassPermissions", dest="perm")
    ap.add_argument("--steps", default=None, help="comma list of keys: base,0001,...")
    ap.add_argument("--from", default=None, help="start from this step key")
    ap.add_argument("--only", default=None, help="run only this step key")
    ap.add_argument("--fresh", action="store_true", help="wipe the workspace first")
    ap.add_argument("--dry-run", action="store_true", help="print the plan, run nothing")
    ap.add_argument("--timeout", type=int, default=None, help="per-task timeout (sec)")
    args = ap.parse_args()

    if not CLAUDE and not args.dry_run:
        sys.exit("error: `claude` not found on PATH")

    prof = load_profile(args.lang)
    tok = prof["tokens"]
    render(args.lang, args.method)
    steps = discover_steps(args.lang)
    if not steps:
        sys.exit(f"error: no planning steps found for {args.lang}")
    has_commands = True  # commands/ exists from step 0001 onward

    tasks = select(build_tasks(args.method, steps), args)
    method_full = {"a": "agnostic", "b": "meta"}[args.method]

    print(f"\n  {prof.get('lang', args.lang)}  ·  method {args.method} ({method_full})  "
          f"·  {len(tasks)} task(s)")
    print(f"  workspace: runs/{args.lang}/{args.method}/")
    print(f"  model: {args.model or '(default)'}   permission-mode: {args.perm}\n")
    for key, kind, sid, slug in tasks:
        label = "base build" if key == "base" else (
            f"generate planning/{sid}" if kind == "gen" else f"build step {sid} ({slug})")
        print(f"    [{kind:5}] {label}")
    print()

    if args.dry_run:
        # Show one fully-resolved prompt so the user can sanity-check.
        sample = tasks[0]
        if sample[1] == "build" and sample[0] == "base":
            print("  --- sample prompt (base) ---\n")
            print("    " + base_prompt(tok).replace("\n", "\n    "))
        print("\n  (dry run — nothing executed)")
        return

    ws = setup_workspace(args.lang, args.method, tok, steps,
                         fresh=args.fresh and not (args.__dict__["from"] or args.only or args.steps))
    manifest = []
    for i, (key, kind, sid, slug) in enumerate(tasks, 1):
        name = "base" if key == "base" else f"{kind}-{sid}"
        log_path = ws / "logs" / f"{i:02d}-{name}.log"
        if kind == "gen":
            prompt = gen_prompt(tok, f"planning-meta/meta-{sid}-{slug}.md",
                                planning_rel("b", sid, slug))
        elif key == "base":
            prompt = base_prompt(tok)
        else:
            prompt = step_prompt(tok, planning_rel(args.method, sid, slug),
                                 has_commands and key != "0001")

        print(f"  ▶ [{i}/{len(tasks)}] {name} …")
        t0 = time.time()
        rc = run_claude(ws, prompt, log_path, args.model, args.perm, args.timeout)
        dt = round(time.time() - t0, 1)
        git(ws, "add", "-A")
        git(ws, "commit", "-q", "-m", f"{name} (rc={rc}, {dt}s)", "--allow-empty")
        sha = git(ws, "rev-parse", "--short", "HEAD").stdout.strip()
        status = "ok" if rc == 0 else f"FAILED rc={rc}"
        print(f"    └ {status}  {dt}s  commit {sha}  log: {log_path.relative_to(ROOT)}\n")
        manifest.append({"task": name, "rc": rc, "seconds": dt, "commit": sha,
                         "log": str(log_path.relative_to(ws))})
        if rc != 0:
            print(f"  ✗ stopping: {name} failed. Inspect the log, fix, then "
                  f"re-run with --from {key}.")
            break

    (ws / "manifest.json").write_text(json.dumps(manifest, indent=2))
    ok = sum(1 for m in manifest if m["rc"] == 0)
    print(f"  done: {ok}/{len(manifest)} task(s) ok · manifest.json + logs in "
          f"runs/{args.lang}/{args.method}/")


if __name__ == "__main__":
    main()
