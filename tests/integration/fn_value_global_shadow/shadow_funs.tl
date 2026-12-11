;; Lowering classifies a bare name by this module's own binding, never by a
;; same-named declaration of a module imported earlier (#11529).
(define (directory [x : i64]) : i64
  (+ x 1))

(define (call-it [f : (-> i64 i64)]) : i64
  (f 41))

;; A function passed as a value is its closure descriptor, not a global load.
(define (fn-value) : i64
  (call-it directory))

(define (inc [x : i64]) : i64
  (+ x 1))

(define (twice [x : i64]) : i64
  (* x 2))

;; A function-typed global is loaded, not taken as a function descriptor.
(define handler : (-> i64 i64)
  inc)

(define (call-global) : i64
  (handler 41))

(define (pass-global) : i64
  (call-it handler))

(define (set-global) : i64
  (set! handler twice)
  (handler 21))

(defstruct Wide
  (a i64)
  (b i64)
  (c i64)
  (d i64))

(define (wide [x : i64]) : Wide
  (Wide x 0 0 1))

(define make-wide : (-> i64 Wide)
  wide)

;; A struct result is built in the caller's slot by an indirect call.
(define (slot-global) : i64
  (let
    [value : Wide (make-wide 41)]
    (+ value.a value.d)))

(define (lane [x : i64]) : i64
  (+ x 41))

(define (fill-lanes [out : (&mut out (__tl_dyn-array i64))]) : unit
  (foreach ([i : i64 0 8]) (set! (array-ref out i) (lane i))))

;; A foreach body inlines this module's helper.
(define (spmd-lane) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (fill-lanes (&mut out))
    (array-ref out 1)))

(defmacro (macro-lane [x : Expr]) : Expr
  `(lane ,x))