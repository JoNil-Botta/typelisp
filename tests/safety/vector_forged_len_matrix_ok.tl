;; Forged `len` values (-1, 0, huge) on a generated vector give defined
;; results: reads stay bounded by the backing and nothing touches memory
;; outside it (#10945).
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (count-items [v : (& v ivec.Vec)]) : i64
  (let
    [it (ivec.iterator v)]
    [count : i64 0]
    [done : bool false]
    (begin
      (while (not done)
        (match (ivec.next (&mut it))
          [(ivec.IterNext.Item _) (set! count (+ count 1))]
          [(ivec.IterNext.Done) (set! done true)]))
      count)))

(define (empty-reads [v : (&mut v ivec.Vec)] [forged : i64]) : i64
  (begin
    (set! v.len forged)
    (ivec.grow v)
    (+
      (if (= (ivec.get v 0 -5) -5)
        0
        1)
      (count-items v)
      (match (ivec.pop! v)
        [(ivec.Pop.Empty) 0]
        [(ivec.Pop.Ok _) 1]))))

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.with-capacity 2)]
    (begin
      (ivec.push! v 10)
      (ivec.push! v 20)
      ;; A huge length copies only the two real slots.
      (set! v.len 9223372036854775807)
      (ivec.grow (&mut v))
      (set! v.len 2)
      (let
        [kept : i64 (ivec.get (& v) 1 0)]
        ;; Negative and zero lengths read as empty; `grow` then keeps no slot.
        [bad : i64 (+ (empty-reads (&mut v) -1) (empty-reads (&mut v) 0))]
        (if (= bad 0)
          (+ 22 kept)
          1)))))