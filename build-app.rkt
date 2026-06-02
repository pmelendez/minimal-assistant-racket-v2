#lang racket/base

;; Implementation of the `raco build-app` subcommand (registered in info.rkt).
;;
;; Compiles agent.rkt and every command module in commands/ to bytecode,
;; mirroring how agent.rkt discovers commands at runtime (non-recursive
;; directory-list, *.rkt files only). Equivalent to:
;;
;;     raco make agent.rkt commands/*.rkt
;;
;; but discovers the command files itself, so it scales as commands/ grows.

(require compiler/cm
         racket/runtime-path
         racket/path)

(define-runtime-path here ".")
(define root (simple-form-path here))

(define (command-files)
  (define dir (build-path root "commands"))
  (if (directory-exists? dir)
      (for/list ([entry (in-list (directory-list dir #:build? #t))]
                 #:when (and (file-exists? entry)
                             (path-has-extension? entry #".rkt")))
        entry)
      '()))

;; Run at module top level: `raco` invokes a subcommand via
;; (dynamic-require <module> #f), which instantiates the module body — it does
;; NOT run a `main` submodule. So the build logic lives here.
(define files (cons (build-path root "agent.rkt") (command-files)))
(for ([f (in-list files)])
  (printf "  compiling ~a\n" (find-relative-path root f))
  (managed-compile-zo f))
(printf "build-app: compiled ~a file(s).\n" (length files))
