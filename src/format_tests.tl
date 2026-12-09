;; format_tests.tl - White-box tests for the formatter: token and CST shape,
;; rule rendering fixtures, and the fmt CLI error paths.
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.string)
(import format_tokens as tokens)
(import format_cli_core as fcli)
(import format_cst as cst)
(import format_rules as rules)
(import rewrite_tx_core as rewrite_tx)
(import stdlib.vector)
(import (vector.vector rewrite_tx.Candidate core) as candidate_vec)

(test
  fmt-write-failure-diagnostic-includes-path-and-reason
  (match (fcli.fmt-try-write-formatted-file "" "(define x 1)\n")
    [(Ok) (io.panic "fmt write unexpectedly succeeded")]
    [(Err message)
      (if (string.eq message "fmt: failed to write : io: invalid path: ")
        unit
        (io.panic (string.copy message)))]))

;; With no changed file fmt publishes nothing and creates no transaction.
(test
  fmt-publish-without-changes-succeeds
  (let
    [changes : candidate_vec.Vec (candidate_vec.new)]
    (unless
      (= (fcli.fmt-publish (&mut changes) rewrite_tx.no-faults) 0)
      (io.panic "fmt publish of no changes failed"))))

(define (fmt-assert-source-diagnostic [source : String] [expected : (& str)]) : unit
  (match (rules.format-rules-render-source-width-result source 80)
    [(Ok _) (io.panic "fmt parse unexpectedly succeeded")]
    [(Err err)
      (let
        [message : String (fcli.fmt-source-error-message "bad.tl" err)]
        (unless (string.eq message expected) (io.panic message)))]))

(test
  fmt-parse-diagnostic-includes-path-line-and-column
  (fmt-assert-source-diagnostic
    "(define x\n  ]"
    "error[E0605]: bad.tl:2:3: format cst: unexpected closing delimiter"))

;; A lone `\r` ends a line for `fmt` as it does for `check`: the error on line 3
;; of a CR-only file is reported at 3:3 under either line ending.
(test
  fmt-cr-only-diagnostic-position-matches-check
  (fmt-assert-source-diagnostic
    "(define x 1)\r(define y\r  ]"
    "error[E0605]: bad.tl:3:3: format cst: unexpected closing delimiter")
  (fmt-assert-source-diagnostic
    "(define x 1)\r\n(define y\r\n  ]"
    "error[E0605]: bad.tl:3:3: format cst: unexpected closing delimiter"))

;; A comment after a lone `\r` starts its own line, so a CR-only file formats to
;; the bytes of its LF twin and formatting the result again changes nothing.
(test
  fmt-cr-only-output-is-stable
  (let
    [lf : String
      (fmt-render-80
        "(define x 1)\n; note\n(define (f [a : i64]) : i64\n  (+ a 1))\n")]
    [cr : String
      (fmt-render-80
        "(define x 1)\r; note\n(define (f [a : i64]) : i64\r  (+ a 1))\r")]
    (unless (string.eq (& cr) (& lf)) (io.panic cr))
    (unless
      (string.eq (& (fmt-render-80 (string.copy (& cr)))) (& cr))
      (io.panic "fmt: CR-only output is not stable"))))

(test
  fmt-propagates-nested-sequence-and-prefix-errors
  (fmt-assert-source-diagnostic
    "([x"
    "error[E0605]: bad.tl:1:4: format cst: unclosed delimiter")
  (fmt-assert-source-diagnostic
    "['"
    "error[E0605]: bad.tl:1:3: format cst: unexpected end"))

(test
  fmt-distinguishes-quote-character-and-invalid-escape
  (let
    [stream : tokens.FormatTokenStream (format-lex "'name 'a'")]
    (unless
      (and
        (= (format-token-tag-count (& stream) (tokens.fmt-tag-quote)) 1)
        (= (format-token-tag-count (& stream) (tokens.fmt-tag-char)) 1))
      (io.panic "fmt lexer did not distinguish quote and character tokens")))
  (fmt-assert-source-diagnostic
    "  '\\q'"
    "error[E0605]: bad.tl:1:5: format lexer: unknown character escape"))

(define (fmt-render-80 [source : String]) : String
  (match (rules.format-rules-render-source-width-result source 80)
    [(rules.ResultFormatString.Ok formatted) formatted]
    [(rules.ResultFormatString.Err err)
      (io.panic (tokens.format-source-error-message err))]))

;; A match or cond arm with several body forms breaks like a `begin` body;
;; one-form arms, a cond without a multi-form arm and a `cond` macro signature
;; keep their layout.
(test
  fmt-multi-form-arms-break-like-begin
  (let
    [expected : String
      "(define (f [x : i64]) : i64
  (match x
    [0
      (set! x 1)
      x]
    [_ x]))

(define (g [x : i64]) : i64
  (cond [(= x 0) 1] [else x]))

(defmacro (m [a : Expr] [b : Expr ...]) : Expr
  `(cond
    [,a
      (set! x 1)
      ,@b]
    [else 0]))

(defmacro (cond [arms : ExprClause ...]) : Expr
  (fold arms))"]
    [once : String
      (fmt-render-80
        "(define (f [x : i64]) : i64 (match x [0 (set! x 1) x] [_ x]))
(define (g [x : i64]) : i64 (cond [(= x 0) 1] [else x]))
(defmacro (m [a : Expr] [b : Expr ...]) : Expr `(cond [,a (set! x 1) ,@b] [else 0]))
(defmacro (cond [arms : ExprClause ...]) : Expr (fold arms))")]
    (unless
      (and
        (string.eq once expected)
        (string.eq (fmt-render-80 (string.copy (& once))) expected))
      (io.panic once))))

(define (fmt-malformed-int-error? [source : String]) : bool
  (match (rules.format-rules-render-source-width-result source 80)
    [(Ok _) false]
    [(Err err)
      (string.eq
        (tokens.format-source-error-message err)
        "format lexer: malformed integer literal")]))

(test
  fmt-number-literal-diagnostics-preserved
  (if (and
    (fmt-malformed-int-error? "(define x 0x)")
    (fmt-malformed-int-error? "(define x 0xg)")
    (fmt-malformed-int-error? "(define x 0b)")
    (fmt-malformed-int-error? "(define x 0b2)"))
    unit
    (io.panic "fmt number literal diagnostics changed")))

(define (fmt-or-pattern-source) : String
  "(define (classify [op : Op]) : i64 (match op [(or (Load dst) (Store dst)) dst] [(or (Alpha first-value) (Beta first-value)) (+ first-value (compute first-value))] [(or (Alpha-instruction dst _ _) (Beta-instruction dst _) (Gamma-instruction dst) (Delta-instruction dst _ _ _) (Epsilon-instruction dst)) dst] [(or (Alpha-instruction dst _ _)
;; a comment between alternatives
(Beta-instruction dst _) (Gamma-instruction dst)) dst] [_ (if (or (long-condition-name-one op) (long-condition-name-two op) (long-condition-name-three op)) 1 0)]))")

;; An `(or ...)` match pattern that fits stays on its line; one that does not
;; packs as many alternatives per line as fit, aligned under the first, and a
;; comment keeps its own line. A boolean `(or ...)` expression is unchanged.
(define (fmt-or-pattern-expected) : String
  "(define (classify [op : Op]) : i64
  (match op
    [(or (Load dst) (Store dst)) dst]
    [(or (Alpha first-value) (Beta first-value))
      (+ first-value (compute first-value))]
    [(or (Alpha-instruction dst _ _) (Beta-instruction dst _)
         (Gamma-instruction dst) (Delta-instruction dst _ _ _)
         (Epsilon-instruction dst))
      dst]
    [(or (Alpha-instruction dst _ _)
         ;; a comment between alternatives
         (Beta-instruction dst _) (Gamma-instruction dst))
      dst]
    [_
      (if (or
        (long-condition-name-one op)
        (long-condition-name-two op)
        (long-condition-name-three op))
        1
        0)]))")

(test
  fmt-or-pattern-fills-alternatives
  (let
    [formatted : String
      (format-rules-render-source-width (fmt-or-pattern-source) 80)]
    [fixpoint : String
      (format-rules-render-source-width (string.copy (& formatted)) 80)]
    (unless
      (string.eq formatted (fmt-or-pattern-expected))
      (io.panic formatted))
    (unless
      (string.eq fixpoint formatted)
      (io.panic "fmt or-pattern fill is not a fixpoint"))))

;; A multi-form or-pattern arm fills its pattern and puts each body form on
;; its own line, as any multi-form arm does; a multi-form cond arm whose test
;; is a boolean `(or ...)` keeps that test's ordinary layout.
(define (fmt-or-pattern-multi-form-source) : String
  "(define (classify [op : Op]) : i64 (match op [(or (Load-long-instruction dst _) (Store-long-instruction dst _) (Move-long-instruction dst)) (note! dst) dst] [(or Nop Halt) (note! op) 0] [_ (cond [(or (long-condition-name-one op) (long-condition-name-two op) (long-condition-name-three op)) (note! op) 1] [else 0])]))")

(define (fmt-or-pattern-multi-form-expected) : String
  "(define (classify [op : Op]) : i64
  (match op
    [(or (Load-long-instruction dst _) (Store-long-instruction dst _)
         (Move-long-instruction dst))
      (note! dst)
      dst]
    [(or Nop Halt)
      (note! op)
      0]
    [_
      (cond
        [(or
          (long-condition-name-one op)
          (long-condition-name-two op)
          (long-condition-name-three op))
          (note! op)
          1]
        [else 0])]))")

(test
  fmt-or-pattern-multi-form-arms
  (let
    [formatted : String
      (format-rules-render-source-width (fmt-or-pattern-multi-form-source) 80)]
    [fixpoint : String
      (format-rules-render-source-width (string.copy (& formatted)) 80)]
    (unless
      (string.eq formatted (fmt-or-pattern-multi-form-expected))
      (io.panic formatted))
    (unless
      (string.eq fixpoint formatted)
      (io.panic "fmt multi-form or-pattern arm is not a fixpoint"))))

(define (fmt-cst-count [node : (& cst.FormatCst)]) : i64
  (match node
    [(or (Atom _) (Comment _ _)) 1]
    [(or (Prefix _ child) (Projection child _)) (+ 1 (fmt-cst-count child))]
    [(or (List items) (BracketList items) (Forms items))
      (+ 1 (fmt-cst-list-total (cst.fmt-cst-list-view items)))]))

(define (fmt-cst-list-total [items : (& (Slice cst.FormatCst))]) : i64
  (match items
    [(slice) 0]
    [(slice node & rest) (+ (fmt-cst-count node) (fmt-cst-list-total rest))]))

(define (fmt-cst-comment-count [node : (& cst.FormatCst)]) : i64
  (match node
    [(Atom _) 0]
    [(Comment _ _) 1]
    [(or (Prefix _ child) (Projection child _)) (fmt-cst-comment-count child)]
    [(or (List items) (BracketList items) (Forms items))
      (fmt-cst-list-comment-count (cst.fmt-cst-list-view items))]))

(define (fmt-cst-list-comment-count [items : (& (Slice cst.FormatCst))]) : i64
  (match items
    [(slice) 0]
    [(slice node & rest)
      (+ (fmt-cst-comment-count node) (fmt-cst-list-comment-count rest))]))

(define (fmt-cst-bracket-count [node : (& cst.FormatCst)]) : i64
  (match node
    [(or (Atom _) (Comment _ _)) 0]
    [(or (Prefix _ child) (Projection child _)) (fmt-cst-bracket-count child)]
    [(BracketList items)
      (+ 1 (fmt-cst-list-bracket-count (cst.fmt-cst-list-view items)))]
    [(or (List items) (Forms items))
      (fmt-cst-list-bracket-count (cst.fmt-cst-list-view items))]))

(define (fmt-cst-list-bracket-count [items : (& (Slice cst.FormatCst))]) : i64
  (match items
    [(slice) 0]
    [(slice node & rest)
      (+ (fmt-cst-bracket-count node) (fmt-cst-list-bracket-count rest))]))

(define (parse-format-source [src : String]) : cst.FormatCst
  (match (cst.parse-format-source-result src)
    [(Ok tree) tree]
    [(Err err) (io.panic (tokens.format-source-error-message err))]))

(define (format-cst-fixture) : String
  "(import std)
; header comment
(extern (io.emit [arg0 : i64]) : unit)
(defenum Maybe (Some i64) (None))
(defstruct Point (x i64) (y i64))
(define (main [xs : (__tl_dyn-array i64)] [p : Point]) : i64
  (let
    [n : i64 (array-ref xs 0)]
    [c : char ' ']
    (match (Some n)
      [(Some v) (+ v (cast c : i64))]
      [None 0])))")

(define (format-cst-boxed-nested-ok?) : bool
  (let
    [tree : cst.FormatCst (parse-format-source "'(outer [x ; inner\n y] ,z)")]
    (and
      (= (fmt-cst-comment-count tree) 1)
      (> (fmt-cst-bracket-count tree) 0)
      (> (fmt-cst-count tree) 8))))

(define (format-cst-prefixed-int-ok?) : bool
  (let
    [stream : tokens.FormatTokenStream (format-lex "(0x2a -0b101010)")]
    (and
      (= (format-token-tag-count stream (tokens.fmt-tag-int)) 2)
      (=
        (tokens.format-token-tag (tokens.format-token-at stream 1))
        (tokens.fmt-tag-int))
      (string.eq
        (tokens.format-token-text (tokens.format-token-at stream 1))
        "0x2a")
      (=
        (tokens.format-token-tag (tokens.format-token-at stream 2))
        (tokens.fmt-tag-int))
      (string.eq
        (tokens.format-token-text (tokens.format-token-at stream 2))
        "-0b101010")
      (=
        (tokens.format-token-tag (tokens.format-token-at stream 4))
        (tokens.fmt-tag-end)))))

(define (format-cst-apostrophe-char-ok?) : bool
  (let
    [stream : tokens.FormatTokenStream (format-lex "'a' '\"' '('")]
    (and
      (= (format-token-tag-count stream (tokens.fmt-tag-char)) 3)
      (=
        (tokens.format-token-tag (tokens.format-token-at stream 3))
        (tokens.fmt-tag-end)))))

(define (format-cst-error-location-ok?) : bool
  (match (cst.parse-format-source-result "(define x\n  ]")
    [(Ok _) false]
    [(Err err)
      (and
        (string.eq (& err.message) "format cst: unexpected closing delimiter")
        (format-source-span-eq? (tokens.format-source-error-span err) 2 3 2 3))]))

(define (format-cst-legacy-char-rejected-ok?) : bool
  (and
    (match (cst.parse-format-source-result "#x'")
      [(Ok _) false]
      [(Err err)
        (string.eq
          (tokens.format-source-error-message err)
          "format lexer: unexpected character")])
    (match (cst.parse-format-source-result "#\\space'")
      [(Ok _) false]
      [(Err err)
        (string.eq
          (tokens.format-source-error-message err)
          "format lexer: unexpected character")])))

(define (format-cst-dense-storage-ok?) : bool
  (let
    [tree : cst.FormatCst (parse-format-source "(a b c)")]
    (match (& tree)
      [(Forms forms)
        (match (cst.fmt-cst-list-view forms)
          [(slice (List items)) (= (length (cst.fmt-cst-list-view items)) 3)]
          [_ false])]
      [_ false])))

(define (format-cst-self-test) : i64
  (let
    [stream : tokens.FormatTokenStream (format-lex (format-cst-fixture))]
    [tree : cst.FormatCst (parse-format-source (format-cst-fixture))]
    (unless (> (tokens.format-token-count stream) 40) (return 1))
    (unless (> (fmt-cst-count tree) 40) (return 2))
    (unless (= (fmt-cst-comment-count tree) 1) (return 3))
    (unless (> (fmt-cst-bracket-count tree) 4) (return 4))
    (unless
      (= (format-token-tag-count stream (tokens.fmt-tag-char)) 1)
      (return 5))
    (unless (format-cst-boxed-nested-ok?) (return 6))
    (unless (format-cst-prefixed-int-ok?) (return 7))
    (unless (format-cst-apostrophe-char-ok?) (return 8))
    (unless (format-cst-error-location-ok?) (return 9))
    (unless (format-cst-legacy-char-rejected-ok?) (return 10))
    (unless (format-cst-dense-storage-ok?) (return 11))
    42))

(define (format-rules-render-width [node : cst.FormatCst] [width : i64]) : String
  (rules.format-rules-render-cst-width node width))

(define (format-rules-render-source-width [src : String] [width : i64]) : String
  (match (rules.format-rules-render-source-width-result src width)
    [(Ok formatted) formatted]
    [(Err err) (io.panic (tokens.format-source-error-message err))]))

(define (format-rules-decls-expected) : String
  "(import std)\n(import ffi)\n\n(extern (io.emit-string [arg0 : String]) : unit (:abi c) (:symbol \"external_emit_string\"))\n(extern (print-int [arg0 : i64]) : unit)\n\n(defenum Maybe\n  (Some i64)\n  (None))\n\n(defstruct Point\n  (x i64)\n  (y i64))\n\n(define KEY_A : i64\n  1)\n(define KEY_B : i64\n  2)")

(define (format-rules-flow-expected) : String
  "(define (main [x : i64]) : i64\n  (begin\n    (let\n      [y : i64 1]\n      (if (< x y)\n        (while (< x 10)\n          (set! x (+ x 1)))\n        x))\n    (match (Some x)\n      [(Some v) v]\n      [None 0])))")

(define (format-rules-loops-expected) : String
  "(defmacro (all? [bindings : ExprBindingClause ...] [predicate : Expr ...]) : bool
  true)

(define (count-positive [xs : (& xs (Array i64 4))]) : i64
  (let
    [total : i64 0]
    (begin
      (for [x xs]
        (when (> (deref x) 0) (+= total 1)))
      (for [left xs]
        [right xs]
        (+= total (deref left)))
      (if (any? [x xs]
        (= (deref x) 0))
        total
        (if (all? [x xs]
          (> (deref x) 0))
          total
          0)))))")

(define (format-rules-empty-let-expected) : String
  "(define (main) : i64
  (let
    []
    1
    2))")

(define (format-rules-comments-expected) : String
  ";; module header
;; keeps adjacent lines
(import std)

;; item docs
;; stay attached
(define answer : i64
  42)

(begin ; keep
  (io.emit-string \"x\"))")

(define (format-rules-quote-expected) : String
  "(define (mk [e : Expr]) : Expr
  `(if ,e
    true
    false))

(define (body [xs : ExprList]) : Expr
  `(begin
    ,@xs))")

(define (format-rules-unsafe-expected) : String
  "(define (main [p : (Ptr i64)]) : i64
  (unsafe
    (ptr-read p)))

(unsafe
  (define (danger [x : i64]) : i64
    x))")

(define (format-rules-define-metadata-expected) : String
  "(define (probe-fn [x : i64])
  (:export-symbol \"probe_sym\") : unit
  unit)")

(define (format-rules-define-metadata-long-expected) : String
  "(define (probe-long [x : i64])
  (:export-symbol \"probe_long\")
  : (Tuple i64 i64 i64 i64 i64 i64 i64 i64)
  unit)")

(define (format-rules-spmd-callable-expected) : String
  "(define (helper [x : i64] [scale : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying uniform)
      (result varying)
      (index-param 0)))
  : i64
  (+ x scale))")

(define (format-rules-variadic-macro-expected) : String
  "(defmacro (all [first : bool] [rest : bool ...]) : bool
  first)")

(define (format-rules-projection-suffix-expected) : String
  "(define (main) : i64
  (begin
    (array-ref items 0).value
    (tuple-ref items 0).value
    (deref item).inner.value))")

(define (format-rules-offset-slice-preserved?) : bool
  (let
    [head : cst.FormatCst (Atom (Symbol "x"))]
    [colon : cst.FormatCst (Atom (Colon))]
    [typ : cst.FormatCst (Atom (Symbol "i64"))]
    [dense-slots : (__tl_dyn-array cst.FormatCst)
      (__tl_make-array cst.FormatCst 3)]
    [offset-slots : (__tl_dyn-array cst.FormatCst)
      (__tl_make-array cst.FormatCst 5)]
    (set! (array-ref dense-slots 0) (Atom (Symbol "x")))
    (set! (array-ref dense-slots 1) (Atom (Colon)))
    (set! (array-ref dense-slots 2) (Atom (Symbol "i64")))
    (set! (array-ref offset-slots 1) head)
    (set! (array-ref offset-slots 2) colon)
    (set! (array-ref offset-slots 3) typ)
    (let
      [dense-render : String
        (format-rules-render-width
          (List (box (cst.FormatCstList dense-slots 0 3)))
          80)]
      [offset-render : String
        (format-rules-render-width
          (List (box (cst.FormatCstList offset-slots 1 3)))
          80)]
      (and
        (string.eq dense-render "(x : i64)")
        (string.eq offset-render dense-render)))))

(define (format-rules-self-test) : i64
  (let
    [decls : String
      (format-rules-render-source-width
        "(import std) (import ffi) (extern (io.emit-string [arg0 : String]) : unit (:abi c) (:symbol \"external_emit_string\")) (extern (print-int [arg0 : i64]) : unit) (defenum Maybe (Some i64) (None)) (defstruct Point (x i64) (y i64)) (define KEY_A : i64 1) (define KEY_B : i64 2)"
        80)]
    [flow : String
      (format-rules-render-source-width
        "(define (main [x : i64]) : i64 (begin (let ([y : i64 1]) (if (< x y) (while (< x 10) (set! x (+ x 1))) x)) (match (Some x) [(Some v) v] [None 0])))"
        80)]
    [flow-fixpoint : String
      (format-rules-render-source-width (string.copy (& flow)) 80)]
    [empty-let : String
      (format-rules-render-source-width "(define (main) : i64 (let () 1 2))" 80)]
    [empty-let-fixpoint : String
      (format-rules-render-source-width (string.copy (& empty-let)) 80)]
    [comments : String
      (format-rules-render-source-width
        ";; module header
;; keeps adjacent lines
(import std)
;; item docs
;; stay attached
(define answer : i64 42)
(begin ; keep
 (io.emit-string \"x\"))"
        80)]
    [quote : String
      (format-rules-render-source-width
        "(define (mk [e : Expr]) : Expr `(if ,e true false)) (define (body [xs : ExprList]) : Expr `(begin ,@xs))"
        80)]
    [unsafe : String
      (format-rules-render-source-width
        "(define (main [p : (Ptr i64)]) : i64 (unsafe (ptr-read p))) (unsafe (define (danger [x : i64]) : i64 x))"
        80)]
    [metadata : String
      (format-rules-render-source-width
        "(define (probe-fn [x : i64]) (:export-symbol \"probe_sym\") : unit unit)"
        80)]
    [metadata-long : String
      (format-rules-render-source-width
        "(define (probe-long [x : i64]) (:export-symbol \"probe_long\") : (Tuple i64 i64 i64 i64 i64 i64 i64 i64) unit)"
        48)]
    [spmd-callable : String
      (format-rules-render-source-width
        "(define (helper [x : i64] [scale : i64]) (:spmd-callable (specialization (lanes 8) (args varying uniform) (result varying) (index-param 0))) : i64 (+ x scale))"
        80)]
    [variadic : String
      (format-rules-render-source-width
        "(defmacro (all [first : bool] [rest : bool ...]) : bool first)"
        80)]
    [loops : String
      (format-rules-render-source-width
        "(defmacro (all? [bindings : ExprBindingClause ...] [predicate : Expr ...]) : bool true) (define (count-positive [xs : (& xs (Array i64 4))]) : i64 (let [total : i64 0] (begin (for [x xs] (when (> (deref x) 0) (+= total 1))) (for [left xs] [right xs] (+= total (deref left))) (if (any? [x xs] (= (deref x) 0)) total (if (all? [x xs] (> (deref x) 0)) total 0)))))"
        80)]
    [projection-suffix : String
      (format-rules-render-source-width
        "(define (main) : i64 (begin (array-ref items 0).value (tuple-ref items 0).value (deref item).inner.value))"
        80)]
    (unless (string.eq decls (format-rules-decls-expected)) (return 1))
    (unless (string.eq flow (format-rules-flow-expected)) (return 2))
    (unless (string.eq flow-fixpoint flow) (return 11))
    (unless (string.eq empty-let (format-rules-empty-let-expected)) (return 12))
    (unless (string.eq empty-let-fixpoint empty-let) (return 13))
    (unless (string.eq comments (format-rules-comments-expected)) (return 3))
    (unless (string.eq quote (format-rules-quote-expected)) (return 4))
    (unless (string.eq unsafe (format-rules-unsafe-expected)) (return 5))
    (unless
      (string.eq metadata (format-rules-define-metadata-expected))
      (return 6))
    (unless
      (string.eq metadata-long (format-rules-define-metadata-long-expected))
      (return 7))
    (unless
      (string.eq spmd-callable (format-rules-spmd-callable-expected))
      (return 8))
    (unless
      (string.eq variadic (format-rules-variadic-macro-expected))
      (return 9))
    (unless
      (string.eq projection-suffix (format-rules-projection-suffix-expected))
      (return 14))
    (unless (string.eq loops (format-rules-loops-expected)) (return 15))
    (unless (format-rules-offset-slice-preserved?) (return 10))
    42))

(define (format-source-span-eq?
  [span : tokens.FormatSourceSpan]
  [start-line : i64]
  [start-col : i64]
  [end-line : i64]
  [end-col : i64]) : bool
  (and
    (= span.start-line start-line)
    (= span.start-col start-col)
    (= span.end-line end-line)
    (= span.end-col end-col)))

(define (format-token-tag-count
  [stream : (& stream tokens.FormatTokenStream)]
  [wanted : i64]) : i64
  (let
    [hits : i64 0]
    (for [i (iterator.range 0 stream.count)]
      (if (= (tokens.format-token-tag (tokens.format-token-at stream i)) wanted)
        (+= hits 1)
        (set! hits hits)))
    hits))

(define (format-lex [src : String]) : tokens.FormatTokenStream
  (match (tokens.format-lex-result src)
    [(Ok stream) stream]
    [(Err err) (io.panic (tokens.format-source-error-message err))]))