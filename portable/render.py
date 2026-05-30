#!/usr/bin/env python3
"""Render the portable planning for a target language.

Deterministic {{TOKEN}} substitution — no model involvement, so resolution is
byte-identical every run. That is the whole point: it removes the only
LLM-judgment step between "agnostic doc" and "doc an implementer reads."

Usage:
    python3 render.py <lang> [--meta] [--check]

    <lang>    basename of a profile in langs/ (e.g. "racket" -> langs/racket.toml)
    --meta    also render planning-meta/ (Method B). Default renders the seed +
              planning-agnostic/ (Method A). The seed is always rendered.
    --check   don't write; just report unresolved tokens and exit non-zero if any.

Output goes to build/<lang>/:
    build/<lang>/seed/...                (shared by both methods)
    build/<lang>/planning-agnostic/...   (Method A, ready to build from)
    build/<lang>/planning-meta/...       (Method B, with --meta)
    build/<lang>/CONVENTIONS.md          (human-readable view of the profile)

Requires only the Python standard library (tomllib, 3.11+).
"""
import sys
import re
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent
TOKEN_RE = re.compile(r"\{\{([A-Z0-9_]+)\}\}")


def load_profile(lang: str) -> dict:
    path = ROOT / "langs" / f"{lang}.toml"
    if not path.exists():
        sys.exit(f"error: no profile at {path.relative_to(ROOT)} "
                 f"(clone langs/_template.toml -> langs/{lang}.toml)")
    with path.open("rb") as f:
        prof = tomllib.load(f)
    if "tokens" not in prof:
        sys.exit(f"error: {path.name} has no [tokens] table")
    return prof


def substitute(text: str, tokens: dict, unresolved: set, where: str) -> str:
    def repl(m):
        key = m.group(1)
        if key in tokens:
            return str(tokens[key])
        unresolved.add(f"{{{{{key}}}}} in {where}")
        return m.group(0)  # leave it visible rather than silently dropping
    return TOKEN_RE.sub(repl, text)


def render_tree(src: Path, dst: Path, tokens: dict, unresolved: set,
                write: bool) -> int:
    n = 0
    for f in sorted(src.rglob("*.md")):
        # READMEs and templates are workflow guidance, not per-language
        # deliverables — they talk *about* tokens; don't render them.
        if f.name == "README.md" or "TEMPLATE" in f.name:
            continue
        rel = f.relative_to(src)
        out = substitute(f.read_text(), tokens, unresolved, str(src.name / rel))
        if write:
            target = dst / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(out)
        n += 1
    return n


def conventions_md(prof: dict) -> str:
    t = prof["tokens"]
    lines = [f"# Conventions — {prof.get('lang', '?')}",
             "",
             "_Generated from the language profile by render.py — do not edit by "
             "hand; edit `langs/<lang>.toml` and re-render._",
             "",
             "## Token glossary", "", "| Token | Value |", "|---|---|"]
    for k, v in t.items():
        lines.append(f"| `{{{{{k}}}}}` | {v} |")
    if prof.get("idioms"):
        lines += ["", "## Idiom notes", ""]
        for k, v in prof["idioms"].items():
            lines += [f"### {k}", "", v.strip(), ""]
    if prof.get("symbols"):
        lines += ["## Symbol-name map", "", "| Role | Name |", "|---|---|"]
        for k, v in prof["symbols"].items():
            if str(v).strip():
                lines.append(f"| {k} | {v} |")
        lines.append("")
    if prof.get("section_order"):
        lines += ["## Section order", "", "```"]
        lines += [f";; ===== {s} =====" for s in prof["section_order"]]
        lines += ["```", ""]
    return "\n".join(lines)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    flags = {a for a in sys.argv[1:] if a.startswith("--")}
    if len(args) != 1:
        sys.exit(__doc__)
    lang = args[0]
    do_meta = "--meta" in flags
    check_only = "--check" in flags
    write = not check_only

    prof = load_profile(lang)
    tokens = prof["tokens"]
    out_root = ROOT / "build" / lang
    unresolved: set = set()
    total = 0

    total += render_tree(ROOT / "seed", out_root / "seed", tokens, unresolved, write)
    total += render_tree(ROOT / "planning-agnostic", out_root / "planning-agnostic",
                         tokens, unresolved, write)
    if do_meta:
        total += render_tree(ROOT / "planning-meta", out_root / "planning-meta",
                             tokens, unresolved, write)

    if write:
        (out_root).mkdir(parents=True, exist_ok=True)
        (out_root / "CONVENTIONS.md").write_text(conventions_md(prof))

    if unresolved:
        print(f"⚠ {len(unresolved)} unresolved token(s) — add them to "
              f"langs/{lang}.toml [tokens]:", file=sys.stderr)
        for u in sorted(unresolved):
            print(f"    {u}", file=sys.stderr)
        if check_only:
            sys.exit(1)
    else:
        print(f"✓ all tokens resolved")

    if write:
        print(f"✓ rendered {total} doc(s) -> {out_root.relative_to(ROOT)}/")
    else:
        print(f"✓ checked {total} doc(s) (no files written)")


if __name__ == "__main__":
    main()
