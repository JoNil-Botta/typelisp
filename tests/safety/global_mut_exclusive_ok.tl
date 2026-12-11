;; #11464: a live `&mut` of a global excludes reads of that global only.
;; Reading another global, re-reading through the `&mut` itself, reading after
;; its last use, and reading while only a shared borrow is live all stay legal,
;; as does a later argument's read before the `&mut` argument is used
;; (two-phase, like `(store! (&mut x) x)` for a local).
(define counts : (Array i64 4)
  (array 1 2 3 4))
(define other : i64
  10)

(define (rd) : i64
  (array-ref counts 0))

(define (rd-other) : i64
  other)

(define (bump-other [m : (&mut i64)]) : unit
  (set! (deref m) (+ (deref m) (rd-other))))

(define (store! [m : (&mut i64)] [v : i64]) : unit
  (set! (deref m) (+ v 1)))

(define (main) : i64
  (bump-other (&mut (array-ref counts 0)))
  (store! (&mut (array-ref counts 3)) (rd))
  (let
    [m (&mut (array-ref counts 1))]
    (set! (deref m) (+ (deref m) (rd-other)))
    (let
      [after (rd)]
      [r (& (array-ref counts 2))]
      [shared (rd)]
      (+ (deref r) (+ after (+ shared (array-ref counts 3)))))))