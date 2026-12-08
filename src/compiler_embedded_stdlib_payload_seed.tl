;; Payload-free test placeholder. Inline-test harnesses use explicit source
;; roots instead of recompressing the compiler payload for every file.
(define compiler-embedded-stdlib-payload-seed-empty : (__tl_dyn-array u8)
  (__tl_make-array u8 0))

;; No suffix names a payload buffer: the query answers `missing`.
(defmacro (compiler-embedded-stdlib-payload-define-query
  [_consume : Expr]
  [query-type : Expr]
  [answer-type : Expr]
  [missing : Expr]) : Decls
  `(begin
    (define (compiler-embedded-stdlib-payload-query
      [_suffix : (& str)]
      [_query : ,query-type]) : ,answer-type
      ,missing)))

(defmacro (compiler-embedded-stdlib-payload-with-dictionary [consume : Expr]) : Expr
  `(,consume
    (&
      compiler_embedded_stdlib_payload_seed.compiler-embedded-stdlib-payload-seed-empty)))

(define (compiler-embedded-stdlib-payload-suffix-count) : i64
  0)

(define (compiler-embedded-stdlib-payload-suffix-at [_index : i64]) : String
  "")