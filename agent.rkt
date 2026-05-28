#lang racket
;; agent.rkt — a polished terminal coding-agent spike.
;;
;; Run:   racket agent.rkt
;; Needs: Ollama serving an OpenAI-compatible endpoint at localhost:11434.
;;        Default model llama3.2; set AGENT_MODEL=deepseek-r1 for <think> blocks.
;;
;; Append-mode TUI: history scrolls naturally, the current turn is a "live
;; region" redrawn ~30fps by a per-turn animation thread. Network code never
;; touches the terminal; only the animation thread draws.

(require json
         net/http-easy
         racket/format
         racket/string
         racket/list
         racket/match
         racket/system)

(provide (all-defined-out)) ; exported so a test harness can drive the renderer

;; ===== ANSI HELPERS =====
;;
;; Cursor convention (the invariant): NO primitive resets the column on its
;; own. The only thing that moves to column 0 is the explicit CR below, and
;; every call site that needs column 0 emits CR itself. cursor-up moves purely
;; vertically and preserves the column. This symmetry is what lets the live
;; region re-enter deterministically: "CR then up N" always lands at (top, 0).

(define ESC "")
(define (rgb-fg c) (format "~a[38;2;~a;~a;~am" ESC (first c) (second c) (third c)))
(define (rgb-bg c) (format "~a[48;2;~a;~a;~am" ESC (first c) (second c) (third c)))
(define (fg c) (rgb-fg c))
(define (bg c) (rgb-bg c))

(define RESET   (format "~a[0m" ESC))
(define BOLD    (format "~a[1m" ESC))
(define DIM     (format "~a[2m" ESC))
(define ITALIC  (format "~a[3m" ESC))
(define HIDE    (format "~a[?25l" ESC))   ; hide cursor
(define SHOW    (format "~a[?25h" ESC))   ; show cursor
(define SYNC-ON  (format "~a[?2026h" ESC)) ; begin synchronized output
(define SYNC-OFF (format "~a[?2026l" ESC)) ; end synchronized output
(define WRAP-OFF (format "~a[?7l" ESC))    ; disable line wrap
(define WRAP-ON  (format "~a[?7h" ESC))    ; enable line wrap
(define CLR-EOS  (format "~a[0J" ESC))     ; clear from cursor to end of screen
(define CLR-LINE (format "~a[2K" ESC))     ; clear entire current line
(define CR "\r")
(define (cursor-up n) (format "~a[~aA" ESC n))

;; Wrap `s` in SGR codes and a trailing reset. Extra args are concatenated
;; before the string, so (style "x" (fg accent) BOLD) works.
(define (style s . codes) (string-append (apply string-append codes) s RESET))

;; ===== PALETTE & GLYPHS =====
;; "Bare · stone" — slate theme from the design bundle: warm paper, near-black
;; ink, a single restrained terracotta accent, no panels, no card chrome.
;; The design is light-on-paper (#faf8f3 bg, #1a1813 ink); a terminal app
;; doesn't own its background, so we invert: the paper hue becomes our primary
;; text on the user's dark terminal, while the accent and the structure (one
;; column, hairline rule, collapsed tool lines, minimal wordmark) carry the
;; "stone" character. Same palette in spirit, made legible on dark.

(define ink       '(250 248 243))   ; #faf8f3 — primary text (paper, inverted)
(define ink-soft  '(190 184 170))   ; secondary emphasis
(define muted     '(138 132 120))   ; tertiary text
(define faint     '(100 95 84))     ; quaternary, hairlines and rests
(define accent    '(184 80 58))     ; #b8503a — terracotta, the only accent
(define rule-soft '(56 52 46))      ; thin rule above prompt and turn separator
(define error-c   '(184 70 56))     ; slate-danger #a83a26, lifted for dark bg

(define GLYPH-USER    "›")
(define GLYPH-DOT     "·")
(define GLYPH-DIAMOND "◆")
(define GLYPH-CURSOR  "▎")
(define GLYPH-ERR     "⚠")
(define BRAILLE       "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
(define DASH          "─")

;; --- color motion ---
;; lerp-color: linear blend between two RGB triples at t in [0,1].
(define (lerp a b t) (+ a (* (- b a) t)))
(define (lerp-color c1 c2 t)
  (map (lambda (x y) (inexact->exact (round (lerp x y t)))) c1 c2))

;; pulse-alpha: 0..1 sine wave at `hz`, phase tied to the wall clock.
(define (pulse-alpha hz)
  (* 0.5 (+ 1.0 (sin (* 2.0 pi hz (/ (current-inexact-milliseconds) 1000.0))))))

;; breathing-fg: the rgb-fg string for the color lerped between c1 and c2 at hz.
(define (breathing-fg c1 c2 hz) (fg (lerp-color c1 c2 (pulse-alpha hz))))

;; ===== BANNER =====

(define MODEL    (or (getenv "AGENT_MODEL") "gemma4:31b-cloud")) ;; llama3.2 or deepseek-r1
(define ENDPOINT "http://localhost:11434/v1/chat/completions")

;; Quiet wordmark: ◆ thread · model. No box, no rule — the structure is
;; whitespace, the only decoration is the diamond in accent.
(define (banner-line)
  (string-append "  "
                 (style GLYPH-DIAMOND (fg accent)) " "
                 (style "thread" (string-append (fg ink) BOLD))
                 (style (string-append " · " MODEL) (fg faint))))

(define (exit-banner-line)
  (style (string-append "  " (make-string 5 (string-ref DASH 0))) (fg faint)))

(define (print-banner) (displayln (banner-line)) (newline))
(define (print-exit)   (newline) (displayln (exit-banner-line)))

;; ===== STREAMING PARSER =====
;;
;; Tag-spanning invariant: the parser NEVER emits a byte that is, or could yet
;; become, part of a <think>/</think> tag. State is 'normal or 'thinking; the
;; tag we hunt for depends on state. `pending` always holds a (possibly empty)
;; proper prefix of that target — the only bytes we are unsure about. On each
;; byte we form candidate = pending+byte and branch: (1) candidate == target →
;; toggle state, drop the tag bytes, clear pending; (2) candidate is still a
;; prefix of target → keep holding; (3) otherwise the held prefix was a false
;; alarm — flush the longest leading slice that cannot be a tag and re-seed
;; pending with the longest suffix that IS a fresh prefix. Since pending never
;; exceeds the 8-char "</think>", the lookahead is bounded. Trace on
;; "before<think>secret</think>after": tag bytes are consumed only at the ">"
;; that completes a tag, so response ends "beforeafter" and thinking "secret".

;; longest suffix of `candidate` that is a prefix of `target`.
(define (longest-suffix-prefix candidate target)
  (let loop ([k (min (string-length candidate) (string-length target))])
    (cond [(= k 0) 0]
          [(string=? (substring candidate (- (string-length candidate) k))
                     (substring target 0 k)) k]
          [else (loop (sub1 k))])))

;; ===== TEXT TYPE RENDERERS =====
;;
;; Every renderer returns a list of strings, one per visual line (no embedded
;; newlines). render-block is the single dispatcher over the categories the
;; Bare design keeps: user, thinking, response (with inline code), tool, error.

(define (wrap-chunks s n)
  (cond [(<= (string-length s) n) (list s)]
        [else (cons (substring s 0 n) (wrap-chunks (substring s n) n))]))

(define (split-lines s) (regexp-split #rx"\n" s))

;; 2 (user committed) — › glyph in accent, body in ink, 4-space continuation.
(define (render-user-committed-lines u)
  (define ls (split-lines u))
  (cons (string-append "  " (style GLYPH-USER (fg accent)) " " (style (car ls) (fg ink)))
        (map (lambda (l) (string-append "    " (style l (fg ink)))) (cdr ls))))

;; 1 (user input, live) — defined for completeness of the dispatcher; the main
;; loop uses cooked terminal input, so this path is exercised only by a future
;; raw-mode line editor.
(define (render-user-live-lines input)
  (list (string-append "  " (style GLYPH-USER (fg accent)) " "
                        (style input (fg ink))
                        (style GLYPH-CURSOR (fg accent)))))

;; 3 (agent thinking) — faint prose led by a spinner (active) or "·" (done).
;; No "thinking" header — the lead glyph and the dim color carry the meaning.
(define (render-thinking-lines ts final?)
  (define active? (and (turn-streaming? ts) (eq? (turn-state ts) 'thinking) (not final?)))
  (define ms (current-inexact-milliseconds))
  (define spin (string (string-ref BRAILLE
                                   (modulo (quotient (inexact->exact (floor ms)) 80) 10))))
  (define lead (if active?
                   (style spin (breathing-fg ink-soft accent 2.0))
                   (style GLYPH-DOT (fg faint))))
  (define body (split-lines (turn-thinking ts)))
  (cons (string-append "  " lead " " (style (car body) (fg faint)))
        (map (lambda (l) (string-append "    " (style l (fg faint)))) (cdr body))))

;; 4 (agent response) + inline 5 (code blocks) — no role glyph, no card fills.
;; The response reads as a paragraph of prose, indented under the user line.
;; Fenced code blocks become "· lang" in muted plus body in ink-soft, with one
;; extra indent step — no background, no left bar.

(define (parse-response-segments text)
  (let loop ([ls (split-lines text)] [in-code #f] [acc '()])
    (cond
      [(null? ls) (reverse acc)]
      [else
       (define ln (car ls))
       (cond
         [(regexp-match? #px"^\\s*```" ln)
          (if in-code
              (loop (cdr ls) #f acc)
              (loop (cdr ls) #t (cons (list 'code-open
                                            (string-trim (regexp-replace #px"^\\s*```" ln "")))
                                      acc)))]
         [in-code (loop (cdr ls) #t (cons (list 'code ln) acc))]
         [else    (loop (cdr ls) #f (cons (list 'text ln) acc))])])))

(define (render-response-lines ts final?)
  (define streaming? (and (turn-streaming? ts)
                          (eq? (turn-state ts) 'normal)
                          (not final?)))
  (define lines
    (let loop ([segs (parse-response-segments (turn-response ts))] [out '()])
      (cond
        [(null? segs) (reverse out)]
        [else
         (match (car segs)
           [(list 'text s)
            (loop (cdr segs) (cons (string-append "    " (style s (fg ink))) out))]
           [(list 'code-open lang)
            (if (non-empty-string? lang)
                (loop (cdr segs)
                      (cons (string-append "    "
                                           (style (string-append GLYPH-DOT " " lang) (fg muted)))
                            out))
                (loop (cdr segs) out))]
           [(list 'code s)
            (loop (cdr segs) (cons (string-append "      " (style s (fg ink-soft))) out))])])))
  ;; While streaming, blink the cursor at the end of the last line.
  (cond
    [(and streaming? (pair? lines))
     (define tail (style GLYPH-CURSOR (breathing-fg ink-soft accent 1.0)))
     (append (drop-right lines 1)
             (list (string-append (last lines) tail)))]
    [else lines]))

;; 7/8/9 (tool — one collapsed line)
;; Bare design: a single dim bullet per tool, e.g.
;;   "·  ran `git status` · 0.4s"   (done)
;;   "⠋  running `git status` · …"  (active)
;; The full output still flows back to the model — only the visual is reduced.
(define (render-tool-line t)
  (define ms (current-inexact-milliseconds))
  (define done? (eq? (tool-status t) 'done))
  (define spin (string (string-ref BRAILLE
                                   (modulo (quotient (inexact->exact (floor ms)) 80) 10))))
  (define elapsed-s
    (/ (- (if done? (tool-end t) ms) (tool-start t)) 1000.0))
  (define lead (if done?
                   (style GLYPH-DOT (fg faint))
                   (style spin (breathing-fg ink-soft accent 1.5))))
  (define verb (style (if done? "ran " "running ") (fg muted)))
  (define cmd  (style (string-append "`" (car (split-lines (tool-cmd t))) "`") (fg ink-soft)))
  (define meta (style (if done?
                          (format " · ~as" (~r elapsed-s #:precision '(= 1)))
                          " · …")
                      (fg faint)))
  (string-append "  " lead "  " verb cmd meta))

;; 10 (error)
(define (render-error-lines msg)
  (map (lambda (chunk)
         (string-append "  " (style (string-append GLYPH-ERR " " chunk)
                                    (string-append (fg error-c) BOLD))))
       (wrap-chunks (car (split-lines msg)) 66)))

;; --- the single dispatcher ---
(define (render-block category #:ts [ts #f] #:final? [final? #f] #:data [data #f] #:tool [tool #f])
  (case category
    [(user-live)      (render-user-live-lines data)]
    [(user-committed) (render-user-committed-lines data)]
    [(thinking)       (render-thinking-lines ts final?)]
    [(response)       (render-response-lines ts final?)]
    [(tool)           (list (render-tool-line tool))]
    [(error)          (render-error-lines data)]
    [else '()]))

(define (render-tool-lines t final?) (render-block 'tool #:tool t))

;; idle waiting indicator (animation 1)
(define (render-waiting-lines)
  (define ms (current-inexact-milliseconds))
  (define dots (make-string (modulo (quotient (inexact->exact (floor ms)) 150) 4) #\.))
  (list (string-append "  "
                        (style GLYPH-DOT (breathing-fg ink-soft accent 1.0)) " "
                        (style (string-append "thinking" dots) (fg faint)))))

;; ===== ANIMATIONS & LIVE REGION =====
;;
;; Redraw invariant: after frame N draws, the live region looks identical no
;; matter what frame N-1 drew or where it left the cursor. Enforced by this
;; exact byte sequence every frame: CR (column 0 of the current/last line) →
;; cursor-up(prev-lines-1) (lands on the top line, column unchanged = 0) →
;; CLR-EOS (wipe the whole region below) → write the freshly built lines →
;; record line count for frame N+1. Line wrap is OFF during the turn, so one
;; logical line == one visual line and counting list length is exact. We never
;; combine cursor-up with a clear that keeps the column (the classic smear);
;; CR forces column 0 first. Trace "abcdefghij": each frame re-enters at
;; (top,0), clears, rewrites "  ⟡ abc…", so no stale prefix survives.

(struct turn (user
              [thinking #:mutable] [response #:mutable]
              [state #:mutable] [pending #:mutable] [tools #:mutable]
              [waiting? #:mutable] [streaming? #:mutable]
              [interrupted? #:mutable] [error #:mutable]
              prev-lines stop lock render-lock))

(struct tool (cmd [output #:mutable] [status #:mutable] [start #:mutable] [end #:mutable]))

(define (make-turn user)
  (turn user "" "" 'normal "" '() #t #f #f #f
        (box 0) (box #f) (make-semaphore 1) (make-semaphore 1)))

;; --- shared-state mutators (all under the per-turn content lock) ---
(define (with-lock ts thunk) (call-with-semaphore (turn-lock ts) thunk))

(define (emit-active! ts s)
  (if (eq? (turn-state ts) 'thinking)
      (set-turn-thinking! ts (string-append (turn-thinking ts) s))
      (set-turn-response! ts (string-append (turn-response ts) s))))

(define (feed-char! ts c)
  (define target (if (eq? (turn-state ts) 'normal) "<think>" "</think>"))
  (define candidate (string-append (turn-pending ts) (string c)))
  (cond
    [(string=? candidate target)
     (set-turn-state! ts (if (eq? (turn-state ts) 'normal) 'thinking 'normal))
     (set-turn-pending! ts "")]
    [(string-prefix? target candidate)
     (set-turn-pending! ts candidate)]
    [else
     (define k (longest-suffix-prefix candidate target))
     (define flush-len (- (string-length candidate) k))
     (emit-active! ts (substring candidate 0 flush-len))
     (set-turn-pending! ts (substring candidate flush-len))]))

(define (feed-content! ts str)
  (with-lock ts (lambda () (for ([c (in-string str)]) (feed-char! ts c)))))

(define (mark-token! ts) (set-turn-waiting?! ts #f))
(define (add-tool! ts t) (with-lock ts (lambda () (set-turn-tools! ts (append (turn-tools ts) (list t))))))
(define (append-tool-output! ts t s)
  (with-lock ts (lambda () (set-tool-output! t (string-append (tool-output t) s)))))

;; --- frame assembly ---
(define (build-frame-lines ts final?)
  (with-lock ts
    (lambda ()
      (append
       (render-block 'user-committed #:data (turn-user ts))
       (if (non-empty-string? (turn-thinking ts)) (render-block 'thinking #:ts ts #:final? final?) '())
       (if (non-empty-string? (turn-response ts)) (render-block 'response #:ts ts #:final? final?) '())
       (append-map (lambda (t) (render-tool-lines t final?)) (turn-tools ts))
       (if (and (turn-waiting? ts) (not final?)) (render-waiting-lines) '())
       (if (turn-error ts) (render-block 'error #:data (turn-error ts)) '())
       (if (turn-interrupted? ts)
           (list (string-append "  " (style (string-append GLYPH-ERR " interrupted")
                                            (string-append (fg error-c) BOLD))))
           '())))))

(define (render-frame ts final?)
  (call-with-semaphore (turn-render-lock ts)
    (lambda ()
      (define lines (build-frame-lines ts final?))
      (define prev (unbox (turn-prev-lines ts)))
      (define o (open-output-string))
      (write-string SYNC-ON o)
      (write-string CR o)                                   ; column 0
      (when (> prev 1) (write-string (cursor-up (sub1 prev)) o)) ; up to top line
      (write-string CLR-EOS o)                              ; wipe region
      (write-string (string-join lines "\n") o)             ; write content
      (write-string SYNC-OFF o)
      (set-box! (turn-prev-lines ts) (length lines))        ; geometry for next frame
      (display (get-output-string o))
      (flush-output))))

;; ~33ms tick under the turn's custodian; killed on completion or cancellation.
(define (animation-loop ts)
  (let loop ()
    (unless (unbox (turn-stop ts))
      (render-frame ts #f)
      (sleep 0.033)
      (loop))))

;; ===== HTTP + SSE =====
;;
;; POST stream:true with the bash tool spec, read the body as Server-Sent
;; Events. Each "data: <json>" line is a whole event (read-line waits for the
;; newline, so JSON is never split); "[DONE]" ends the stream. We feed
;; delta.content through the tag parser and accumulate delta.tool_calls by
;; index. This code only mutates the shared buffers — it never writes to the
;; terminal, so the renderer can never show a partial event, a "data:" prefix,
;; or the sentinel.

(define SYSTEM-PROMPT
  (string-append
   "You are a terse coding assistant running in a terminal. You can run shell "
   "commands with the bash tool to inspect files, run code, and verify results. "
   "Prefer small, safe commands and explain briefly what you are doing. Keep "
   "answers tight; use fenced code blocks for code."))

(define BASH-TOOL
  (hash 'type "function"
        'function (hash 'name "bash"
                        'description "Run a shell command; returns combined stdout/stderr."
                        'parameters (hash 'type "object"
                                          'properties (hash 'command
                                                            (hash 'type "string"
                                                                  'description "The shell command to execute."))
                                          'required (list "command")))))

(struct tcacc ([id #:mutable] [name #:mutable] [args #:mutable]))

(define (accumulate-tool-calls! acc tcs)
  (for ([tc (in-list tcs)])
    (define idx (hash-ref tc 'index 0))
    (define rec (hash-ref! acc idx (lambda () (tcacc #f "" ""))))
    (define id (hash-ref tc 'id #f))
    (when id (set-tcacc-id! rec id))
    (define fn (hash-ref tc 'function (hash)))
    (define nm (hash-ref fn 'name #f))
    (when nm (set-tcacc-name! rec (string-append (tcacc-name rec) nm)))
    (define ar (hash-ref fn 'arguments #f))
    (when ar
      (define ars (if (string? ar) ar (jsexpr->string ar)))
      (set-tcacc-args! rec (string-append (tcacc-args rec) ars)))))

(define (process-delta! ts data acc raw)
  (define choices (hash-ref data 'choices '()))
  (when (pair? choices)
    (define delta (hash-ref (car choices) 'delta (hash)))
    (define content (hash-ref delta 'content #f))
    (when (and (string? content) (non-empty-string? content))
      (write-string content raw)
      (mark-token! ts)
      (feed-content! ts content))
    (define tcs (hash-ref delta 'tool_calls #f))
    (when (list? tcs)
      (mark-token! ts)
      (accumulate-tool-calls! acc tcs))))

;; returns (values raw-content-string sorted-tcacc-list)
(define (stream-completion ts msgs)
  (set-turn-streaming?! ts #t)
  (define body (hash 'model MODEL 'messages msgs 'stream #t 'tools (list BASH-TOOL)))
  (define acc (make-hash))
  (define raw (open-output-string))
  (define resp (post ENDPOINT
                     #:headers (hasheq 'content-type "application/json")
                     #:data (string->bytes/utf-8 (jsexpr->string body))
                     ;; local inference (esp. cold model loads) far outlasts the
                     ;; 30s default; keep a short connect bound, long request bound.
                     #:timeouts (make-timeout-config #:connect 15 #:request 600)
                     #:stream? #t))
  (define in (response-output resp))
  (let loop ()
    (define line (read-line in 'any))
    (cond
      [(eof-object? line) (void)]
      [(string-prefix? line "data:")
       (define payload (string-trim (substring line 5)))
       (cond
         [(string=? payload "[DONE]") (void)]
         [(string=? payload "") (loop)]
         [else
          (define data (with-handlers ([exn:fail? (lambda (_) #f)]) (string->jsexpr payload)))
          (when data (process-delta! ts data acc raw))
          (loop)])]
      [else (loop)]))
  (response-close! resp)
  (set-turn-streaming?! ts #f)
  (values (get-output-string raw)
          (map cdr (sort (hash->list acc) < #:key car))))

;; ===== BASH TOOL =====
;;
;; Cancellation reach: the subprocess is created while current-custodian is the
;; turn custodian, so its pipe ports are freed on shutdown — but the child
;; process itself we kill explicitly via current-subproc, which the SIGINT
;; handler reads. The animation thread and the HTTP ports are pure custodian
;; resources and die with the shutdown; the subprocess is the one piece that
;; needs the explicit handler.

(define current-subproc (box #f))
(define (kill-subproc!)
  (define sp (unbox current-subproc))
  (when sp
    (with-handlers ([exn:fail? void]) (subprocess-kill sp #t))
    (set-box! current-subproc #f)))

(define (extract-command args-str)
  (define j (with-handlers ([exn:fail? (lambda (_) #f)]) (string->jsexpr args-str)))
  (if (and (hash? j) (string? (hash-ref j 'command #f))) (hash-ref j 'command) args-str))

(define (execute-bash! ts cmd)
  (define t (tool cmd "" 'running (current-inexact-milliseconds) #f))
  (add-tool! ts t)
  (define result
    (with-handlers ([exn:fail? (lambda (e) (string-append "error: " (exn-message e)))])
      (define-values (sp child-out child-in _err)
        (subprocess #f #f 'stdout "/bin/sh" "-c" (string-append cmd " 2>&1")))
      (set-box! current-subproc sp)
      (close-output-port child-in)            ; child sees EOF on stdin
      (let loop ()
        (define line (read-line child-out 'any))
        (unless (eof-object? line)
          (append-tool-output! ts t (string-append line "\n"))
          (loop)))
      (subprocess-wait sp)
      (set-box! current-subproc #f)
      (close-input-port child-out)
      (tool-output t)))
  (set-tool-status! t 'done)
  (set-tool-end! t (current-inexact-milliseconds))
  result)

;; ===== AGENT LOOP =====

(define history (box (list (hash 'role "system" 'content SYSTEM-PROMPT))))
(define id-counter (box 0))
(define (gen-id) (set-box! id-counter (add1 (unbox id-counter))) (format "call_~a" (unbox id-counter)))

;; Drive completions until the model stops asking for tools (capped). Streams
;; assistant text into the buffers and runs each requested bash call, threading
;; the tool results back into the conversation. Persists the exchange so later
;; turns keep context.
(define (run-agent ts)
  (let loop ([msgs (append (unbox history) (list (hash 'role "user" 'content (turn-user ts))))]
             [iter 0])
    (define-values (raw tcs) (stream-completion ts msgs))
    (cond
      [(and (pair? tcs) (< iter 8))
       (define calls
         (for/list ([t tcs])
           (hash 'id (or (tcacc-id t) (gen-id)) 'type "function"
                 'function (hash 'name (tcacc-name t) 'arguments (tcacc-args t)))))
       (define assistant-msg (hash 'role "assistant" 'content raw 'tool_calls calls))
       (define tool-msgs
         (for/list ([t tcs] [call calls])
           (define out (execute-bash! ts (extract-command (tcacc-args t))))
           (hash 'role "tool" 'tool_call_id (hash-ref call 'id) 'content out)))
       (loop (append msgs (list assistant-msg) tool-msgs) (add1 iter))]
      [else
       (set-box! history (append msgs (list (hash 'role "assistant" 'content raw))))])))

;; A turn is one cancellable unit: HTTP, animation thread, and any subprocess
;; all run under `cust`. Ctrl+C raises exn:break on this (main) thread; the
;; handler stops the frame loop, kills the child, and shuts the custodian —
;; control falls through to a final settled render and returns to the prompt.
;; The program never exits here.
(define (run-turn user-text)
  (define cust (make-custodian))
  (define ts (make-turn user-text))
  (dynamic-wind
   (lambda () (display (string-append HIDE WRAP-OFF)) (flush-output))
   (lambda ()
     (with-handlers ([exn:break?
                      (lambda (_)
                        (set-box! (turn-stop ts) #t)
                        (kill-subproc!)
                        (custodian-shutdown-all cust)
                        (set-turn-interrupted?! ts #t))]
                     [exn:fail?
                      (lambda (e)
                        (set-box! (turn-stop ts) #t)
                        (kill-subproc!)
                        (custodian-shutdown-all cust)
                        (set-turn-error! ts (exn-message e)))])
       (parameterize ([current-custodian cust])
         (break-enabled #t)
         (define anim (thread (lambda () (animation-loop ts))))
         (run-agent ts)
         (set-box! (turn-stop ts) #t)
         (thread-wait anim)))
     ;; final settled frame while wrap is still off and breaks are masked
     (parameterize-break #f (render-frame ts #t)))
   (lambda () (display (string-append WRAP-ON SHOW)) (flush-output)))
  (parameterize-break #f (commit-turn ts)))

;; Turn separator: blank · hairline rule · blank. The rule is the only
;; chrome the Bare design keeps — sits just above the next prompt as a
;; soft visual break between turns.
(define (commit-turn ts)
  (display (string-append "\n\n"
                          (style (string-append "  " (make-string 60 (string-ref DASH 0)))
                                 (fg rule-soft))
                          "\n\n"))
  (flush-output))

;; ===== MAIN =====

(define (read-prompt)
  (display (string-append "  " (style GLYPH-USER (fg accent)) " " (fg ink)))
  (flush-output)
  (begin0
    (with-handlers ([exn:break? (lambda (_) (display RESET) (newline) 'break)])
      (read-line (current-input-port) 'any))
    (display RESET) (flush-output)))

(define (main)
  (break-enabled #t)
  (print-banner)
  (let loop ()
    (define line (read-prompt))
    (cond
      [(eof-object? line) (print-exit)]
      [(eq? line 'break) (loop)]
      [(string=? (string-trim line) "exit") (print-exit)]
      [(string=? (string-trim line) "") (loop)]
      [else
       ;; the terminal echoed "  ❯ <input>\n"; reclaim that line as the live
       ;; region's top-left so the redraw geometry starts clean.
       (display (string-append (cursor-up 1) CR CLR-LINE))
       (flush-output)
       (run-turn (string-trim line))
       (loop)])))

;; Global cleanup runs whatever the exit path: show cursor, reset SGR, re-enable
;; wrap. The only intended exits are Ctrl+D and `exit`, both via main returning.
(module+ main
  (dynamic-wind
   void
   main
   (lambda () (display (string-append SHOW RESET WRAP-ON)) (flush-output))))
