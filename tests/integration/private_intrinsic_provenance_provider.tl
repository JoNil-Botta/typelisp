;; Headerless imported module used to verify that caller-owned definitions
;; named like compiler-private intrinsics do not capture stdlib helpers called
;; through an imported provider.
(import stdlib.math)
(import stdlib.string)

(define (private-sqrt [value : f64]) : f64
  (math.f64-sqrt value))

(define (private-float-to-bits [value : f64]) : u64
  (math.f64-to-bits value))

(define (private-float-from-bits [bits : u64]) : f64
  (math.f64-from-bits bits))

(define (private-string-length [text : String]) : i64
  (string.string-length text))

(define (private-string-ref [text : String] [index : i64]) : char
  (string.string-ref text index))

(define (private-string-eq [left : String] [right : String]) : bool
  (string.eq left right))

(define (private-string-to-int [text : String]) : i64
  (string.>int text))