#lang racket
;; builtin.rkt — core commands: /help, /clear, /exit.
;; Provides multiple commands from one file, demonstrating the contract.
(provide commands)

(define commands
  (list
   (hash 'name    "help"
         'summary "List all available commands with summaries"
         'run     (lambda (arg ctx)
                    (define print-fn (hash-ref ctx 'print))
                    (define cmds     (hash-ref ctx 'commands))
                    (if (null? cmds)
                        (print-fn "  no commands loaded")
                        (for ([c (in-list cmds)])
                          (print-fn (format "  /~a — ~a"
                                            (hash-ref c 'name "")
                                            (hash-ref c 'summary "")))))))
   (hash 'name    "clear"
         'summary "Clear the terminal screen"
         'run     (lambda (arg ctx)
                    (display "\e[2J\e[H")
                    (flush-output)))
   (hash 'name    "exit"
         'summary "Exit the agent"
         'run     (lambda (arg ctx)
                    ((hash-ref ctx 'print-exit))
                    'exit))))
