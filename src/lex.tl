;; lex.tl - The TypeLisp-syntax (s-expression) lexer as a `main`-less,
;; importable module.
;;
;; `spanned-result` scans source text into `token.SpannedToken` records, each
;; with the line and column of its first character; the reader (`read.tl`)
;; consumes them. `result` and `lex` copy the same token stream without
;; positions for the token-level tests; no compiler path reads it. The token
;; model (`token.Token`, its accessors and tag constants) stays behind the
;; `token.` qualifier.
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)

(module lex)

(import compiler_intern as ci)
(import compiler_builtin_ids as cbi)
(import stdlib.arena)
(import stdlib.io)
(import token)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.result)
(import source_text_core as source_text)
(import (result.result i64 String) as result_lex_i64)

(defmacro (global-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defmacro (array-shared-view [items : Expr] [index : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-offset (__tl_array-data ,items) ,index))))

(defenum ResultTokens
  (:must-use)
  (Ok (__tl_dyn-array token.Token))
  (Err String))

(defenum ResultSpannedTokens
  (:must-use)
  (Ok (__tl_dyn-array token.SpannedToken))
  (Err token.SourceError))

(defenum ResultLexIntoSpanned
  (:must-use)
  (Ok i64)
  (Err token.SourceError))

(defenum ResultLexChar
  (:must-use)
  (Ok char)
  (Err String))

(defenum ResultMaybeLexCharLiteral
  (:must-use)
  (No)
  (Ok char i64)
  ;; The message and the byte it points at; the lexer reports the literal's
  ;; start, the formatter the byte itself.
  (Err String i64))

(defenum ResultStringLiteral
  (:must-use)
  (Ok String)
  (Err String i64))

;; Dynamic capability used by standalone lexing and explicit compile jobs.
(defenum LexerInternOwner
  (:lifetimes intern-state)
  (Active)
  (State (& intern-state ci.InternCompatState)))

(define (ok? [message : (& message str)]) : bool
  (string.eq message ""))

;; `c` is a decimal digit char.
(define (is-digit [c : char]) : bool
  (and (>= c '0') (<= c '9')))

(define (is-hex-digit [c : char]) : bool
  (or (is-digit c) (and (>= c 'a') (<= c 'f')) (and (>= c 'A') (<= c 'F'))))

(define (is-binary-digit [c : char]) : bool
  (or (= c '0') (= c '1')))

(define (hex-digit-value [c : char]) : i64
  (let
    [code : i64 (cast c : i64)]
    (cond
      [(and (>= code 48) (<= code 57)) (- code 48)]
      [(and (>= code 97) (<= code 102)) (+ 10 (- code 97))]
      [(and (>= code 65) (<= code 70)) (+ 10 (- code 65))]
      [else 0])))

;; `c` may appear in a symbol: a letter, a digit, or a symbol-punctuation char.
;; A symbol run is the maximal span of these starting at a non-digit symbol char.
(define (is-symbol-char [c : char]) : bool
  (let
    [code : i64 (bit-and (cast c : i64) 255)]
    [folded : i64 (bit-or code 32)]
    (cond
      [(and (>= folded 97) (<= folded 122)) true]
      [(and (>= code 48) (<= code 57)) true]
      [(and (>= code 42) (<= code 63)) (and (!= code 44) (!= code 59))]
      [else (or (= code 33) (and (>= code 37) (<= code 38)) (= code 95))])))

;; Use the same byte membership in the lexer entry and the symbol-run scan.
;; Class codes: 0 = none of these, 1 = ordinary symbol char, 2 = ':',
;; 3 = whitespace (the formatter's per-byte test).
(define (make-symbol-byte-table) : (Array u8 256)
  (let
    [classes : (Array u8 256) (make-array u8 256)]
    (for [byte (iterator.range 0 256)]
      (let
        [c : char (cast byte : char)]
        (cond
          [(is-symbol-char c)
            (set!
              (array-ref classes byte)
              (if (= c ':')
                (cast 2 : u8)
                (cast 1 : u8)))]
          [(is-space c) (set! (array-ref classes byte) (cast 3 : u8))]
          [else unit])))
    classes))

(define symbol-byte-table : (Array u8 256)
  (make-symbol-byte-table))

;; Fast start-of-symbol table: 1 for symbol characters that unconditionally
;; begin a symbol token (excludes digits 0..9, '-', and ':').
(define (make-fast-symbol-start-table) : (Array u8 256)
  (let
    [classes : (Array u8 256) (make-array u8 256)]
    (for [byte (iterator.range 0 256)]
      (let
        [c : char (cast byte : char)]
        (when
          (and
            (is-symbol-char c)
            (not (is-digit c))
            (not (= c '-'))
            (not (= c ':')))
          (set! (array-ref classes byte) (cast 1 : u8)))))
    classes))

(define fast-symbol-start-table : (Array u8 256)
  (make-fast-symbol-start-table))

(define (lexer-intern-source-slice-id
  [owner : (LexerInternOwner intern-state)]
  [src : (& src str)]
  [start : i64]
  [len : i64]) : ci.InternId
  (match owner
    [(Active) (ci.intern-source-slice-id src start len)]
    [(State state)
      (ci.intern-compat-state-source-slice-id-ready-ref state src start len)]))

(cfg
  compile-profile
  (define (lexer-intern-profile-note-source-bytes
    [owner : (LexerInternOwner intern-state)]
    [len : i64]) : unit
    (match owner
      [(Active) (ci.intern-profile-note-active-source-bytes len)]
      [(State state)
        (ci.intern-profile-note-source-bytes
          (ci.intern-compat-state-profile-metrics-address-ref state)
          len)])))

;; The lexer is also used by standalone tools that do not initialize the
;; compiler builtin-ID catalog. Keep the direct builtin fast path when it is
;; available, but derive the lone-colon identity from source otherwise.
(define (colon-intern-id
  [owner : (LexerInternOwner intern-state)]
  [src : (& src str)]
  [start : i64]) : ci.InternId
  (match owner
    [(Active)
      (if (ci.intern-renderable-id? cbi.compiler-builtin-id-fix-colon)
        (ci.intern-id-from-renderable cbi.compiler-builtin-id-fix-colon)
        (ci.intern-source-slice-id src start 1))]
    [(State _) (lexer-intern-source-slice-id owner src start 1)]))

;; `c` is ASCII whitespace.
(define (is-space [c : char]) : bool
  (or (= c ' ') (= c '\t') (= c '\n') (= c '\r')))

;; Return the end index (exclusive) of the digit run that starts at `start` in
;; `src`. `n` is the source length. The bounds check is a separate `if`, though
;; `and` would also guard it: `and`/`or` short-circuit (SPEC §5).
(define (scan-int-end [src : (& src str)] [start : i64] [n : i64]) : i64
  (let
    [j : i64 start]
    [keep : bool true]
    (while keep
      (if (< j n)
        (if (is-digit (string.string-ref src j))
          (+= j 1)
          (set! keep false))
        (set! keep false)))
    j))

(define (scan-based-int-end
  [src : (& src str)]
  [start : i64]
  [n : i64]
  [base : i64]) : i64
  (let
    [j : i64 start]
    [keep : bool true]
    (while keep
      (if (< j n)
        (let
          [c : char (string.string-ref src j)]
          (if (if (= base 16)
            (is-hex-digit c)
            (is-binary-digit c))
            (+= j 1)
            (set! keep false)))
        (set! keep false)))
    j))

(define (float-tail? [src : (& src str)] [int-end : i64] [n : i64]) : bool
  (if (< (+ int-end 1) n)
    (if (= (string.string-ref src int-end) '.')
      (is-digit (string.string-ref src (+ int-end 1)))
      false)
    false))

(define (scan-number-end [src : (& src str)] [start : i64] [n : i64]) : i64
  (let
    [digits-start : i64 (number-digits-start src start)]
    [int-end : i64 (scan-int-end src digits-start n)]
    [j : i64 int-end]
    ;; A decimal fraction is accepted only when the dot is followed by at
    ;; least one digit.  The exponent is scanned after the complete
    ;; mantissa, so both integer and fraction forms share the same path.
    (if (float-tail? src int-end n)
      (set! j (scan-int-end src (+ int-end 1) n))
      unit)
    (if (< j n)
      (if (or
        (= (string.string-ref src j) 'e')
        (= (string.string-ref src j) 'E'))
        (let
          [mark : i64 j]
          [exp-digits : i64 (+ j 1)]
          (if (< exp-digits n)
            (if (or
              (= (string.string-ref src exp-digits) '+')
              (= (string.string-ref src exp-digits) '-'))
              (+= exp-digits 1)
              unit)
            unit)
          ;; Leave an exponent marker with no digits unconsumed.  The
          ;; result-producing wrapper below diagnoses it at the token start.
          (if (< exp-digits n)
            (if (is-digit (string.string-ref src exp-digits))
              (set! j (scan-int-end src exp-digits n))
              (set! j mark))
            (set! j mark)))
        unit)
      unit)
    j))

(define (number-digits-start [src : (& src str)] [start : i64]) : i64
  (if (= (string.string-ref src start) '-')
    (+ start 1)
    start))

(define (number-prefixed? [src : (& src str)] [start : i64] [n : i64]) : bool
  (let
    [digits-start : i64 (number-digits-start src start)]
    (if (< (+ digits-start 1) n)
      (if (= (string.string-ref src digits-start) '0')
        (let
          [prefix : char (string.string-ref src (+ digits-start 1))]
          (or (= prefix 'x') (= prefix 'X') (= prefix 'b') (= prefix 'B')))
        false)
      false)))

(define (number-prefix-base [src : (& src str)] [start : i64]) : i64
  (let
    [prefix : char
      (string.string-ref src (+ (number-digits-start src start) 1))]
    (if (or (= prefix 'x') (= prefix 'X'))
      16
      2)))

(define (scan-prefixed-int-end-result
  [src : (& src str)]
  [start : i64]
  [n : i64]) : result_lex_i64.Result
  (let
    [digits-start : i64 (number-digits-start src start)]
    [base : i64 (number-prefix-base src start)]
    [value-start : i64 (+ digits-start 2)]
    [end : i64 (scan-based-int-end src value-start n base)]
    (if (= end value-start)
      (Err "lexer: malformed integer literal")
      (if (if (< end n)
        (is-symbol-char (string.string-ref src end))
        false)
        (Err "lexer: malformed integer literal")
        (Ok end)))))

(define (scan-number-end-result [src : (& src str)] [start : i64] [n : i64]) : result_lex_i64.Result
  (if (number-prefixed? src start n)
    (scan-prefixed-int-end-result src start n)
    (let
      [end : i64 (scan-number-end src start n)]
      ;; Decimal exponent markers are part of a number only when followed by
      ;; an optional sign and at least one digit.  Once a decimal token is
      ;; complete, a symbol byte cannot begin a second token: rejecting that
      ;; fusion keeps malformed literals recoverable and source-located.
      [malformed : bool
        (or
          (if (< end n)
            (or
              (= (string.string-ref src end) 'e')
              (= (string.string-ref src end) 'E'))
            false)
          (if (< end n)
            (is-symbol-char (string.string-ref src end))
            false))]
      (if malformed
        (Err
          (str_cat.str-cat
            (string.substring "lexer: malformed integer literal" 0 17)
            "number"
            (string.substring "lexer: malformed integer literal" 24 8)))
        (Ok end)))))

(define (parse-based-int
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [base : i64]) : i64
  (let
    [value : i64 0]
    (for [j (iterator.range start end)]
      (set!
        value
        (+ (* value base) (hex-digit-value (string.string-ref src j)))))
    value))

(define (parse-prefixed-int [src : (& src str)] [start : i64] [end : i64]) : i64
  (let
    [digits-start : i64 (number-digits-start src start)]
    [sign : i64
      (if (= (string.string-ref src start) '-')
        -1
        1)]
    [base : i64 (number-prefix-base src start)]
    [value : i64 (parse-based-int src (+ digits-start 2) end base)]
    (* sign value)))

(define (number-int-value
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [n : i64]) : i64
  (if (number-prefixed? src start n)
    (parse-prefixed-int src start end)
    (string.>int (string.substring src start (- end start)))))

(define (number-decimal-zero-digits?
  [src : (& src str)]
  [start : i64]
  [end : i64]) : bool
  (let
    [i : i64 start]
    [zero? : bool true]
    (while (and zero? (< i end))
      (if (= (string.string-ref src i) '0')
        unit
        (set! zero? false))
      (+= i 1))
    zero?))

(define (number-int-text-needed?
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [n : i64]) : bool
  (if (number-prefixed? src start n)
    true
    (let
      [digits-start : i64 (number-digits-start src start)]
      [digit-count : i64 (- end digits-start)]
      (if (> digit-count 18)
        true
        (if (= (string.string-ref src start) '-')
          (number-decimal-zero-digits? src digits-start end)
          false)))))

(define (number-int-source-text
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [n : i64]) : String
  (if (number-int-text-needed? src start end n)
    (string.substring src start (- end start))
    ""))

(define (number-float? [src : (& src str)] [start : i64] [end : i64] [n : i64]) : bool
  (if (number-prefixed? src start n)
    false
    (let
      [i : i64 (number-digits-start src start)]
      [found : bool false]
      (while (and (< i end) (not found))
        (let
          [c : char (string.string-ref src i)]
          (if (or (= c '.') (= c 'e') (= c 'E'))
            (set! found true)
            unit)
          (+= i 1)))
      found)))

(define (negative-number-start? [src : (& src str)] [start : i64] [n : i64]) : bool
  (if (= (string.string-ref src start) '-')
    (if (< (+ start 1) n)
      (is-digit (string.string-ref src (+ start 1)))
      false)
    false))

(define (symbol-slice-eq?
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [value : String]) : bool
  (let
    [len : i64 (- end start)]
    (if (= len (string.string-length value))
      (string.eq (string.substring src start len) value)
      false)))

;; The checked source range bounds every read, and each byte indexes the table
;; directly. Interior ':' still ends a symbol unless its prefix is "pkg".
(define (scan-symbol-end [src : (& src str)] [start : i64] [n : i64]) : i64
  (when (>= start n) (return start))
  (string.substring-bounds-check src start (- n start))
  (scan-symbol-end-in-bounds src start n))

;; `scan-symbol-end` for a range its caller already bounds: `0 <= start < n`
;; and `n` at most the length of `src`, as in the lexer's main loop.
(define (scan-symbol-end-in-bounds [src : (& src str)] [start : i64] [n : i64]) : i64
  (unsafe
    (let
      [bytes : (Ptr u8) (string-data src)]
      [classes : (Ptr u8)
        (ptr-cast (__tl_array-data symbol-byte-table) : (Ptr u8))]
      [end : i64 start]
      (while (< end n)
        (let
          [code : u8 (ptr-read (ptr-offset bytes end))]
          [cls : u8 (ptr-read (ptr-offset classes (cast code : i64)))]
          (unless
            (= cls (cast 1 : u8))
            (unless
              (and
                (= cls (cast 2 : u8))
                (or (= end start) (symbol-slice-eq? src start end "pkg")))
              (return end))))
        (+= end 1))
      end)))

;; A `:` starts a colon-prefixed metadata/keyword symbol only when it is the
;; first token in a list, such as `(:symbol ...)` or `(:link ...)`, or the
;; first token of the source; `list-head?` says so from the tokens already
;; lexed, so a comment between the `(` and the `:` changes nothing. In
;; annotation positions (`x:i64`, `x :i64`, `) :unit`) it remains a standalone
;; `:` delimiter.
(define (colon-token-end
  [src : (& src str)]
  [start : i64]
  [n : i64]
  [list-head? : bool]) : i64
  (let
    [end : i64 (scan-symbol-end src start n)]
    (if (or list-head? (symbol-slice-eq? src start end ":as"))
      end
      (+ start 1))))

;; Return the index of the closing `"` of a string literal whose inner text
;; starts at `start` (i.e. just AFTER the opening quote). `n` is the source
;; length. Scans forward until an unescaped `"` is found and returns its index.
;; Running off the end returns a recoverable lexer error. A backslash escapes the
;; following byte, so `\"` stays inside the string and a trailing backslash is an
;; unterminated string escape. Same bounds-check discipline as the other
;; scanners.
(define (scan-str-end-result [src : (& src str)] [start : i64] [n : i64]) : result_lex_i64.Result
  (let
    [j : i64 start]
    [keep : bool true]
    [message : String ""]
    (while keep
      (if (< j n)
        (let
          [c : char (string.string-ref src j)]
          (if (= c '"')
            (set! keep false)
            (if (= c '\\')
              (if (< (+ j 1) n)
                (+= j 2)
                (begin
                  (set! message "lexer: unterminated string escape")
                  (set! keep false)))
              (+= j 1))))
        (begin
          (set! message "lexer: unterminated string literal")
          (set! keep false))))
    (if (ok? message)
      (Ok j)
      (Err message))))

(define (unescape-string-literal [src : (& src str)] [start : i64] [end : i64]) : String
  (let
    [length : i64 (- end start)]
    (string.substring-bounds-check src start length)
    (unsafe
      (let
        [data : (Ptr u8) (ptr-offset (string-data src) start)]
        [escape : i64
          (string.string-runtime-index-of-byte data length (cast '\\' : u8))]
        (if (< escape 0)
          (string.substring-copy-checked src start length)
          (let
            [out : (MutPtr u8) (string.string-runtime-alloc length)]
            [read-at : i64 escape]
            [write-at : i64 escape]
            (string.str-copy-bytes-into data out 0 escape)
            (while (< read-at length)
              (let
                [byte : u8 (ptr-read (ptr-offset data read-at))]
                (when
                  (and (= byte (cast '\\' : u8)) (< (+ read-at 1) length))
                  (+= read-at 1)
                  (set! byte (ptr-read (ptr-offset data read-at)))
                  (set!
                    byte
                    (cond
                      [(= byte (cast 'n' : u8)) (cast '\n' : u8)]
                      [(= byte (cast 't' : u8)) (cast '\t' : u8)]
                      [(= byte (cast 'r' : u8)) (cast '\r' : u8)]
                      [else byte])))
                (ptr-write! (ptr-offset out write-at) byte)
                (+= read-at 1)
                (+= write-at 1)))
            (string-from-bytes (ptr-cast out : (Ptr u8)) write-at)))))))

;; Every current escape contributes exactly one byte. Translate a decoded
;; byte offset back through those escapes only on the diagnostic path.
(define (string-literal-source-offset
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [offset : i64]) : i64
  (let
    [position : i64 start]
    [decoded : i64 0]
    (while (and (< position end) (< decoded offset))
      (set!
        position
        (+
          position
          (if (= (string.string-ref src position) '\\')
            2
            1)))
      (set! decoded (+ decoded 1)))
    (if (< position end)
      (+
        position
        (if (= (string.string-ref src position) '\\')
          1
          0))
      end)))

;; Both the compiler lexer and strict formatter validate the completed value,
;; so escaped bytes cannot bypass the shared scalar decoder.
(define (string-literal-result [src : (& src str)] [start : i64] [end : i64]) : ResultStringLiteral
  (let
    [text : String (unescape-string-literal src start end)]
    (match (utf8.validate (& text))
      [(Valid) (Ok text)]
      [(Invalid error)
        (Err
          (str_cat.str-cat
            "lexer: invalid UTF-8 string literal at byte "
            (string.int->string error.failure-offset)
            " ("
            (utf8.error-kind-name error.kind)
            ")")
          (string-literal-source-offset src start end error.failure-offset))])))

;; Index of the first `byte` in `src[start, end)`, relative to `start`, or -1.
;; Same bounds-check discipline as the other scanners.
(define (scan-byte-offset
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [byte : u8]) : i64
  (if (>= start end)
    -1
    (let
      [length : i64 (- end start)]
      (string.substring-bounds-check src start length)
      (unsafe
        (string.string-runtime-index-of-byte
          (ptr-offset (string-data src) start)
          length
          byte)))))

;; Return the index of the end-of-line that ends a `;` line comment whose body
;; starts at `start`. `n` is the source length. Scans forward until a newline
;; or the end of the source, returning that index (the newline is
;; left for the main loop's whitespace skip to consume).
(define (scan-comment-end [src : (& src str)] [start : i64] [n : i64]) : i64
  (let
    [offset : i64 (scan-byte-offset src start n (cast '\n' : u8))]
    (if (< offset 0)
      n
      (+ start offset))))

;; An editor's UTF-8 byte order mark (EF BB BF) at the start of a file is
;; invisible in the rendered line, so name it instead of the bare byte.
(define (unexpected-character-message [src : (& src str)] [i : i64] [n : i64]) : String
  (if (and
    (= i 0)
    (>= n 3)
    (= (bit-and (cast (string.string-ref src 0) : i64) 255) 239)
    (= (bit-and (cast (string.string-ref src 1) : i64) 255) 187)
    (= (bit-and (cast (string.string-ref src 2) : i64) 255) 191))
    "lexer: UTF-8 byte order mark is not allowed; save the file without it"
    "lexer: unexpected character"))

;; Return an empty string when a character literal has a closing `'` at `idx`,
;; otherwise return the recoverable lexer diagnostic.
(define (char-close-error [src : (& src str)] [idx : i64] [n : i64]) : String
  (if (< idx n)
    (if (= (string.string-ref src idx) '\'')
      ""
      "lexer: expected ' after character")
    "lexer: unterminated character literal"))

(define (apostrophe-escaped-char-result [c : char]) : ResultLexChar
  (cond
    [(= c 'n') (Ok '\n')]
    [(= c 't') (Ok '\t')]
    [(= c 'r') (Ok '\r')]
    [(= c '0') (Ok '\0')]
    [(= c '\\') (Ok '\\')]
    [(= c '\'') (Ok '\'')]
    [else (Err "lexer: unknown character escape")]))

(define (apostrophe-char-literal-result [src : (& src str)] [i : i64] [n : i64]) : ResultMaybeLexCharLiteral
  (if (< (+ i 1) n)
    (let
      [payload : char (string.string-ref src (+ i 1))]
      (cond
        [(= payload '\\')
          (let
            [esc-idx : i64 (+ i 2)]
            (if (< esc-idx n)
              (match (apostrophe-escaped-char-result
                (string.string-ref src esc-idx))
                [(Ok c)
                  (let
                    [message : String (char-close-error src (+ i 3) n)]
                    (cond
                      [(ok? message) (Ok c (+ i 4))]
                      [(< (+ i 3) n) (Err message (+ i 3))]
                      [else (Err message (+ i 2))]))]
                [(Err message) (Err message esc-idx)])
              (Err "lexer: unterminated character literal" i)))]
        [(or (= payload '\'') (= payload '\n') (= payload '\r')) (No)]
        ;; A `char` is one byte, so a multi-byte UTF-8 character such as
        ;; `'é'` cannot be one; a single raw byte (`'<FF>'`) still is.
        [(and
            (>= (bit-and (cast payload : i64) 255) 128)
            (not (and (< (+ i 2) n) (= (string.string-ref src (+ i 2)) '\''))))
          (Err
            "lexer: character literal must be a single byte; a multi-byte UTF-8 character needs a string"
            i)]
        [else
          (if (< (+ i 2) n)
            (if (= (string.string-ref src (+ i 2)) '\'')
              (Ok payload (+ i 3))
              (No))
            (No))]))
    (No)))

(defenum LexPosition
  (Position i64 i64))

(define (advance-position
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [line : i64]
  [col : i64]) : LexPosition
  (let
    [next-line : i64 line]
    [next-col : i64 col]
    [n : i64 (string.string-length src)]
    (for [j (iterator.range start end)]
      (if (let
        [c : char (string.string-ref src j)]
        (or
          (= c '\n')
          (and (= c '\r') (source_text.source-text-line-break-end? src j n))))
        (begin
          (+= next-line 1)
          (set! next-col 1))
        (+= next-col 1)))
    (Position next-line next-col)))

;; The position just after the last non-whitespace byte, given `line`/`col`
;; at `n`: an end-of-input diagnostic points after the last token or comment,
;; not at the line after a trailing newline.
(define (content-end-position
  [src : (& src str)]
  [n : i64]
  [line : i64]
  [col : i64]) : LexPosition
  (let
    [end : i64 n]
    [breaks : i64 0]
    (while (and (> end 0) (is-space (string.string-ref src (- end 1))))
      (-= end 1)
      (when (source_text.source-text-line-break-end? src end n) (+= breaks 1)))
    (if (= breaks 0)
      (Position line (- col (- n end)))
      (let
        [start : i64 end]
        (while (and
          (> start 0)
          (not (source_text.source-text-line-break-end? src (- start 1) n)))
          (-= start 1))
        (Position (- line breaks) (+ 1 (- end start)))))))

;; Scan `src` into the shared spanned-token buffer, growing it on demand.
;; `limit` mirrors the global buffer capacity and is refreshed whenever it moves;
;; the guard at the top of the loop reserves room for this iteration's token AND
;; the trailing `token.Token.End`, so every `array-set!` below is in range
;; without a per-write capacity test.
(define (into-spanned-tokens-result-with-intern-owner
  [src : (& src str)]
  [owner : (LexerInternOwner intern-state)]) : ResultLexIntoSpanned
  (let
    [i : i64 0]
    [n : i64 (string.string-length src)]
    [src-ptr : (Ptr u8)
      (unsafe
        (string-data src))]
    [fast-sym-ptr : (Ptr u8)
      (unsafe
        (ptr-cast (__tl_array-data fast-symbol-start-table) : (Ptr u8)))]
    [count : i64 0]
    ;; The token count just after the latest `(`: a token written at this
    ;; count is the first one in that list (or in the source, at 0).
    [list-head-count : i64 0]
    [line : i64 1]
    [col : i64 1]
    ;; Only a file with a `\r` needs the per-comment lone-`\r` search.
    [has-cr : bool (>= (scan-byte-offset src 0 n (cast '\r' : u8)) 0)]
    [ok : bool true]
    [message : String ""]
    [err-pos : i64 0]
    ;; Every lone `:` names one spelling: intern it once per source.
    [colon-id : ci.InternId (ci.InternId (cast 0 : u32))]
    [colon-ready : bool false]
    [limit : i64 (array-length lex-spanned-token-buffer)]
    [buf-data : (MutPtr token.SpannedToken)
      (unsafe
        (ptr-cast
          (__tl_array-data lex-spanned-token-buffer)
          : (MutPtr token.SpannedToken)))]
    (begin
      (cfg compile-profile (lexer-intern-profile-note-source-bytes owner n))
      (while (and (< i n) ok)
        (when
          (> (+ count 2) limit)
          (spanned-token-buffer-ensure! (+ count 2) count)
          (set! limit (array-length lex-spanned-token-buffer))
          (set!
            buf-data
            (unsafe
              (ptr-cast
                (__tl_array-data lex-spanned-token-buffer)
                : (MutPtr token.SpannedToken)))))
        (let
          [b : u8
            (unsafe
              (ptr-read (ptr-offset src-ptr i)))]
          [c : char (cast b : char)]
          (cond
            [(= b (cast 32 : u8))
              (let
                [space-start : i64 i]
                (+= i 1)
                (while (and
                  (< i n)
                  (=
                    (unsafe
                      (ptr-read (ptr-offset src-ptr i)))
                    (cast 32 : u8)))
                  (+= i 1))
                (+= col (- i space-start)))]
            [(or
              (= b (cast 10 : u8))
              (and
                (= b (cast 13 : u8))
                (source_text.source-text-line-break-end? src i n)))
              (+= line 1)
              (+= i 1)
              (let
                [indent-start : i64 i]
                (while (and
                  (< i n)
                  (=
                    (unsafe
                      (ptr-read (ptr-offset src-ptr i)))
                    (cast 32 : u8)))
                  (+= i 1))
                (set! col (+ 1 (- i indent-start))))]
            [(= c '(')
              (unsafe
                (ptr-write!
                  (ptr-offset buf-data count)
                  (token.SpannedToken LParen (cast line : i32) (cast col : i32))))
              (+= count 1)
              (set! list-head-count count)
              (+= i 1)
              (+= col 1)]
            [(= c ')')
              (unsafe
                (ptr-write!
                  (ptr-offset buf-data count)
                  (token.SpannedToken RParen (cast line : i32) (cast col : i32))))
              (+= count 1)
              (+= i 1)
              (+= col 1)]
            [(= c '[')
              (unsafe
                (ptr-write!
                  (ptr-offset buf-data count)
                  (token.SpannedToken
                    LBracket
                    (cast line : i32)
                    (cast col : i32))))
              (+= count 1)
              (+= i 1)
              (+= col 1)]
            [(= c ']')
              (unsafe
                (ptr-write!
                  (ptr-offset buf-data count)
                  (token.SpannedToken
                    RBracket
                    (cast line : i32)
                    (cast col : i32))))
              (+= count 1)
              (+= i 1)
              (+= col 1)]
            [(!=
                (unsafe
                  (ptr-read (ptr-offset fast-sym-ptr (cast b : i64))))
                (cast 0 : u8))
              (let
                [end : i64 (scan-symbol-end-in-bounds src i n)]
                (unsafe
                  (ptr-write!
                    (ptr-offset buf-data count)
                    (token.SpannedToken
                      (Sym
                        (token.token-intern-payload
                          (lexer-intern-source-slice-id owner src i (- end i))))
                      (cast line : i32)
                      (cast col : i32))))
                (+= count 1)
                (+= col (- end i))
                (set! i end))]
            [(= c ':')
              (let
                [end : i64 (colon-token-end src i n (= count list-head-count))]
                (if (> end (+ i 1))
                  (begin
                    (unsafe
                      (ptr-write!
                        (ptr-offset buf-data count)
                        (token.SpannedToken
                          (Sym
                            (token.token-intern-payload
                              (lexer-intern-source-slice-id
                                owner
                                src
                                i
                                (- end i))))
                          (cast line : i32)
                          (cast col : i32))))
                    (+= count 1)
                    (+= col (- end i))
                    (set! i end))
                  (begin
                    (unless
                      colon-ready
                      (set! colon-id (colon-intern-id owner src i))
                      (set! colon-ready true))
                    (unsafe
                      (ptr-write!
                        (ptr-offset buf-data count)
                        (token.SpannedToken
                          (Sym (token.token-intern-payload colon-id))
                          (cast line : i32)
                          (cast col : i32))))
                    (+= count 1)
                    (+= col 1)
                    (+= i 1))))]
            [(or (= c '\t') (= c '\r'))
              (+= col 1)
              (+= i 1)]
            [(= c ';')
              (let
                [end : i64 (scan-comment-end src (+ i 1) n)]
                ;; The comment runs to the next `\n` (SPEC 2.2), but a lone `\r`
                ;; inside it still ends a line for positions. The `\r` of the
                ;; `\r\n` that ends it is no lone `\r`, so it is not searched.
                (if (or
                  (not has-cr)
                  (<
                    (scan-byte-offset
                      src
                      i
                      (if (and
                        (< end n)
                        (= (string.string-ref src (- end 1)) '\r'))
                        (- end 1)
                        end)
                      (cast '\r' : u8))
                    0))
                  (+= col (- end i))
                  (match (advance-position src i end line col)
                    [(Position next-line next-col)
                      (set! line next-line)
                      (set! col next-col)]))
                (set! i end))]
            [(= c '"')
              (let
                [start : i64 (+ i 1)]
                [token-line : i64 line]
                [token-col : i64 col]
                (match (scan-str-end-result src start n)
                  [(Ok end)
                    (match (string-literal-result src start end)
                      [(Ok text)
                        (let
                          [string-id : ci.InternId
                            (lexer-intern-source-slice-id
                              owner
                              text
                              0
                              (string.string-length text))]
                          (unsafe
                            (ptr-write!
                              (ptr-offset buf-data count)
                              (token.SpannedToken
                                (Str (token.token-intern-payload string-id))
                                (cast token-line : i32)
                                (cast token-col : i32))))
                          (+= count 1)
                          (match (advance-position src i (+ end 1) line col)
                            [(Position next-line next-col)
                              (set! line next-line)
                              (set! col next-col)])
                          (set! i (+ end 1)))]
                      [(Err err position)
                        (set! ok false)
                        (set! message err)
                        (set! err-pos position)])]
                  [(Err err)
                    (set! ok false)
                    (set! message err)
                    (set! err-pos i)]))]
            [(or (is-digit c) (negative-number-start? src i n))
              (match (scan-number-end-result src i n)
                [(Ok end)
                  (let
                    [token-line : i64 line]
                    [token-col : i64 col]
                    (if (number-float? src i end n)
                      (unsafe
                        (ptr-write!
                          (ptr-offset buf-data count)
                          (token.SpannedToken
                            (Float (string.substring src i (- end i)))
                            (cast token-line : i32)
                            (cast token-col : i32))))
                      (unsafe
                        (ptr-write!
                          (ptr-offset buf-data count)
                          (token.SpannedToken
                            (Int
                              (number-int-value src i end n)
                              (number-int-source-text src i end n))
                            (cast token-line : i32)
                            (cast token-col : i32)))))
                    (+= count 1)
                    (+= col (- end i))
                    (set! i end))]
                [(Err err)
                  (set! ok false)
                  (set! message err)
                  (set! err-pos i)])]
            [(= c '\'')
              (let
                [token-line : i64 line]
                [token-col : i64 col]
                (match (apostrophe-char-literal-result src i n)
                  [(Ok value end)
                    (unsafe
                      (ptr-write!
                        (ptr-offset buf-data count)
                        (token.SpannedToken
                          (Char value)
                          (cast token-line : i32)
                          (cast token-col : i32))))
                    (+= count 1)
                    (+= col (- end i))
                    (set! i end)]
                  [(Err err _)
                    (set! ok false)
                    (set! message err)
                    (set! err-pos i)]
                  [(No)
                    (unsafe
                      (ptr-write!
                        (ptr-offset buf-data count)
                        (token.SpannedToken
                          Quote
                          (cast line : i32)
                          (cast col : i32))))
                    (+= count 1)
                    (+= i 1)
                    (+= col 1)]))]
            [(= c '`')
              (unsafe
                (ptr-write!
                  (ptr-offset buf-data count)
                  (token.SpannedToken
                    Backtick
                    (cast line : i32)
                    (cast col : i32))))
              (+= count 1)
              (+= i 1)
              (+= col 1)]
            [(= c ',')
              (if (< (+ i 1) n)
                (if (=
                  (unsafe
                    (ptr-read (ptr-offset src-ptr (+ i 1))))
                  (cast '@' : u8))
                  (begin
                    (unsafe
                      (ptr-write!
                        (ptr-offset buf-data count)
                        (token.SpannedToken
                          CommaAt
                          (cast line : i32)
                          (cast col : i32))))
                    (+= i 2)
                    (+= col 2))
                  (begin
                    (unsafe
                      (ptr-write!
                        (ptr-offset buf-data count)
                        (token.SpannedToken
                          Comma
                          (cast line : i32)
                          (cast col : i32))))
                    (+= i 1)
                    (+= col 1)))
                (begin
                  (unsafe
                    (ptr-write!
                      (ptr-offset buf-data count)
                      (token.SpannedToken
                        Comma
                        (cast line : i32)
                        (cast col : i32))))
                  (+= i 1)
                  (+= col 1)))
              (+= count 1)]
            [(is-symbol-char c)
              (let
                [end : i64 (scan-symbol-end-in-bounds src i n)]
                (unsafe
                  (ptr-write!
                    (ptr-offset buf-data count)
                    (token.SpannedToken
                      (Sym
                        (token.token-intern-payload
                          (lexer-intern-source-slice-id owner src i (- end i))))
                      (cast line : i32)
                      (cast col : i32))))
                (+= count 1)
                (+= col (- end i))
                (set! i end))]
            [else
              (set! ok false)
              (set! message (unexpected-character-message src i n))
              (set! err-pos i)])))
      (if ok
        (begin
          (when
            (>= count limit)
            (spanned-token-buffer-ensure! (+ count 1) count)
            (set!
              buf-data
              (unsafe
                (ptr-cast
                  (__tl_array-data lex-spanned-token-buffer)
                  : (MutPtr token.SpannedToken)))))
          (match (content-end-position src n line col)
            [(Position end-line end-col)
              (unsafe
                (ptr-write!
                  (ptr-offset buf-data count)
                  (token.SpannedToken
                    End
                    (cast end-line : i32)
                    (cast end-col : i32))))])
          (Ok count))
        (Err (source-error-at src err-pos message))))))

;; ---- Spanned token stream ----------------------------------------------------
;; Each token is paired with the 1-based line/column of its starting byte; the
;; trailing `token.Token.End` carries the position one past the last character.
;; The error position is the 1-based line and byte column of `idx`.
(define (source-error-at [src : (& src str)] [idx : i64] [message : String]) : token.SourceError
  (let
    [at : source_text.SourceTextLineCol
      (source_text.source-text-line-col-at-offset src idx false)]
    (token.source-error-new
      message
      (token.source-span-new at.line at.col at.line at.col)
      TokenError)))

;; Reusable spanned-token buffer, sized by TOKEN COUNT.
;;
;; Reserving from the SOURCE BYTE COUNT (`srclen + 1`, a safe upper bound since
;; a token spans >= 1 byte) oversizes it many times over, because a typical
;; token spans several bytes, and `make-array` zero-writes every slot it
;; reserves, all of it into slots that no consumer ever reads.
;;
;; So: no source-derived reservation and no cap. The lexer grows this buffer
;; on demand while it scans (geometric, contents preserved), which makes the
;; steady-state size the largest TOKEN count seen, not the largest file. Every
;; caller consumes the token array immediately (lex -> read -> parse,
;; sequentially per module) and never lexes again while one is live, so a
;; single program-lifetime buffer backs them all. The backing allocations live
;; in a dedicated arena replaced on growth, so a
;; grow while a transient driver arena is active cannot leave this global
;; pointing at reclaimed storage. A caller that can prove no parse is in flight
;; may retire that arena outright with `spanned-token-buffer-release!`; the next
;; scan simply grows a fresh one from zero.
(define lex-spanned-token-buffer : (__tl_dyn-array token.SpannedToken)
  (__tl_make-array token.SpannedToken 0))
(define lex-spanned-token-buffer-arena : i64
  0)

;; Permanent zero-length buffer installed by `spanned-token-buffer-release!`.
;; It is materialized once during global initialization, in the process entry
;; arena, exactly like the initial buffer above - so the global still names
;; live storage after the dedicated growth arena has been unmapped, and the
;; next `spanned-token-buffer-ensure!` grows from zero into a fresh arena.
(define lex-spanned-token-buffer-released : (__tl_dyn-array token.SpannedToken)
  (__tl_make-array token.SpannedToken 0))

(define (spanned-token-buffer-arena-handle-value) : i64
  lex-spanned-token-buffer-arena)

(define (spanned-token-buffer-next-capacity [required : i64]) : i64
  (let
    [current : i64 (array-length lex-spanned-token-buffer)]
    [next : i64
      (if (< current 1024)
        1024
        current)]
    (while (< next required)
      (set! next (* next 2)))
    next))

;; Install a larger buffer holding at least `required` slots, preserving the
;; first `used` records. `in-arena` restores the caller before the copy so the
;; copy cannot extend the storage arena. Only the current buffer survives:
;; superseded geometric capacities are retired after the live prefix is moved.
;; No consumer receives this array until scanning ends, and token payloads are
;; owned outside this arena (see the release contract below).
(define (spanned-token-buffer-grow-to! [required : i64] [used : i64]) : unit
  (let
    [old-storage-arena : i64 lex-spanned-token-buffer-arena]
    [caller-arena : i64 (arena.tl_arena_current)]
    [storage-root : i64 (arena.tl_arena_make)]
    [new-buffer : (__tl_dyn-array token.SpannedToken)
      (in-arena
        (unsafe
          (arena.from-raw-handle storage-root))
        (__tl_make-array
          token.SpannedToken
          (spanned-token-buffer-next-capacity required)))]
    ;; Fresh disjoint storage; initialized inline records move as bytes.
    ;; `used` is the completed scanner prefix, excluding the next token.
    (unsafe
      (string.string-runtime-copy-bytes!
        (ptr-cast (__tl_array-data new-buffer) : (MutPtr u8))
        (ptr-cast (__tl_array-data lex-spanned-token-buffer) : (Ptr u8))
        (cast
          (-
            (ptr->int (ptr-offset (__tl_array-data new-buffer) used))
            (ptr->int (__tl_array-data new-buffer)))
          : i64)))
    (set! lex-spanned-token-buffer-arena storage-root)
    (set! lex-spanned-token-buffer new-buffer)
    (unless
      (= old-storage-arena 0)
      (unsafe
        (arena.tl_arena_destroy old-storage-arena)
        (arena.tl_arena_set caller-arena)))))

(define (spanned-token-buffer-ensure! [required : i64] [used : i64]) : unit
  (if (> required (array-length lex-spanned-token-buffer))
    (spanned-token-buffer-grow-to! required used)
    unit))

;; Store one record. Only this module may write the buffer, so the ownership
;; test parks its witness through this.
(define (spanned-token-buffer-set! [index : i64] [record : token.SpannedToken]) : unit
  (set! (array-ref lex-spanned-token-buffer index) record))

;; Unmap the dedicated growth arena and reinstall the zero-length buffer.
;;
;; No-dangling argument (the buffer array is aliased, so this needs one):
;;
;;   - `spanned-result` is the ONLY entry point that hands out this global; the
;;     plain `result`/`lex` entries copy the tokens into a fresh `token.Token`
;;     array per call (see `result-with-intern-owner` below).
;;   - No `(__tl_dyn-array token.SpannedToken)` is ever a struct field anywhere
;;     in the tree: every occurrence outside this module is a parameter or a
;;     `let` local of the reader/parser (`read.tl` `form-spanned-result` and
;;     friends, `compiler_parse_core.tl` `parse-ast-program*`). No state,
;;     session cache, or driver struct retains one. `CompilerParseState` holds
;;     only i64/env/intern cells.
;;   - Consumption is synchronous: `spanned-result` -> `parse-ast-program*` ->
;;     `reader.form-spanned-result`, which copies tags, interned ids, literal
;;     `String` handles, and `token.SourceSpan` line/col VALUES out of each
;;     record into pooled `SpannedSexpr` nodes. Nothing keeps a token index.
;;   - Diagnostics render eagerly: lexer errors build message plus span at the
;;     failure point (`source-error-at`), parser error spans are stored as four
;;     i64 line/col fields, and the reader formats mismatched-delimiter text
;;     with the span already in hand. There is no deferred slice of token text.
;;   - The `token.Token.Int`/`Token.Float` payload `String`s and every interned
;;     lexeme live elsewhere: interning copies bytes into the intern-persistent
;;     arena, and literal spellings are `string.substring` copies in whatever
;;     arena was current while lexing. This arena is made current only around
;;     the `make-array` inside `spanned-token-buffer-grow-to!`, so it backs the
;;     record array and nothing else.
;;
;; Callers must therefore only prove that no parse is in flight. Re-lexing
;; after a release is fine: the buffer regrows geometrically from zero.
(define (spanned-token-buffer-release!) : unit
  (if (= lex-spanned-token-buffer-arena 0)
    unit
    (let
      [retire-arena : i64 lex-spanned-token-buffer-arena]
      [retained-arena : i64 (arena.tl_arena_current)]
      ;; The sentinel remains owned by its permanent global. Reinstall only
      ;; a shared representation view; a direct RHS would move a non-Copy
      ;; dynamic array out of that global.
      (set!
        lex-spanned-token-buffer
        (unsafe
          (ptr-read (ptr-addr-of lex-spanned-token-buffer-released))))
      (set! lex-spanned-token-buffer-arena 0)
      (unsafe
        (arena.tl_arena_destroy retire-arena)
        (arena.tl_arena_set retained-arena)))))

;; `spanned-result : (-> String ResultSpannedTokens)` - lex into the shared
;; spanned-token buffer and hand back that buffer; slot `count` holds the
;; trailing `token.Token.End`. The buffer identity can change during the scan
;; (growth), so it is re-read from the global here rather than captured before.
(define (spanned-result-with-intern-owner
  [src : (& str)]
  [owner : (LexerInternOwner intern-state)]) : ResultSpannedTokens
  (let
    [_ (try (into-spanned-tokens-result-with-intern-owner src owner))]
    (Ok (global-shared-view lex-spanned-token-buffer))))

;; Serial/tool compatibility adapter. Compile jobs use the explicit twin below.
(define (spanned-result [src : (& str)]) : ResultSpannedTokens
  (spanned-result-with-intern-owner src Active))

(define (spanned-result-with-intern-state
  [src : (& str)]
  [intern-state : (&mut intern-state ci.InternCompatState)]) : ResultSpannedTokens
  (ci.intern-compat-state-ensure-ready! intern-state)
  (spanned-result-with-intern-owner src (State (& intern-state))))

;; The spanned token stream without positions, copied into a fresh array that
;; ends in `token.Token.End`, for callers that compare token streams.
(define (result-with-intern-owner
  [src : (& str)]
  [owner : (LexerInternOwner intern-state)]) : ResultTokens
  (match (spanned-result-with-intern-owner src owner)
    [(Err err) (Err (token.source-error-message err))]
    [(Ok spanned)
      (let
        [toks : (__tl_dyn-array token.Token)
          (__tl_make-array token.Token (array-length spanned))]
        [index : i64 0]
        [more : bool true]
        (while more
          (let
            [record : token.SpannedToken (array-shared-view spanned index)]
            [tok : token.Token record.tok]
            (set! more (!= (token.tag-ref (& tok)) (token.tag-end)))
            (set! (array-ref toks index) tok)
            (+= index 1)))
        (Ok toks))]))

(define (result [src : String]) : ResultTokens
  (result-with-intern-owner (& src) Active))

(define (lex [src : String]) : (__tl_dyn-array token.Token)
  (match (result src)
    [(Ok toks) toks]
    [(Err message) (io.panic message)]))