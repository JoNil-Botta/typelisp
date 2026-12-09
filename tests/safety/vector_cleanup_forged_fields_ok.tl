;; Forged `len` and `capacity` on a cleanup-owning generated vector give
;; defined results: pushes keep the liveness map in step with the slots, and
;; consuming iteration and cleanup take only constructed elements (#10945).
(import stdlib.vector)

(define cleanup-total : i64
  0)

(define (record-cleanup [value : i64]) : unit
  (set! cleanup-total (+ cleanup-total value)))

(defstruct Token
  (:cleanup cleanup-token)
  (value i64 (:cleanup record-cleanup)))

(import (vector.vector Token) as tokens)

(define (step-count [iter : (&mut iter tokens.IntoIter)]) : i64
  (with
    ([step (tokens.into-next iter) tokens.cleanup-into-next])
    (match (& step)
      [(Done) 0]
      [(Item _) 1])))

(define (drain [v : tokens.Vec]) : i64
  (with
    ([iter (tokens.into-iterator v) tokens.cleanup-into-iter])
    (let
      [count : i64 0]
      [done : bool false]
      (begin
        (while (not done)
          (if (= (step-count (&mut iter)) 1)
            (set! count (+ count 1))
            (set! done true)))
        count))))

(define (forged [len : i64] [capacity : i64]) : i64
  (let
    [v : tokens.Vec (tokens.with-capacity 1)]
    (begin
      (tokens.push! v (Token 1))
      (set! v.capacity capacity)
      (tokens.push! v (Token 2))
      (set! v.len len)
      (drain v))))

(define (main) : i64
  (let
    ;; A huge length yields the two constructed tokens and stops; a negative
    ;; or zero length yields none and cleanup still drops both.
    [yielded : i64
      (+
        (forged 9223372036854775807 -1)
        (forged -1 0)
        (forged 0 9223372036854775807))]
    (if (= yielded 2)
      (+ 33 cleanup-total)
      1)))