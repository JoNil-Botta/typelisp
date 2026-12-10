;; format_tokens.tl - Comment-preserving tokens for the formatter.
;;
;; This lexer is separate from lex.tl because a formatter must keep source
;; spelling and comments. Whitespace is skipped; comments are retained
;; as trivia tokens so later layout rules can place them deliberately.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import lex as lexer)
(import source_text_core as source_text)

(defenum FormatToken
  (LParen)
  (RParen)
  (LBracket)
  (RBracket)
  (Colon)
  (Quote)
  (Backtick)
  (Dot)
  (Comma)
  (CommaAt)
  (Int String)
  (Symbol String)
  (String String)
  (Char String)
  (Comment String)
  (End))

(defstruct FormatSourceSpan
  (start-line i64)
  (start-col i64)
  (end-line i64)
  (end-col i64))

(defstruct FormatSourceError
  (message String)
  (span FormatSourceSpan))

(defstruct FormatTokenStream
  (source String)
  (tokens (__tl_dyn-array FormatToken))
  (starts (__tl_dyn-array i64))
  (count i64))

(defstruct FormatPosition
  (line i64)
  (col i64))

(defenum ResultFormatTokenStream
  (:must-use)
  (Ok FormatTokenStream)
  (Err FormatSourceError))

(define (fmt-tag-lparen)
  (:cold) : i64
  1)

(define (fmt-tag-rparen)
  (:cold) : i64
  2)

(define (fmt-tag-lbracket)
  (:cold) : i64
  3)

(define (fmt-tag-rbracket)
  (:cold) : i64
  4)

(define (fmt-tag-colon)
  (:cold) : i64
  5)

(define (fmt-tag-quote)
  (:cold) : i64
  6)

(define (fmt-tag-backtick)
  (:cold) : i64
  7)

(define (fmt-tag-dot)
  (:cold) : i64
  8)

(define (fmt-tag-comma)
  (:cold) : i64
  9)

(define (fmt-tag-comma-at)
  (:cold) : i64
  10)

(define (fmt-tag-int)
  (:cold) : i64
  11)

(define (fmt-tag-symbol)
  (:cold) : i64
  12)

(define (fmt-tag-string)
  (:cold) : i64
  13)

(define (fmt-tag-char)
  (:cold) : i64
  14)

(define (fmt-tag-comment)
  (:cold) : i64
  15)

(define (fmt-tag-end)
  (:cold) : i64
  16)

(define (format-token-tag [tok : FormatToken])
  (:cold) : i64
  (match tok
    [(LParen) (fmt-tag-lparen)]
    [(RParen) (fmt-tag-rparen)]
    [(LBracket) (fmt-tag-lbracket)]
    [(RBracket) (fmt-tag-rbracket)]
    [(Colon) (fmt-tag-colon)]
    [(Quote) (fmt-tag-quote)]
    [(Backtick) (fmt-tag-backtick)]
    [(Dot) (fmt-tag-dot)]
    [(Comma) (fmt-tag-comma)]
    [(CommaAt) (fmt-tag-comma-at)]
    [(Int _) (fmt-tag-int)]
    [(Symbol _) (fmt-tag-symbol)]
    [(String _) (fmt-tag-string)]
    [(Char _) (fmt-tag-char)]
    [(Comment _) (fmt-tag-comment)]
    [(End) (fmt-tag-end)]))

(define (format-token-text [tok : FormatToken])
  (:cold) : String
  (match tok
    [(or (Int text) (Symbol text) (String text) (Char text) (Comment text))
      text]
    [_ (format-token-fixed-text (& tok))]))

(define (format-token-fixed-text [tok : (& FormatToken)])
  (:cold) : String
  (match tok
    [(LParen) "("]
    [(RParen) ")"]
    [(LBracket) "["]
    [(RBracket) "]"]
    [(Colon) ":"]
    [(Quote) "'"]
    [(Backtick) "`"]
    [(Dot) "."]
    [(Comma) ","]
    [(CommaAt) ",@"]
    [_ ""]))

(define (format-token-at [stream : (& stream FormatTokenStream)] [idx : i64])
  (:cold) : FormatToken
  (owned_view.compiler-owned-element-view stream.tokens idx))

(define (format-token-start [stream : (& stream FormatTokenStream)] [idx : i64])
  (:cold) : i64
  (array-ref stream.starts idx))

;; Inspect only the whitespace before the semicolon. Looking up source line
;; numbers from the beginning for every comment would be quadratic.
(define (format-comment-trailing? [stream : (& FormatTokenStream)] [idx : i64])
  (:cold) : bool
  (let
    [pos : i64 (format-token-start stream idx)]
    [n : i64 (string.string-length stream.source)]
    (while (> pos 0)
      (-= pos 1)
      (when
        (source_text.source-text-line-break-end? stream.source pos n)
        (return false))
      (unless
        (lexer.is-space (string.string-ref stream.source pos))
        (return true)))
    false))

(define (format-token-count [stream : (& stream FormatTokenStream)])
  (:cold) : i64
  stream.count)

(define (format-source-error-span [err : (& FormatSourceError)])
  (:cold) : FormatSourceSpan
  (FormatSourceSpan
    err.span.start-line
    err.span.start-col
    err.span.end-line
    err.span.end-col))

(define (fmt-source-position-at [src : (& src str)] [target : i64])
  (:cold) : FormatPosition
  (let
    [at : source_text.SourceTextLineCol
      (source_text.source-text-line-col-at-offset src target false)]
    (FormatPosition at.line at.col)))

(define (fmt-point-span [pos : FormatPosition])
  (:cold) : FormatSourceSpan
  (FormatSourceSpan pos.line pos.col pos.line pos.col))

(define (fmt-source-error-at [src : (& src str)] [idx : i64] [message : String])
  (:cold) : FormatSourceError
  (FormatSourceError message (fmt-point-span (fmt-source-position-at src idx))))

(define (format-token-span [stream : (& stream FormatTokenStream)] [idx : i64])
  (:cold) : FormatSourceSpan
  (fmt-point-span
    (fmt-source-position-at stream.source (format-token-start stream idx))))

;; Caller must prove `idx` is within the original source string bounds.
(defmacro (fmt-source-byte-bounds-proven [data : Expr] [idx : Expr]) : char
  `(cast
    (unsafe
      (ptr-read (ptr-offset ,data ,idx)))
    : char))

;; Byte classes from the lexer's table, as inline loads so the per-byte scans
;; make no call. A symbol byte is the lexer's ordinary class: the formatter
;; keeps `:` as its own token.
(defmacro (fmt-byte-class? [c : Expr] [class : i64]) : bool
  `(= (array-ref lexer.symbol-byte-table (cast ,c : i64)) (cast ,class : u8)))

;; A lexer diagnostic, as the formatter names it.
(define (fmt-lexer-error [src : (& src str)] [idx : i64] [message : String])
  (:cold) : FormatSourceError
  (fmt-source-error-at src idx (str_cat.str-cat "format " message)))

(define (fmt-starts-ellipsis [data : (Ptr u8)] [i : i64] [n : i64])
  (:cold) : bool
  (and
    (< (+ i 2) n)
    (= (fmt-source-byte-bounds-proven data i) '.')
    (= (fmt-source-byte-bounds-proven data (+ i 1)) '.')
    (= (fmt-source-byte-bounds-proven data (+ i 2)) '.')))

(define (fmt-scan-symbol-end [data : (Ptr u8)] [start : i64] [n : i64])
  (:cold) : i64
  (let
    [j : i64 start]
    (while (and
      (< j n)
      (fmt-byte-class? (fmt-source-byte-bounds-proven data j) 1))
      (+= j 1))
    j))

;; Copy `count` token slots into a freshly sized array. The lexer sizes its
;; token buffers to an estimate of the token count and grows them by doubling
;; rather than pre-allocating one slot per source byte (most bytes are inside
;; multi-character tokens or whitespace, so byte-sized arrays would be several
;; times larger than needed and pay that cost in zero-init on every file).
(define (fmt-grow-token-array
  [old : (__tl_dyn-array FormatToken)]
  [count : i64]
  [newcap : i64])
  (:cold) : (__tl_dyn-array FormatToken)
  (let
    [bigger : (__tl_dyn-array FormatToken) (__tl_make-array FormatToken newcap)]
    (for [j (iterator.range 0 count)]
      (set! (array-ref bigger j) (owned_view.compiler-owned-element-view old j)))
    bigger))

(define (fmt-grow-i64-array
  [old : (__tl_dyn-array i64)]
  [count : i64]
  [newcap : i64])
  (:cold) : (__tl_dyn-array i64)
  (let
    [bigger : (__tl_dyn-array i64) (__tl_make-array i64 newcap)]
    (for [j (iterator.range 0 count)]
      (set! (array-ref bigger j) (array-ref old j)))
    bigger))

;; Token-buffer capacity estimate for a `n`-byte source: roughly one token per
;; three bytes, with slack for short inputs and the trailing `FormatToken.End`.
(define (fmt-token-capacity-estimate [n : i64])
  (:cold) : i64
  (+ (/ n 3) 16))

(define (fmt-recovery-token-delimiter? [c : char])
  (:cold) : bool
  (or
    (fmt-byte-class? c 3)
    (= c '(')
    (= c ')')
    (= c '[')
    (= c ']')
    (= c ';')
    (= c '"')
    (= c '\'')
    (= c '`')
    (= c ',')))

(define (fmt-scan-recovery-token-end [data : (Ptr u8)] [start : i64] [n : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    (while (and
      (< i n)
      (not
        (fmt-recovery-token-delimiter? (fmt-source-byte-bounds-proven data i))))
      (+= i 1))
    (if (> i start)
      i
      (+ start 1))))

;; The recovering mode is used by editor tooling on incomplete buffers. It
;; retains every proven token before an error, treats an unterminated string as
;; a string through EOF, and advances past other malformed source without
;; guessing an identifier. The formatter keeps the strict result surface.
(define (format-lex-mode-result [src : String] [recover : bool])
  (:cold) : ResultFormatTokenStream
  (let
    [n : i64 (string.string-length src)]
    [data : (Ptr u8)
      (unsafe
        (string-data (& src)))]
    [cap : i64 (fmt-token-capacity-estimate n)]
    [tokens : (__tl_dyn-array FormatToken) (__tl_make-array FormatToken cap)]
    [starts : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
    [i : i64 0]
    [count : i64 0]
    (while (< i n)
      ;; Each iteration emits at most one token; keep one free slot.
      (if (>= count cap)
        (let
          [newcap : i64 (* cap 2)]
          (set! tokens (fmt-grow-token-array tokens count newcap))
          (set! starts (fmt-grow-i64-array starts count newcap))
          (set! cap newcap))
        unit)
      (let
        [start : i64 i]
        [c : char (fmt-source-byte-bounds-proven data i)]
        [token : FormatToken
          (cond
            [(fmt-byte-class? c 3) (End)]
            [(= c ';')
              (set! i (lexer.scan-comment-end src start n))
              (Comment (string.substring src start (- i start)))]
            [(= c '(') (LParen)]
            [(= c ')') (RParen)]
            [(= c '[') (LBracket)]
            [(= c ']') (RBracket)]
            [(= c ':') (Colon)]
            [(= c '\'')
              (match (lexer.apostrophe-char-literal-result src start n)
                [(No) (Quote)]
                [(Ok _ end)
                  (set! i end)
                  (Char (string.substring src start (- end start)))]
                [(Err message position)
                  (unless
                    recover
                    (return (Err (fmt-lexer-error src position message))))
                  (Quote)])]
            [(= c '`') (Backtick)]
            [(fmt-starts-ellipsis data start n)
              (+= i 3)
              (Symbol "...")]
            [(= c '.') (Dot)]
            [(= c ',')
              (if (and
                (< (+ start 1) n)
                (= (fmt-source-byte-bounds-proven data (+ start 1)) '@'))
                (begin
                  (+= i 2)
                  (CommaAt))
                (Comma))]
            [(= c '"')
              (set!
                i
                (match (lexer.scan-str-end-result src (+ start 1) n)
                  [(Ok close)
                    (match (lexer.string-literal-result src (+ start 1) close)
                      [(Ok _) unit]
                      [(Err message position)
                        (unless
                          recover
                          (return
                            (Err (fmt-source-error-at src position message))))])
                    (+ close 1)]
                  [(Err _)
                    (unless
                      recover
                      (return
                        (Err
                          (fmt-source-error-at
                            src
                            start
                            "format lexer: unterminated string literal"))))
                    n]))
              (String (string.substring src start (- i start)))]
            ;; Most tokens are symbols that cannot begin a number.
            [(=
              (array-ref lexer.fast-symbol-start-table (cast c : i64))
              (cast 1 : u8))
              (set! i (fmt-scan-symbol-end data start n))
              (Symbol (string.substring src start (- i start)))]
            [(or (lexer.is-digit c) (lexer.negative-number-start? src start n))
              (set!
                i
                (match (lexer.scan-number-end-result src start n)
                  [(Ok end) end]
                  [(Err message)
                    (unless
                      recover
                      (return (Err (fmt-lexer-error src start message))))
                    (fmt-scan-recovery-token-end data start n)]))
              (Int (string.substring src start (- i start)))]
            [(fmt-byte-class? c 1)
              (set! i (fmt-scan-symbol-end data start n))
              (Symbol (string.substring src start (- i start)))]
            [else
              (unless
                recover
                (return
                  (Err
                    (fmt-source-error-at
                      src
                      start
                      "format lexer: unexpected character"))))
              (End)])]
        (when (= i start) (+= i 1))
        (unless
          (match (& token)
            [(End) true]
            [_ false])
          (set! (array-ref tokens count) token)
          (set! (array-ref starts count) start)
          (+= count 1))))
    (if (>= count cap)
      (let
        [newcap : i64 (* cap 2)]
        (set! tokens (fmt-grow-token-array tokens count newcap))
        (set! starts (fmt-grow-i64-array starts count newcap))
        (set! cap newcap))
      unit)
    (set! (array-ref tokens count) (End))
    (set! (array-ref starts count) n)
    (Ok (FormatTokenStream src tokens starts (+ count 1)))))

(define (format-lex-result [src : String])
  (:cold) : ResultFormatTokenStream
  (format-lex-mode-result src false))

(define (format-lex-recover [src : String])
  (:cold) : FormatTokenStream
  (match (format-lex-mode-result (string.copy (& src)) true)
    [(Ok stream) stream]
    ;; Recovering mode consumes every error path above. Keep this arm total so
    ;; callers do not need a second fallback grammar if that invariant changes.
    [(Err _)
      (FormatTokenStream
        src
        (__tl_make-array FormatToken 0)
        (__tl_make-array i64 0)
        0)]))