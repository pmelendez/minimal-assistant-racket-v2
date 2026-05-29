#lang racket
;; debug.rkt — /debug toggle command.
(provide commands)

(define commands
  (list
   (hash 'name    "debug"
         'summary "Toggle debug mode (shows raw API payloads and tool I/O)"
         'run     (lambda (arg ctx)
                    (define get-debug? (hash-ref ctx 'debug?))
                    (define set-debug! (hash-ref ctx 'set-debug!))
                    (set-debug! (not (get-debug?)))
                    ((hash-ref ctx 'print)
                     (if (get-debug?) "debug mode ON" "debug mode OFF"))))))
