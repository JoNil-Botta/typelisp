;; Regression for #11149: smaller branch reproducer where the reassigned tuple
;; branch is not taken, yet keeps the function non-SSA; with arena poisoning on,
;; the while loop's Box `b` must stay live across the backedge.
(extern (tl_arena_poison_enable) : unit)

(defstruct In
  (tag i64)
  (bx (Box i64)))

(define (take [b : (Box i64)]) : i64
  (deref b))

(define (take-in [x : In]) : i64
  (+ x.tag (deref x.bx)))

(define (take-t [x : (Tuple (Box i64) In)]) : i64
  (+ (take (tuple-ref x 0)) (take-in (tuple-ref x 1))))

(define (f [k : i64]) : i64
  (let
    [b : (Box i64) (box 1)]
    [t : (Tuple (Box i64) In) (tuple (box 1) (In 3 (box 1)))]
    [acc : i64 0]
    (when
      (< k 0)
      (set! acc (+ acc (take-t t)))
      (set! t (tuple (box 1) (In 3 (box 1)))))
    (let
      [i : i64 0]
      (while (< i 2)
        (+= i 1)
        (set! acc (+ acc (take b)))
        (set! b (box 1))))
    acc))

(define (main) : i64
  (tl_arena_poison_enable)
  (f 0))