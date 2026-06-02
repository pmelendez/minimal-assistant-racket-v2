#lang info

;; Package definition for the `agent` terminal coding-agent spike.
;; This is the canonical Racket project manifest, read by `raco pkg`,
;; `raco setup`, and `raco make`. See `raco docs info.rkt` for the full spec.

(define collection "trtl")
(define version "0.1")

;; Runtime dependencies. Everything except http-easy ships with Racket
;; in the "base" package.
(define deps
  '("base"
    "http-easy-lib"))

;; Deps only needed to build/compile (none beyond base today).
(define build-deps
  '("base"))

;; Don't let `raco setup` descend into the distribution bundle: it contains
;; copies of the command sources that should not be recompiled in place.
(define compile-omit-paths
  '("dist"))

;; Entry point exposed as a launcher when the package is set up.
(define racket-launcher-names '("agent"))
(define racket-launcher-libraries '("agent.rkt"))

;; Custom `raco` subcommands. `raco build-app` compiles agent.rkt and the
;; commands/ folder to bytecode (see build-app.rkt).
;; Entry: (command-name module-path description prominence)
(define raco-commands
  '(("build-app"
     trtl/build-app
     "Compile agent.rkt and the commands/ folder to bytecode"
     #f)))
