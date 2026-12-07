(module spmd_fixture)

(import stdlib.arena)
(import stdlib.math)
(import stdlib.comptime)

;; The consumer package exercises dependency-catalog selection after ordinary
;; qualified resolution chooses these physical source declarations. The three
;; result policies share one native dependency catalog and must stay byte-for-
;; byte equivalent to forced-source CTFE.
(defmacro (package-answer [F : type]) : i64
  (let
    [index : i64 0]
    [valid : bool true]
    [arity : i64 (function-param-count F)]
    (while (if valid
      (< index arity)
      false)
      (let
        [parameter : Expr (function-param-type F index)]
        (set! valid (string-eq (type-kind parameter) "ref")))
      (set! index (+ index 1)))
    (if valid
      `42
      `0)))

(defmacro (package-increment [value : i64]) : i64
  (let
    [increment : Expr `(+ ,value 1)]
    [value : Expr `"shadow"]
    [guard : bool
      (let
        [flag : bool (comptime.expr-string? value)]
        (if flag
          true
          false))]
    [out : i64 0]
    (set!
      out
      (+
        1
        (if guard
          41
          18)))
    (if (= out 42)
      increment
      `0)))

(defmacro (package-module) : Module
  `(begin
    (module fixture.generated)
    (define (answer) : i64
      41)
    (define (release [value : i64]) : unit
      (if (= value 0)
        unit
        unit))
    ;; A resource scope in the template itself, not only through an operand.
    (define (held-answer [held : i64]) : i64
      (with ([kept held release]) (- kept 1)))))

(defmacro (package-decls) : Decls
  `(begin
    (define (package-decl-answer) : i64
      40)
    (unsafe
      (define (package-unsafe-answer [value : i64]) : i64
        value))
    (define (package-decls-arena-answer [scope : arena.Arena] [value : i64]) : i64
      (in-arena scope (+ value 1)))))

;; A Decls macro whose template only splices its operands, so it compiles to a
;; native transformer. The consumer's `in-arena` body therefore reaches the
;; declaration-output conversion through the native route (#7918).
(defmacro (package-wrap-decl [head : Expr] [body : Expr]) : Decls
  `(define ,head : i64
    ,body))

;; The definition probe sees an empty operand list. Real literal operands leave
;; errors before and after the selected match arms untaken on both native and
;; forced-source dependency routes.
(defmacro (package-first [values : i64 ...]) : i64
  (cond
    [(= (comptime.expr-list-length values) 0)
      (comptime.comptime-error "package-first expects an operand")]
    [else
      (let
        [value : Expr (comptime.expr-list-nth values 0)]
        (match value
          [(comptime.Expr.Var _name)
            (comptime.comptime-error "package-first rejects identifiers")]
          [_
            (match value
              [(comptime.Expr.Int _number) value]
              [_
                (comptime.comptime-error
                  "package-first expects an integer literal")])]))]))

(defmacro (package-first-decls [values : i64 ...]) : Decls
  (if (= (comptime.expr-list-length values) 0)
    (comptime.comptime-error "package-first-decls expects an operand")
    (let
      [value : Expr (comptime.expr-list-nth values 0)]
      (match value
        [(comptime.Expr.Var _name)
          (comptime.comptime-error "package-first-decls rejects identifiers")]
        [_
          (match value
            [(comptime.Expr.Int _number)
              `(define (package-first-answer) : i64
                ,value)]
            [_
              (comptime.comptime-error
                "package-first-decls expects an integer literal")])]))))

;; Keep one intentionally unsupported producer shape in the catalog. Its first
;; native attempt learns the mapping-generation shell and its second call must
;; bypass both dispatch and host-session setup before deterministic source CTFE.
(defmacro (package-unsupported [value : Expr]) : Expr
  (match value
    [(comptime.Expr.If condition _ _) condition]
    [_ value]))

;; The producer cannot bind this nested callee pattern. Keep its shell and
;; interpreted expansion equivalent to the forced-source route. Refs #9341.
(defmacro (probe [value : Expr]) : Expr
  (match value
    [(comptime.Expr.Call (comptime.Expr.Var f) args) `(+ 1 2)]
    [_ `(+ 3 4)]))

(define package-cleanup-total : i64
  0)

(define (package-cleanup-add [value : i64]) : unit
  (set! package-cleanup-total (+ package-cleanup-total value)))

;; The output declares a type-level cleanup function beside its struct; the
;; consumer sees both. The field hook names a definition-site global, which
;; lowering must still root (#10508).
(defmacro (package-cleanup-decls) : Decls
  `(begin
    (defstruct PackageCleanup
      (:cleanup close-package-cleanup)
      (value i64 (:cleanup package-cleanup-add)))
    (define (drop-package-cleanup [owned : PackageCleanup]) : unit
      (close-package-cleanup owned))))

(define (helper [x : i64] [scale : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying uniform)
      (result varying)
      (index-param 0)))
  : i64
  (+ x scale))

(define (shifted [x : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying)
      (result varying)
      (index-param none)))
  : i64
  (+ x 5))

(define (positive? [x : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying)
      (result varying)
      (index-param 0)))
  : bool
  (> x 5))

(define (constant [_x : i64] [value : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying uniform)
      (result uniform)
      (index-param none)))
  : i64
  value)

(define (constant-i16 [_x : i16] [value : i16])
  (:spmd-callable
    (specialization
      (lanes 32)
      (args varying uniform)
      (result uniform)
      (index-param none)))
  : i16
  value)

(define (constant-u16 [_x : u16] [value : u16])
  (:spmd-callable
    (specialization
      (lanes 32)
      (args varying uniform)
      (result uniform)
      (index-param none)))
  : u16
  value)

(define (constant-i8 [_x : i8] [value : i8])
  (:spmd-callable
    (specialization
      (lanes 64)
      (args varying uniform)
      (result uniform)
      (index-param none)))
  : i8
  value)

(define (constant-u8 [_x : u8] [value : u8])
  (:spmd-callable
    (specialization
      (lanes 64)
      (args varying uniform)
      (result uniform)
      (index-param none)))
  : u8
  value)

(define (literal-constant [_x : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying)
      (result uniform)
      (index-param none)))
  : i64
  7)

(define (cast-constant [_x : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying)
      (result uniform)
      (index-param none)))
  : i64
  (cast 11 : i64))

(define (sink [_x : i64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying)
      (result unit)
      (index-param none)))
  : unit
  unit)

(define (add-f64 [x : f64] [scale : f64])
  (:spmd-callable
    (specialization
      (lanes 8)
      (args varying uniform)
      (result varying)
      (index-param none)))
  : f64
  (+ x scale))

(define (add-f32 [x : f32] [scale : f32])
  (:spmd-callable
    (specialization
      (lanes 16)
      (args varying uniform)
      (result varying)
      (index-param none)))
  : f32
  (+ x scale))

(define (ordinary-sine [x : f64]) : f64
  (math.f64-sin x))