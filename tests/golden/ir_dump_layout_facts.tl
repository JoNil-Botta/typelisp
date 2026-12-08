;; IR dump routes optimize with the same layout facts as native compilation
;; (#9142). Nominal globals hold dynamic-array handles; the loops read them
;; under a guard, so LICM hoists their descriptor loads only when the
;; representation index knows the globals' stable words.
(import stdlib.vector)
(import (vector.vector i64) as i64vec)

(define (facts-zero-vec [n : i64]) : i64vec.Vec
  (i64vec.Vec (__tl_make-array i64 n) n))

(define (facts-ref [items : (& items i64vec.Vec)] [index : i64]) : i64
  (array-ref (i64vec.slots items) index))

(define (facts-set!
  [items : (&mut items i64vec.Vec)]
  [index : i64]
  [value : i64]) : unit
  (set! (array-ref (i64vec.slots-mut items) index) value))

(define facts-count : i64
  0)
(define facts-live : i64vec.Vec
  (facts-zero-vec 1))
(define facts-off : i64vec.Vec
  (facts-zero-vec 1))
(define facts-edge : i64vec.Vec
  (facts-zero-vec 1))

(define (facts-scan [label : i64]) : i64
  (let
    [block : i64 0]
    [hits : i64 0]
    (while (< block facts-count)
      (when
        (= (facts-ref (& facts-live) block) 1)
        (let
          [edge : i64 (facts-ref (& facts-off) block)]
          [end : i64 (facts-ref (& facts-off) (+ block 1))]
          [found : bool false]
          (while (and (< edge end) (not found))
            (let
              [pred : i64 (facts-ref (& facts-edge) edge)]
              (when
                (and (= (facts-ref (& facts-live) pred) 1) (>= pred label))
                (set! found true))
              (set! edge (+ edge 1))))
          (when found (set! hits (+ hits 1)))))
      (set! block (+ block 1)))
    hits))

(define (main) : i64
  (begin
    (set! facts-count 4)
    (set! facts-live (facts-zero-vec 4))
    (set! facts-off (facts-zero-vec 5))
    (set! facts-edge (facts-zero-vec 4))
    (let
      [i : i64 0]
      (while (< i 4)
        (facts-set! (&mut facts-live) i 1)
        (facts-set! (&mut facts-off) (+ i 1) (+ i 1))
        (facts-set! (&mut facts-edge) i (- 3 i))
        (set! i (+ i 1))))
    (facts-scan 1)))