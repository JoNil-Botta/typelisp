;; Structural reflection describes the shape beneath a value's outer lifetime
;; qualifiers. A Box, dynamic array or projected tuple made inside
;; `with-arena` is typed `(in r T)`, and an `(:invalidate r)` parameter is
;; typed `(Invalidate r T)`; the queries inspect `T` while `type-kind` still
;; names the outer qualifier and an extracted child keeps its own qualifiers.
;; Refs #8110.
(import stdlib.arena)
(import stdlib.comptime)
(import stdlib.io)

(defstruct Record
  (pair (Tuple (Box i64) i64)))

(defstruct Level
  (:lifetimes owner)
  (arena (arena.Arena owner))
  (score i64))

(define (unload [level : (Level r) (:invalidate r)]) : i64
  (let
    [score : i64 level.score]
    (arena.destroy-safe! level.arena)
    score))

(define (make-box [value : i64]) : (Box i64)
  (box value))

;; The #8110 reproducer: the size of a Box operand's element type.
(defmacro (element-size [value : Expr]) : i64
  (let
    [inner : Expr (box-element-type (comptime.expr-type value))]
    `(comptime (size-of (type ,inner)))))

(defmacro (box-kinds [value : Expr]) : Expr
  (let
    [ty : Expr (comptime.expr-type value)]
    (comptime.expr-string
      (comptime.string-append
        (type-kind ty)
        (comptime.string-append "/" (type-kind (box-element-type ty)))))))

(defmacro (array-shape [value : Expr]) : Expr
  (let
    [ty : Expr (comptime.expr-type value)]
    (comptime.expr-string
      (comptime.string-append
        (type-kind ty)
        (comptime.string-append
          "/"
          (comptime.string-append
            (type-kind (array-element-type ty))
            (if (array-dynamic? ty)
              "/dynamic"
              "/fixed")))))))

(defmacro (tuple-shape [value : Expr]) : Expr
  (let
    [ty : Expr (comptime.expr-type value)]
    (comptime.expr-string
      (comptime.string-append
        (type-kind ty)
        (comptime.string-append
          "/"
          (comptime.string-append
            (type-kind (tuple-element-type ty 0))
            (if (= (tuple-element-count ty) 2)
              "/2"
              "/?")))))))

(defmacro (invalidate-shape [f : Expr]) : Expr
  (let
    [param : Expr (function-param-type (comptime.expr-type f) 0)]
    (comptime.expr-string
      (comptime.string-append
        (type-kind param)
        (if (= (struct-field-count param) 2)
          "/2"
          "/?")))))

(define (main) : i64
  (io.println (invalidate-shape unload))
  (with-arena
    outer
    (let
      [outer-box : (Box i64) (box 7)]
      (with-arena
        scratch
        (let
          [boxed : (Box i64) (box 42)]
          [returned : (Box i64) (make-box 9)]
          [nested : (Box (Box i64)) (box (box 1))]
          [crossing : (Box (Box i64)) (box outer-box)]
          [items : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          [record : Record (Record (tuple (box 42) 1))]
          (io.println (box-kinds boxed))
          (io.println (box-kinds returned))
          (io.println (box-kinds nested))
          (io.println (box-kinds crossing))
          (io.println (array-shape items))
          (io.println (tuple-shape record.pair))
          ;; Exit 0 when the Box element is the 8-byte i64.
          (- (+ (element-size boxed) (element-size returned)) 16))))))