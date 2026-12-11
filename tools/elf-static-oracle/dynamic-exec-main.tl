;; The TypeLisp half of the dynamic ET_EXEC oracle (C282), compiled in the
;; executable code model against the prebuilt stdlib archive, whose jump tables
;; hold 32-bit absolute addresses: the C runtime calls this `main`, which
;; calls libm's `cos` and indexes an array, so the abort row table is linked.
(import stdlib.io)

(extern (cos [x : f64]) : f64)

(define (pick [values : (Array i64 3)] [index : i64]) : i64
  (array-ref values index))

(define (main) : i64
  (let
    [index : i64 (cast (* (cos 0.0) 2.0) : i64)]
    (io.println "typelisp exec: {}" (pick (array 7 11 42) index))
    42))