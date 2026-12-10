;; Regression for #11149: opt 2/s scratch-reset must not free a non-SSA
;; loop-carried Box across the backedge after reassigning a tuple in the same function.
(extern (tl_arena_poison_enable) : unit)

(defstruct In
  (tag i64)
  (bx (Box i64)))

(define (take [b : (Box i64)]) : i64
  (deref b))

(define (take-t [x : (Tuple (Box i64) In)]) : i64
  (+ (take (tuple-ref x 0)) (take (tuple-ref x 1).bx)))

(define (f) : i64
  (let
    [b : (Box i64) (box 10)]
    [t : (Tuple (Box i64) In) (tuple (box 4) (In 3 (box 34)))]
    [acc : i64 (take-t t)]
    (set! t (tuple (box 31) (In 3 (box 11))))
    (let
      [i : i64 0]
      (while (< i 2)
        (+= i 1)
        (set! acc (+ acc (take b)))
        (set! b (box 36))))
    (+ acc (deref (tuple-ref t 0)))))

(define (main) : i64
  (tl_arena_poison_enable)
  (f))