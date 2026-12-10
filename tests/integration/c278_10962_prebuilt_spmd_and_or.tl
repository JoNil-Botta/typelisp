;; Stdlib functions whose top-level body uses `and` / `or` macros must export
;; compact SPMD bodies and run inside `foreach` against the prebuilt stdlib
;; sysroot (#10962).
(import stdlib.byte_reader as br)
(import stdlib.idna_unicode12 as idna)

(define (main) : i64
  (let
    [n : i64 13]
    [starts : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [cps : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [range-ok : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [scalar-ok : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    (set! (array-ref starts 0) -1)
    (set! (array-ref starts 1) 0)
    (set! (array-ref starts 2) 1)
    (set! (array-ref starts 3) 4)
    (set! (array-ref starts 4) 7)
    (set! (array-ref starts 5) 8)
    (set! (array-ref starts 6) 9)
    (set! (array-ref starts 7) 10)
    (set! (array-ref starts 8) 11)
    (set! (array-ref starts 9) 2)
    (set! (array-ref starts 10) 5)
    (set! (array-ref starts 11) 6)
    (set! (array-ref starts 12) -5)
    (set! (array-ref cps 0) -1)
    (set! (array-ref cps 1) 0)
    (set! (array-ref cps 2) 65)
    (set! (array-ref cps 3) 55295)
    (set! (array-ref cps 4) 55296)
    (set! (array-ref cps 5) 56000)
    (set! (array-ref cps 6) 57343)
    (set! (array-ref cps 7) 57344)
    (set! (array-ref cps 8) 1114111)
    (set! (array-ref cps 9) 1114112)
    (set! (array-ref cps 10) 128)
    (set! (array-ref cps 11) 8364)
    (set! (array-ref cps 12) 2000000)
    (foreach
      ([i : i64 0 n])
      (begin
        (set!
          (array-ref range-ok i)
          (if (br.range-present? 10 (array-ref starts i) 3)
            1
            0))
        (set!
          (array-ref scalar-ok i)
          (if (idna.valid-scalar? (array-ref cps i))
            1
            0))))
    (let
      [i : i64 0]
      (while (< i n)
        (let
          [want-range : i64
            (if (br.range-present? 10 (array-ref starts i) 3)
              1
              0)]
          [want-scalar : i64
            (if (idna.valid-scalar? (array-ref cps i))
              1
              0)]
          (when (!= (array-ref range-ok i) want-range) (return (+ 1 i)))
          (when (!= (array-ref scalar-ok i) want-scalar) (return (+ 20 i))))
        (set! i (+ i 1))))
    42))