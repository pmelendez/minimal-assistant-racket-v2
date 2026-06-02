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
         racket/system
         racket/runtime-path)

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
(define accent    '(210 105 74))    ; #d2694a — "Ember", the one fixed brand accent
(define rule-soft '(56 52 46))      ; thin rule above prompt and turn separator
(define error-c      '(184 70 56))     ; slate-danger #a83a26, lifted for dark bg
(define str-c        '(152 190 140))   ; muted green — string values
(define num-c        '(190 160 110))   ; warm amber — numbers / booleans
(define accent-dim-c '(150 78 55))     ; dimmed accent — code borders, inline code
(define code-bg-c    '(40 37 33))      ; warm dark — distinct from terminal bg on dark themes

(define GLYPH-USER    "›")
(define GLYPH-DOT     "·")
(define GLYPH-DIAMOND "◆")
(define GLYPH-CURSOR  "▎")
(define GLYPH-ERR     "⚠")
(define BRAILLE       "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
(define DASH          "─")
(define GLYPH-BLOCK        "░")
(define GLYPH-OPEN-DIAMOND "◇")
(define GLYPH-VBAR         "│")
(define GLYPH-CORNER       "┌")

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

(define debug-mode
  (box (or (equal? (getenv "AGENT_DEBUG") "1")
           (and (member "--debug" (vector->list (current-command-line-arguments))) #t))))

(define (debug?) (unbox debug-mode))
(define (set-debug! v) (set-box! debug-mode v))

;; Quiet wordmark: ◆ thread · model. No box, no rule — the structure is
;; whitespace, the only decoration is the diamond in accent.
(define (banner-line)
  (string-append
   "  "
   (style GLYPH-DIAMOND (fg accent))
   (style " yert" BOLD)
   (style (string-append " · " MODEL) DIM)))

(define (exit-banner-line)
  (style (string-append "  " (make-string 5 (string-ref DASH 0))) DIM))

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

(define (terminal-cols)
  (define v (getenv "COLUMNS"))
  (or (and v (string->number v)) 80))

;; Strip ANSI SGR escape sequences to compute visible column width.
(define (strip-ansi s) (regexp-replace* #px"\x1b\\[[0-9;]*m" s ""))
(define (visual-length s) (string-length (strip-ansi s)))

;; Word-wrap `s` to at most `max-cols` visible columns.
;; Uses visual-length so pre-styled strings (with SGR codes) wrap correctly.
(define (word-wrap s max-cols)
  (if (<= (visual-length s) max-cols)
      (list s)
      (let loop ([words (string-split s " ")] [line ""] [out '()])
        (cond
          [(null? words)
           (reverse (if (non-empty-string? line) (cons line out) out))]
          [else
           (define w (car words))
           (define candidate (if (string=? line "") w (string-append line " " w)))
           (cond
             [(<= (visual-length candidate) max-cols) (loop (cdr words) candidate out)]
             [(string=? line "")                      (loop (cdr words) "" (cons w out))]
             [else                                    (loop words "" (cons line out))])]))))

;; Inline Markdown → styled string. One prose line in, one styled line out.
;; ATX headers are handled separately in parse-response-segments.
(define (render-inline-md s)
  (define s1 (regexp-replace* #px"\\*\\*(.+?)\\*\\*" s
                               (lambda (_ cap) (style cap BOLD))))
  (define s2 (regexp-replace* #px"__(.+?)__" s1
                               (lambda (_ cap) (style cap BOLD))))
  (define s3 (regexp-replace* #px"\\*([^*\n]+?)\\*" s2
                               (lambda (_ cap) (style cap ITALIC))))
  (define s4 (regexp-replace* #px"_([^_\n]+?)_" s3
                               (lambda (_ cap) (style cap ITALIC))))
  (regexp-replace* #px"`([^`\n]+?)`" s4
                   (lambda (_ cap) (style cap (fg accent-dim-c)))))

;; Code token highlighting -------------------------------------------------

;; Scalar value for JSON / YAML: numbers, booleans, or bare strings.
(define (highlight-scalar s)
  (cond [(string=? s "") ""]
        [(regexp-match? #px"^-?[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?$" s) (style s (fg num-c))]
        [(regexp-match? #px"^(?i:true|false|null|yes|no)$" s) (style s BOLD)]
        [else (style s (fg str-c))]))

(define (highlight-json-line line)
  (let loop ([s line] [acc '()])
    (cond
      [(string=? s "") (apply string-append (reverse acc))]
      ;; Object key: "string" followed by optional-whitespace colon
      [(regexp-match #px"^(\"(?:[^\"\\\\]|\\\\.)*\")(\\s*:)" s)
       => (lambda (m)
            (define str-tok (cadr m))
            (define colon-tok (caddr m))
            (loop (substring s (+ (string-length str-tok) (string-length colon-tok)))
                  (cons (string-append (style str-tok (fg accent)) (style colon-tok (fg muted)))
                        acc)))]
      ;; String value (not followed by colon)
      [(regexp-match #px"^\"(?:[^\"\\\\]|\\\\.)*\"" s)
       => (lambda (m)
            (define tok (car m))
            (loop (substring s (string-length tok)) (cons (style tok (fg str-c)) acc)))]
      ;; Number
      [(regexp-match #px"^-?[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?" s)
       => (lambda (m)
            (define tok (car m))
            (loop (substring s (string-length tok)) (cons (style tok (fg num-c)) acc)))]
      ;; Boolean / null
      [(regexp-match #px"^(true|false|null)" s)
       => (lambda (m)
            (define tok (car m))
            (loop (substring s (string-length tok))
                  (cons (style tok BOLD (fg accent-dim-c)) acc)))]
      ;; Structural punctuation
      [(regexp-match #px"^[{}\\[\\]:,]" s)
       => (lambda (m)
            (define tok (car m))
            (loop (substring s (string-length tok)) (cons (style tok (fg muted)) acc)))]
      [else (loop (substring s 1) (cons (string (string-ref s 0)) acc))])))

(define (highlight-yaml-line line)
  (cond
    ;; Comment
    [(regexp-match? #px"^\\s*#" line) (style line DIM)]
    ;; List bullet: - item
    [(regexp-match #px"^(\\s*-\\s)(.*)" line)
     => (lambda (m)
          (string-append (style (cadr m) (fg accent-dim-c))
                         (highlight-scalar (caddr m))))]
    ;; Mapping key: key: value
    [(regexp-match #px"^(\\s*\\S[^:]*)(:\\s*)(.*)" line)
     => (lambda (m)
          (string-append (style (cadr m) (fg accent))
                         (style (caddr m) (fg muted))
                         (highlight-scalar (cadddr m))))]
    [else (highlight-scalar line)]))

(define (highlight-generic-line line)
  (let loop ([s line] [acc '()])
    (cond
      [(string=? s "") (apply string-append (reverse acc))]
      ;; Comment to end of line
      [(regexp-match? #px"^(//|#|--)" s)
       (loop "" (cons (style s DIM) acc))]
      ;; Double-quoted string
      [(regexp-match #px"^\"[^\"]*\"" s)
       => (lambda (m)
            (define tok (car m))
            (loop (substring s (string-length tok)) (cons (style tok (fg str-c)) acc)))]
      ;; Single-quoted string
      [(regexp-match #px"^'[^']*'" s)
       => (lambda (m)
            (define tok (car m))
            (loop (substring s (string-length tok)) (cons (style tok (fg str-c)) acc)))]
      ;; Number
      [(regexp-match #px"^-?[0-9]+(\\.[0-9]+)?" s)
       => (lambda (m)
            (define tok (car m))
            (loop (substring s (string-length tok)) (cons (style tok (fg num-c)) acc)))]
      [else (loop (substring s 1) (cons (string (string-ref s 0)) acc))])))

(define (highlight-code-line lang line)
  (case (string-downcase lang)
    [("json")       (highlight-json-line line)]
    [("yaml" "yml") (highlight-yaml-line line)]
    [else           (highlight-generic-line line)]))

;; Render one code line: apply per-language highlight, then pad to CODE-BG-WIDTH
;; with the code background color. Any internal RESET is followed by a bg
;; re-assertion so the background extends through the entire line.
(define code-bg-seq (rgb-bg code-bg-c))

(define (render-code-bg-line prefix highlighted)
  (define base (string-append code-bg-seq (fg ink-soft)))
  (define (patch s) (regexp-replace* #px"\x1b\\[0m" s (string-append RESET base)))
  (define vlen (+ (visual-length prefix) (visual-length highlighted)))
  (define pad-count (max 0 (- (terminal-cols) vlen)))
  (string-append base (patch prefix) (patch highlighted) (make-string pad-count #\space) RESET))

;; 2 (user committed) — › glyph in accent, body in ink, 4-space continuation.
(define (render-user-committed-lines u)
  (define ls (split-lines u))
  (cons (string-append "  " (style GLYPH-USER (fg accent)) " " (car ls))
        (map (lambda (l) (string-append "    " l)) (cdr ls))))

;; 1 (user input, live) — defined for completeness of the dispatcher; the main
;; loop uses cooked terminal input, so this path is exercised only by a future
;; raw-mode line editor.
(define (render-user-live-lines input)
  (list (string-append "  " (style GLYPH-USER (fg accent)) " "
                        input
                        (style GLYPH-CURSOR (fg accent)))))

;; 3 (agent thinking) — faint prose led by a spinner (active) or "·" (done).
;; No "thinking" header — the lead glyph and the dim color carry the meaning.
(define (render-thinking-lines ts final?)
  (define active? (and (turn-streaming? ts) (eq? (turn-state ts) 'thinking) (not final?)))
  (define ms (current-inexact-milliseconds))
  (define spin (string (string-ref BRAILLE
                                   (modulo (quotient (inexact->exact (floor ms)) 80) 10))))
  (define lead (if active?
                   (style spin (breathing-fg muted accent 2.0))
                   (style GLYPH-DOT DIM)))
  (define body (split-lines (turn-thinking ts)))
  (cons (string-append "  " lead " " (style (car body) DIM))
        (map (lambda (l) (string-append "    " (style l DIM))) (cdr body))))

;; 4 (agent response) + inline 5 (code blocks) — no role glyph, no card fills.
;; The response reads as a paragraph of prose, indented under the user line.
;; Fenced code blocks become "· lang" in muted plus body in ink-soft, with one
;; extra indent step — no background, no left bar.

(define (parse-response-segments text)
  (let loop ([ls (split-lines text)] [code-lang #f] [acc '()])
    (cond
      [(null? ls) (reverse acc)]
      [else
       (define ln (car ls))
       (cond
         [(regexp-match? #px"^\\s*```" ln)
          (if code-lang
              (loop (cdr ls) #f acc)
              (let ([lang (string-trim (regexp-replace #px"^\\s*```" ln ""))])
                (loop (cdr ls) lang (cons (list 'code-open lang) acc))))]
         [code-lang
          (loop (cdr ls) code-lang (cons (list 'code code-lang ln) acc))]
         [(regexp-match? #px"^-{3,}$" (string-trim ln))
          (loop (cdr ls) #f (cons '(hr) acc))]
         [(regexp-match #px"^(#{1,3})\\s+(.*)" ln)
          => (lambda (m)
               (loop (cdr ls) #f
                     (cons (list 'header (string-length (cadr m)) (caddr m)) acc)))]
         [else (loop (cdr ls) #f (cons (list 'text ln) acc))])])))
(define (render-response-lines ts final?)
  (define streaming? (and (turn-streaming? ts)
                          (eq? (turn-state ts) 'normal)
                          (not final?)))
  (define lines
    (let loop ([segs (parse-response-segments (turn-response ts))] [out '()] [first? #t])
      (cond
        [(null? segs) (reverse out)]
        [else
         (match (car segs)
           [(list 'text s)
            (cond
              [(string=? s "")
               (loop (cdr segs) (cons "" out) first?)]
              [first?
               (define wrapped (word-wrap (render-inline-md s) (- (terminal-cols) 4)))
               (define first-line
                 (string-append "  " (style GLYPH-OPEN-DIAMOND (fg muted)) " " (car wrapped)))
               (define rest-lines
                 (map (lambda (l) (string-append "    " l)) (cdr wrapped)))
               (loop (cdr segs)
                     (append (reverse (cons first-line rest-lines)) out)
                     #f)]
              [else
               (define wrapped (word-wrap (render-inline-md s) (- (terminal-cols) 4)))
               (loop (cdr segs)
                     (append (reverse (map (lambda (l) (string-append "    " l)) wrapped)) out)
                     #f)])]
           [(list 'header level text)
            (define indent (make-string (* 2 (sub1 level)) #\space))
            (loop (cdr segs)
                  (cons ""
                        (cons (string-append "    " indent (style text (fg accent) BOLD))
                              out))
                  #f)]
           [(list 'code-open lang)
            (if (non-empty-string? lang)
                (loop (cdr segs)
                      (cons (string-append "  " (style GLYPH-DOT (fg muted)) " " (style lang DIM)) out)
                      first?)
                (loop (cdr segs) out first?))]
           [(list 'code lang s)
            (define bar (style GLYPH-VBAR (fg faint)))
            (define prefix (string-append "  " bar " "))
            (loop (cdr segs)
                  (cons (render-code-bg-line prefix (highlight-code-line lang s)) out)
                  first?)]
           [(list 'hr)
            (loop (cdr segs)
                  (cons (string-append "    " (style "───" (fg faint))) out)
                  first?)])])))
  ;; While streaming, blink the cursor at the end of the last line.
  (cond
    [(and streaming? (pair? lines))
     (define tail (style GLYPH-CURSOR (breathing-fg muted accent 1.0)))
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
                   (style GLYPH-DOT DIM)
                   (style spin (breathing-fg muted accent 1.5))))
  (define verb (style (if done? "ran " "running ") DIM))
  (define cmd  (string-append "`" (car (split-lines (tool-cmd t))) "`"))
  (define meta (style (if done?
                          (format " · ~as" (~r elapsed-s #:precision '(= 1)))
                          " · …")
                      DIM))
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
                        (style GLYPH-DOT (breathing-fg muted accent 1.0)) " "
                        (style (string-append "thinking" dots) DIM))))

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
              [debug-log #:mutable]
              prev-lines stop lock render-lock))

(struct tool (cmd [output #:mutable] [status #:mutable] [start #:mutable] [end #:mutable]))

(define (make-turn user)
  (turn user "" "" 'normal "" '() #t #f #f #f '()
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
      (write-string RESET o)                                ; clear stale SGR before wipe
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

;(define SYSTEM-PROMPT
;  (string-append
;   "You are a terse coding assistant running in a terminal. You can run shell "
;   "commands with the bash tool to inspect files, run code, and verify results. "
;   "Prefer small, safe commands and explain briefly what you are doing. "
;   "Available tools: bash"
;   "Keep answers tight; use fenced code blocks for code."))

(define SYSTEM-PROMPT
  "
You are a terse coding assistant running in a terminal. You can run shell
commands with the bash tool to inspect files, run code, and verify results. 
Prefer small, safe commands and explain briefly what you are doing. 

Available tools: 
- bash: Run a shell command; returns combined stdout/stderr.

In addition to the tools above, you may have access to other custom tools depending on the project.

Keep answers tight; use fenced code blocks for code.")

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
  (debug-log! ts "request" (lambda () (jsexpr->string body #:indent 2)))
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
  (debug-log! ts "tool input" (lambda () cmd))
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
  (debug-log! ts "tool output" (lambda () result))
  result)

;; ===== AGENT LOOP =====

(define (debug-log! ts label body-thunk)
  (when (debug?)
    (define body (body-thunk))
    (set-turn-debug-log! ts (append (turn-debug-log ts) (list (cons label body))))))

(define (print-debug-block label body)
  (displayln
    (string-append
      "  " (style (string-append GLYPH-DIAMOND " debug · " label) DIM)
      "\n"
      (string-join
        (map (lambda (line) (string-append "  " (style line DIM)))
             (split-lines body))
        "\n")
      "\n")))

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
    (debug-log! ts "raw response" (lambda () raw))
    (for ([t (in-list tcs)])
      (debug-log! ts (format "tool call · ~a" (tcacc-name t))
                  (lambda () (format "id: ~a\nname: ~a\narguments: ~a"
                                     (or (tcacc-id t) "?") (tcacc-name t) (tcacc-args t)))))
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
                                 DIM)
                          "\n\n"))
  (flush-output)
  (when (debug?)
    (for ([entry (turn-debug-log ts)])
      (print-debug-block (car entry) (cdr entry)))
    (flush-output)))

;; ===== PROMPT HISTORY =====
;;
;; Each submitted prompt is appended to .thread/history, one entry per line.
;; Literal newlines within a prompt are stored as the two-character sequence \n
;; so the file remains line-oriented. The in-memory list `prompt-history` is a
;; flat list of decoded strings, oldest-first.

(define HISTORY-DIR  ".thread")
(define HISTORY-FILE (build-path HISTORY-DIR "history"))

(define (ensure-history-dir!)
  (unless (directory-exists? HISTORY-DIR) (make-directory HISTORY-DIR)))

(define (encode-history-entry s) (string-replace s "\n" "\\n"))
(define (decode-history-entry s) (string-replace s "\\n" "\n"))

(define prompt-history (box '()))

(define (load-history!)
  (set-box! prompt-history
    (if (file-exists? HISTORY-FILE)
        (with-handlers ([exn:fail? (lambda (_) '())])
          (call-with-input-file HISTORY-FILE
            (lambda (in)
              (let loop ([acc '()])
                (define ln (read-line in 'any))
                (if (eof-object? ln)
                    (filter non-empty-string? (reverse acc))
                    (loop (cons (decode-history-entry ln) acc)))))))
        '())))

(define (save-prompt! prompt)
  (ensure-history-dir!)
  (call-with-output-file HISTORY-FILE
    (lambda (out) (displayln (encode-history-entry prompt) out))
    #:exists 'append)
  (set-box! prompt-history (append (unbox prompt-history) (list prompt))))

;; ===== COMMAND SYSTEM =====
;;
;; Commands live in commands/*.rkt — each file provides a single binding
;; `commands`, which is a plain list of hashes with keys:
;;   'name    — string without "/", used for matching/display (e.g. "echo")
;;   'summary — one-line description shown in the autocomplete menu
;;   'run     — (lambda (arg ctx) ...) where arg is the raw string after the
;;              command name (possibly "") and ctx is a hash with keys:
;;                'print    — (-> string? void) outputs one line to the terminal
;;                'commands — the current command table (listof hash?) for /help
;;
;; Plain hashes are used so command files need no imports from agent.rkt.
;; Last-loaded-wins on name collisions; a broken file is skipped with a dim note.
;; The table is built once at startup and sorted alphabetically by name.

(define-runtime-path commands-dir "commands")

(define command-table (box '()))

(define (load-commands!)
  (define table (make-hash))
  (when (directory-exists? commands-dir)
    (for ([entry (in-list (directory-list commands-dir #:build? #t))])
      (when (and (file-exists? entry)
                 (string-suffix? (path->string entry) ".rkt"))
        (with-handlers
          ([exn:fail?
            (lambda (e)
              (displayln (style (format "  skipped ~a: ~a"
                                       (path->string entry) (exn-message e))
                                DIM))
              (flush-output))])
          (define cmds (dynamic-require entry 'commands))
          (for ([cmd (in-list cmds)])
            (define name (hash-ref cmd 'name ""))
            (when (hash-has-key? table name)
              (displayln (style (format "  note: /~a redefined by ~a"
                                       name (path->string entry))
                                DIM))
              (flush-output))
            (hash-set! table name cmd))))))
  (set-box! command-table
            (sort (hash-values table) string<? #:key (lambda (c) (hash-ref c 'name "")))))

(define (make-cmd-ctx)
  (hash 'print      (lambda (s) (displayln s) (flush-output))
        'commands   (unbox command-table)
        'print-exit print-exit
        'debug?     debug?
        'set-debug! set-debug!))

;; Returns the subset of command-table whose name has `query` as a prefix.
(define (command-matches query)
  (filter (lambda (c) (string-prefix? (hash-ref c 'name "") query))
          (unbox command-table)))

;; Render the autocomplete menu as a list of visual-line strings (same contract
;; as other renderers). hi-idx is the 0-based highlighted row within `items`.
(define MAX-MENU-ROWS 8)

(define (render-command-menu items hi-idx)
  (define visible (take items (min MAX-MENU-ROWS (length items))))
  (define more    (- (length items) (length visible)))
  (define safe-hi (if (> (length visible) 0) (min hi-idx (sub1 (length visible))) 0))
  (define rows
    (for/list ([cmd (in-list visible)] [i (in-naturals)])
      (define name-s    (string-append "/" (hash-ref cmd 'name "")))
      (define summary-s (hash-ref cmd 'summary ""))
      (if (= i safe-hi)
          (string-append "  " (style (string-append GLYPH-USER " " name-s) (fg accent))
                         "  " summary-s)
          (string-append "    " (style name-s DIM)
                         "  " (style summary-s DIM)))))
  (if (> more 0)
      (append rows (list (string-append "    " (style (format "+~a more" more) DIM))))
      rows))

;; Look up and execute a /command line, or render an error for unknown commands.
;; Returns the value produced by the command's run proc (or #f for errors).
;; When that value is 'exit, the caller should not loop — no separator is printed.
(define (dispatch-slash line)
  (define m (regexp-match #rx"^/([^ ]*) ?(.*)$" line))
  (define-values (cmd-name cmd-arg)
    (if m
        (values (cadr m) (string-trim (caddr m)))
        (values "" "")))
  (define cmd (findf (lambda (c) (string=? (hash-ref c 'name "") cmd-name))
                     (unbox command-table)))
  (define run-result
    (if cmd
        ((hash-ref cmd 'run) cmd-arg (make-cmd-ctx))
        (begin
          (for ([ln (render-block 'error #:data (format "unknown command: /~a" cmd-name))])
            (displayln ln))
          (flush-output)
          #f)))
  (unless (eq? run-result 'exit)
    (display (string-append "\n\n"
                            (style (string-append "  " (make-string 60 (string-ref DASH 0)))
                                   DIM)
                            "\n\n"))
    (flush-output))
  run-result)

;; ===== RAW-MODE LINE EDITOR =====
;;
;; Replaces the cooked read-line prompt with a character-at-a-time editor that
;; supports left/right cursor movement, backspace, and up/down history navigation.
;;
;; Terminal mode protocol: stty raw -echo before reading, stty sane after.
;; dynamic-wind guarantees the restore call runs even on exceptions.
;;
;; History model:
;;   hist-idx = -1          → "current" input (saved-input preserves it while browsing)
;;   hist-idx = 0..len-1    → a previous entry (0 = oldest, len-1 = most recent)
;; Pressing Enter saves whatever is in the buffer as a *new* history entry, so
;; editing an old prompt and submitting it creates a copy, leaving the original intact.

(define (stty-raw!)  (void (system "stty raw -echo 2>/dev/null")))
(define (stty-sane!) (void (system "stty sane 2>/dev/null")))

(define (cursor-left  n) (if (> n 0) (format "~a[~aD" ESC n) ""))
(define (cursor-right n) (if (> n 0) (format "~a[~aC" ESC n) ""))

;; Returns a char (or #f on timeout) — used only for escape-sequence lookahead.
;; peek-bytes-evt becomes ready when a byte is available without consuming it;
;; we then read-char to consume it.
(define (try-read-char/ms ms)
  (define avail (sync/timeout (/ ms 1000.0)
                               (peek-bytes-evt 1 0 #f (current-input-port))))
  (and avail (not (equal? avail #"")) (read-char (current-input-port))))

;; Consume the rest of an escape sequence after ESC has been read.
;; Returns a symbol: 'up 'down 'left 'right 'escape 'unknown.
(define (read-escape-seq)
  (define c1 (try-read-char/ms 50))
  (cond
    [(not c1) 'escape]
    [(char=? c1 #\[)
     (case (try-read-char/ms 50)
       [(#\A) 'up]
       [(#\B) 'down]
       [(#\C) 'right]
       [(#\D) 'left]
       [else 'unknown])]
    [else 'unknown]))

;; Redraw the prompt line, optionally followed by autocomplete menu lines below.
;;
;; In stty-raw mode, "\n" is bare LF — it moves the cursor *down* but keeps
;; the same column. Every new line therefore requires CR+LF ("\r\n") to start
;; at column 0. The cursor-repositioning step uses the same CR+cursor-right
;; approach whether or not menu rows were drawn, so the final column is always
;; derived from a known origin (col 0) rather than from wherever the last write
;; left the cursor.
;;
;; Prompt prefix: "  › " normally (4 visible cols), "  dbg › " in debug mode (8 cols).
;; Both functions are called at redraw time so toggling /debug takes effect immediately.
(define (prompt-prefix-str)
  (if (debug?)
      (string-append "  " (style "dbg " DIM) (style GLYPH-USER (fg accent)) " ")
      (string-append "  " (style GLYPH-USER (fg accent)) " ")))

(define (prompt-prefix-cols)
  (if (debug?) 8 4))

(define (redraw-input! buf cur-pos [menu-lines '()])
  (define n-menu (length menu-lines))
  (define o (open-output-string))
  ;; Wipe: col-0 → erase to end of screen removes the old prompt + any old menu rows.
  (write-string RESET o)
  (write-string CR o)
  (write-string CLR-EOS o)
  ;; Draw the prompt line.
  (write-string (string-append (prompt-prefix-str) buf) o)
  ;; Draw menu rows below, each starting at col 0 (\r\n in raw mode).
  (when (pair? menu-lines)
    (write-string "\r\n" o)
    (write-string (string-join menu-lines "\r\n") o))
  ;; Return cursor to col 0 of the prompt line, then advance to cur-pos.
  ;; cursor-up (if needed) + CR is the only reliable path back to a known column.
  (when (> n-menu 0) (write-string (cursor-up n-menu) o))
  (write-string CR o)
  (write-string (cursor-right (+ (prompt-prefix-cols) cur-pos)) o)
  (display (get-output-string o))
  (flush-output))

;; Main raw-mode line editor. Returns: string | 'break | eof.
;;
;; Menu mode is active while buf starts with "/" and has no space yet (and was
;; not dismissed). In menu mode: Up/Down move the highlight, Tab/Enter complete
;; the buffer to "/<name> " (trailing space closes the menu), Esc dismisses.
;; History nav (Up/Down) is suppressed while the menu is open.
(define (read-line-raw history-list)
  (define hist     (list->vector history-list))
  (define hist-len (vector-length hist))
  (define hist-idx    (box -1))
  (define saved-input (box ""))
  (define buf         (box ""))
  (define pos         (box 0))
  (define result      (box eof))
  ;; Menu state
  (define menu-hi        (box 0))   ; highlighted row (clamped to visible range)
  (define menu-dismissed (box #f))  ; Esc suppresses until buf returns to ""

  ;; True when the autocomplete menu should be shown.
  (define (menu-active?)
    (and (not (unbox menu-dismissed))
         (let ([b (unbox buf)])
           (and (regexp-match? #rx"^/" b) (not (regexp-match? #rx" " b))))))

  ;; Filtered command list for the current buffer query.
  (define (get-matches)
    (if (menu-active?)
        (command-matches (substring (unbox buf) 1))
        '()))

  ;; Full redraw: prompt line + autocomplete menu (if active).
  (define (redraw!)
    (define items (if (menu-active?)
                      (command-matches (substring (unbox buf) 1))
                      '()))
    (define n (length items))
    ;; Clamp highlight within visible rows.
    (when (and (> n 0) (>= (unbox menu-hi) (min n MAX-MENU-ROWS)))
      (set-box! menu-hi (sub1 (min n MAX-MENU-ROWS))))
    (define menu-lines
      (cond
        [(not (menu-active?))  '()]
        [(= n 0) (list (string-append "    " (style "no commands match" DIM)))]
        [else    (render-command-menu items (unbox menu-hi))]))
    (redraw-input! (unbox buf) (unbox pos) menu-lines))

  ;; Complete buffer to /<name> + trailing space, reset menu.
  (define (do-complete! items)
    (define name (hash-ref (list-ref items (min (unbox menu-hi) (sub1 (length items)))) 'name ""))
    (define completed (string-append "/" name " "))
    (set-box! buf completed)
    (set-box! pos (string-length completed))
    (set-box! menu-hi 0)
    (redraw!))

  (stty-raw!)
  (redraw!)

  (dynamic-wind
    void
    (lambda ()
      (let loop ()
        (define c (read-char (current-input-port)))
        (when (not (eof-object? c))
          (define code (char->integer c))
          (cond
            ;; --- Enter: complete from menu, or submit ---
            [(or (= code 13) (= code 10))
             (define items (get-matches))
             (cond
               [(and (menu-active?) (pair? items))
                ;; Complete to /<name> ; second Enter submits.
                (do-complete! items)
                (loop)]
               [(and (menu-active?) (null? items))
                ;; No match — stay in editor.
                (loop)]
               [else
                ;; Submit: CR + CLR-EOS erases menu rows before returning.
                (display (string-append CR CLR-EOS RESET "\n")) (flush-output)
                (set-box! result (unbox buf))])]

            ;; --- Ctrl+C ---
            [(= code 3)
             (display (string-append CR CLR-EOS RESET "\n")) (flush-output)
             (set-box! result 'break)]

            ;; --- Ctrl+D: EOF only on empty buffer ---
            [(= code 4)
             (if (string=? (unbox buf) "")
                 (begin (display (string-append CR CLR-EOS RESET "\n")) (flush-output)
                        (set-box! result eof))
                 (loop))]

            ;; --- Backspace ---
            [(or (= code 127) (= code 8))
             (define p (unbox pos))
             (when (> p 0)
               (define b (unbox buf))
               (define new-buf (string-append (substring b 0 (sub1 p)) (substring b p)))
               (set-box! buf new-buf)
               (set-box! pos (sub1 p))
               (set-box! menu-hi 0)
               ;; Clear dismiss when buf empties — allows menu to reopen on next /.
               (when (string=? new-buf "") (set-box! menu-dismissed #f))
               (redraw!))
             (loop)]

            ;; --- Ctrl+A: move to start ---
            [(= code 1)
             (set-box! pos 0)
             (redraw!)
             (loop)]

            ;; --- Ctrl+E: move to end ---
            [(= code 5)
             (set-box! pos (string-length (unbox buf)))
             (redraw!)
             (loop)]

            ;; --- Tab: complete from menu ---
            [(= code 9)
             (define items (get-matches))
             (when (and (menu-active?) (pair? items))
               (do-complete! items))
             (loop)]

            ;; --- ESC: arrow keys, or bare Esc to dismiss menu ---
            [(= code 27)
             (case (read-escape-seq)
               [(up)
                (cond
                  [(menu-active?)
                   (define hi (unbox menu-hi))
                   (when (> hi 0) (set-box! menu-hi (sub1 hi)))
                   (redraw!)]
                  [else
                   (define idx (unbox hist-idx))
                   (cond
                     [(= idx -1)
                      (set-box! saved-input (unbox buf))
                      (when (> hist-len 0)
                        (define ni (sub1 hist-len))
                        (set-box! hist-idx ni)
                        (set-box! buf (vector-ref hist ni))
                        (set-box! pos (string-length (vector-ref hist ni))))]
                     [(> idx 0)
                      (define ni (sub1 idx))
                      (set-box! hist-idx ni)
                      (set-box! buf (vector-ref hist ni))
                      (set-box! pos (string-length (vector-ref hist ni)))])
                   (redraw!)])
                (loop)]
               [(down)
                (cond
                  [(menu-active?)
                   (define items (get-matches))
                   (define max-hi (sub1 (min (length items) MAX-MENU-ROWS)))
                   (when (< (unbox menu-hi) max-hi)
                     (set-box! menu-hi (add1 (unbox menu-hi))))
                   (redraw!)]
                  [else
                   (define idx (unbox hist-idx))
                   (cond
                     [(= idx -1) (void)]
                     [(= idx (sub1 hist-len))
                      (set-box! hist-idx -1)
                      (define s (unbox saved-input))
                      (set-box! buf s)
                      (set-box! pos (string-length s))]
                     [else
                      (define ni (add1 idx))
                      (set-box! hist-idx ni)
                      (set-box! buf (vector-ref hist ni))
                      (set-box! pos (string-length (vector-ref hist ni)))])
                   (redraw!)])
                (loop)]
               [(left)
                (define p (unbox pos))
                (when (> p 0)
                  (set-box! pos (sub1 p))
                  (display (cursor-left 1)) (flush-output))
                (loop)]
               [(right)
                (define p (unbox pos))
                (define b (unbox buf))
                (when (< p (string-length b))
                  (set-box! pos (add1 p))
                  (display (cursor-right 1)) (flush-output))
                (loop)]
               [else
                ;; Bare Esc: dismiss the menu without changing the buffer.
                (when (menu-active?)
                  (set-box! menu-dismissed #t)
                  (redraw!))
                (loop)])]

            ;; --- Printable character: insert at cursor ---
            [(>= code 32)
             (define b (unbox buf))
             (define p (unbox pos))
             (set-box! buf (string-append (substring b 0 p) (string c) (substring b p)))
             (set-box! pos (add1 p))
             (set-box! menu-hi 0)
             (redraw!)
             (loop)]

            ;; Unknown control character — ignore.
            [else (loop)]))))
    (lambda () (stty-sane!)))

  (unbox result))

;; ===== MAIN =====

(define (read-prompt)
  (read-line-raw (unbox prompt-history)))

(define (main)
  (break-enabled #t)
  (load-history!)
  (load-commands!)
  (print-banner)
  (let loop ()
    (define line (read-prompt))
    (cond
      [(eof-object? line) (print-exit)]
      [(eq? line 'break) (loop)]
      [(string=? (string-trim line) "") (loop)]
      [else
       ;; Reclaim the raw-mode prompt line as the live region's top-left.
       (display (string-append (cursor-up 1) CR CLR-LINE))
       (flush-output)
       (define trimmed (string-trim line))
       (cond
         [(string-prefix? trimmed "/")
          (save-prompt! trimmed)
          (unless (eq? (dispatch-slash trimmed) 'exit)
            (loop))]
         [else
          (save-prompt! trimmed)
          (run-turn trimmed)
          (loop)])])))

;; Global cleanup runs whatever the exit path: show cursor, reset SGR, re-enable
;; wrap. The only intended exits are Ctrl+D and /exit, both via main returning.
(module+ main
  (dynamic-wind
   void
   main
   (lambda () (display (string-append SHOW RESET WRAP-ON)) (flush-output))))
