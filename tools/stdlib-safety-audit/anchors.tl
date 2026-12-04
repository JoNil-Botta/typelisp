;; Map source tokens to test lines. Descendants of a single assertion keep its
;; start line so two operands on different lines cannot witness opposing claims.
(import cost)
(import compiler_intern as intern)
(import lex)
(import read as reader)
(import token)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)

(define (boolean-group? [name : (& name str)]) : bool
  (or (string.eq name "and") (string.eq name "or")))

(define (group-form? [form : reader.SpannedSexpr]) : bool
  (match (reader.spanned-sexpr-view form)
    [(List (slice (Sym id _) & _) _)
      (boolean-group? (& (intern.intern-syntax-id-text id)))]
    [_ false]))

(define (start-line [form : reader.SpannedSexpr]) : i64
  (let
    [span (reader.spanned-sexpr-span form)]
    span.start-line))

(define (walk [form : reader.SpannedSexpr] [anchor : i64] [depth : i64]) : unit
  (cost.charge!)
  (when (> depth 256) (io.panic "proof-ledger: evidence reader depth"))
  (let
    [line (start-line form)]
    (match (reader.spanned-sexpr-view form)
      [(List (slice (Sym id _) & args) _)
        (let
          [name (intern.intern-syntax-id-text id)]
          (cond
            [(or
                (string.eq (& name) "quote")
                (string.eq (& name) "quasiquote")
                (string.eq (& name) "defmacro"))
              (return unit)]
            [(string.eq (& name) "define")
              ;; Keep the declaration line for registered fixture identity.
              ;; A function signature cannot introduce an assertion.
              (io.print "{}\t0\n" line)
              (match args
                [(slice _ & body)
                  (for [child body]
                    (walk (deref child) 0 (+ depth 1)))]
                [_ unit])
              (return unit)]
            [(and (= anchor 0) (boolean-group? (& name)))
              (io.print "{}\t0\n" line)
              (for [child args]
                (walk (deref child) (start-line (deref child)) (+ depth 1)))
              (return unit)]
            [(and (= anchor 0) (string.eq (& name) "cond"))
              (io.print "{}\t0\n" line)
              (for [arm args]
                (match (reader.spanned-sexpr-view (deref arm))
                  [(BracketList (slice guard & body) _)
                    (walk guard (start-line guard) (+ depth 1))
                    (for [child body]
                      (walk (deref child) 0 (+ depth 1)))]
                  [_ unit]))
              (return unit)]
            [(or
                (string.eq (& name) "if")
                (string.eq (& name) "when")
                (string.eq (& name) "unless"))
              (match args
                [(slice guard & body)
                  (let
                    [site
                      (if (or (> anchor 0) (group-form? guard))
                        anchor
                        line)]
                    (io.print "{}\t{}\n" line site)
                    (walk guard site (+ depth 1)))
                  (for [child body]
                    (walk (deref child) anchor (+ depth 1)))
                  (return unit)]
                [_ unit])]
            [(and
                (= anchor 0)
                (or
                  (string.eq (& name) "=")
                  (string.eq (& name) "!=")
                  (string.eq (& name) "string.eq")
                  (string.is-string-prefix-at (& name) "test.assert-" 0)
                  (string.is-string-prefix-at (& name) "assert-" 0)
                  (string.is-string-prefix-at (& name) "check-" 0)
                  (string.contains (& name) "-assert-")))
              (set! anchor line)]
            [else unit]))]
      [_ unit])
    (io.print "{}\t{}\n" line anchor)
    (match (reader.spanned-sexpr-view form)
      [(or (List children _) (BracketList children _))
        (for [child children]
          (walk (deref child) anchor (+ depth 1)))]
      [_ unit])))

(define (main) : i64
  (cost.start! 4096)
  (let
    [source (byte_buf.to-string (io.read-file (io.arg 1)))]
    (match (lex.spanned-result (& source))
      [(Err _) 1]
      [(Ok tokens)
        (let
          [cur (__tl_make-array i64 1)]
          [mark (reader.sp-node-pool-len)]
          (while (!=
            (reader.peek-spanned-tag (& tokens) (& cur))
            (token.tag-end))
            (match (reader.form-spanned-result (& tokens) (&mut cur))
              [(Err _) (return 1)]
              [(Ok form) (walk form 0 0)])
            (reader.sp-node-pool-truncate! mark))
          (cost.report "anchors" (* 32 1048576))
          0)])))