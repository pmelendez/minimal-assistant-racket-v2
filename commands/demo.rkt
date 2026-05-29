#lang racket
;; demo.rkt — example commands: /echo and /time.
(require racket/date)
(provide commands)

(define commands
  (list
   (hash 'name    "echo"
         'summary "Echo the argument back"
         'run     (lambda (arg ctx)
                    (define print-fn (hash-ref ctx 'print))
                    (print-fn (if (non-empty-string? arg) arg "(no argument)"))))
   (hash 'name    "time"
         'summary "Print the current date and time"
         'run     (lambda (arg ctx)
                    (define print-fn (hash-ref ctx 'print))
                    (print-fn (date->string (current-date) #t))))))
