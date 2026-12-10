;; macro_decls_operand_define_nested.tl - declaration syntax in a macro
;; operand is expanded once spliced, with its binders in scope (#11151): next
;; to nested declaration macros in the output, and under a macro that reads
;; the operand's structure.
(import stdlib.comptime)

(defmacro (fz-decl [d : Expr]) : Decls
  d)

(defmacro (gen-b) : Decls
  `(define (b0 [k : i64]) : i64
    (let
      [j : i64 k]
      (when (< j 0) (set! j 2))
      j)))

(defmacro (fz-with [d : Expr]) : Decls
  `(begin
    ,d
    (gen-b)
    (fz-decl
      (define (c0) : i64
        5))))

;; Reads the operand: `(define SIG : TYPE BODY)` has four arguments.
(defmacro (twin [d : Expr]) : Decls
  `(begin
    ,d
    (define (twin-n) : i64
      ,(comptime.expr-int
        (comptime.expr-list-length (comptime.expr-call-args d))))))

(fz-with
  (define (a1 [k : i64]) : i64
    (let
      [j : i64 k]
      (unless (> j 0) (set! j 2))
      j)))

(twin
  (define (t1 [k : i64]) : i64
    (let
      [j : i64 k]
      (when (< j 0) (set! j 2))
      j)))

(define (main) : i64
  (+ (a1 1) (c0) (* 10 (b0 3)) (* 20 (t1 2)) (* 30 (twin-n))))