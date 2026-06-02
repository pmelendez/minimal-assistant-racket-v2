# agent

A polished terminal coding-agent spike, written in Racket. Append-mode TUI with
a per-turn animation thread; talks to an OpenAI-compatible endpoint (Ollama by
default at `localhost:11434`).

## Requirements

- [Racket](https://racket-lang.org/) v9.1 or newer (`racket`, `raco` on `PATH`)
- An OpenAI-compatible model server. By default the agent expects
  [Ollama](https://ollama.com/) serving at `localhost:11434`.

## Setup

Install the package as a link from the repo root. This pulls the dependencies
declared in `info.rkt` (only `http-easy-lib` is external; everything else ships
with Racket) and registers the `raco build-app` subcommand:

```sh
raco pkg install --auto --link --name trtl "$PWD"
```

`--auto` pulls missing dependencies without prompting; `--link` installs in
place so edits are picked up without reinstalling. If you've already installed
it once, use `raco pkg update trtl` to refresh.

## Build

The project ships a custom `raco` subcommand that compiles the entry module
and every plugin in `commands/` to bytecode:

```sh
raco build-app
```

It discovers the command files itself (non-recursive, `*.rkt` only), so it
keeps working as `commands/` grows — no file list to maintain. It uses the same
dependency-tracking compiler as `raco make`, so up-to-date files aren't
rebuilt. (Registering this subcommand requires the package to be installed —
see [Setup](#setup).)

Equivalent low-level invocation, if you'd rather not install the package:

```sh
raco make agent.rkt commands/*.rkt
```

Bytecode lives under `compiled/` (and `commands/compiled/`) and is
git-ignored — it's a build artifact, not source.

## Run

```sh
racket agent.rkt
```

Configuration via environment variables:

| Variable      | Default     | Purpose                                              |
| ------------- | ----------- | ---------------------------------------------------- |
| `AGENT_MODEL` | `llama3.2`  | Model name. Set to `deepseek-r1` for `<think>` blocks. |

## Standalone executable

To produce a self-contained binary plus a redistributable bundle:

```sh
raco exe -o agent agent.rkt        # single launcher executable
raco distribute dist agent         # bundle exe + Racket runtime into dist/
```

Ship the **`dist/`** directory, not the bare `agent` binary: the commands are
loaded at runtime via `dynamic-require` from a directory resolved relative to
the executable, so they must travel alongside it. `raco distribute` lays this
out correctly under `dist/lib/`.

## Commands

Slash-commands live in `commands/*.rkt`. Each file `provide`s a single binding
`commands` — a list of hashes describing the command. They are discovered and
loaded dynamically at startup, so adding a command is just dropping a new
`.rkt` file in `commands/` (then re-running `raco make`).

## Project layout

```
agent.rkt          entry point + TUI/runtime
commands/          slash-command plugins (auto-discovered)
info.rkt           package manifest (deps, launcher, build config)
compiled/          bytecode (build artifact, git-ignored)
dist/              raco distribute output (redistributable bundle)
prompt.md          system prompt
```
