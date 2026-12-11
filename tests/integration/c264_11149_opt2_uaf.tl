;; Regression for #11149 at --opt-level 0, 1, 2, run with arena poisoning:
;; loop-carried non-SSA Boxes stay live across the backedge (single-block
;; rotated loop or multi-block conditional loop); a premature free poisons them.
(extern (tl_arena_poison_enable) : unit)

(defstruct In
  (tag i64)
  (bx (Box i64)))

(define (take [b : (Box i64)]) : i64
  (deref b))

(define (take-in [x : In]) : i64
  (+ x.tag (deref x.bx)))

(define (take-t [x : (Tuple (Box i64) In)]) : i64
  (+ (take (tuple-ref x 0)) (take (tuple-ref x 1).bx)))

(define (take-t2 [x : (Tuple (Box i64) In)]) : i64
  (+ (take (tuple-ref x 0)) (take-in (tuple-ref x 1))))

(define (repro-reassigned) : i64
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

(define (repro-branch [k : i64]) : i64
  (let
    [b : (Box i64) (box 1)]
    [t : (Tuple (Box i64) In) (tuple (box 1) (In 3 (box 1)))]
    [acc : i64 0]
    (when
      (< k 0)
      (set! acc (+ acc (take-t2 t)))
      (set! t (tuple (box 1) (In 3 (box 1)))))
    (let
      [i : i64 0]
      (while (< i 2)
        (+= i 1)
        (set! acc (+ acc (take b)))
        (set! b (box 1))))
    acc))

(define (repro-multiblock [k : i64]) : i64
  (let
    [b : (Box i64) (box 5)]
    [t : (Tuple (Box i64) In) (tuple (box 1) (In 3 (box 1)))]
    [acc : i64 0]
    (when
      (< k 0)
      (set! acc (+ acc (take-t2 t)))
      (set! t (tuple (box 1) (In 3 (box 1)))))
    (let
      [i : i64 0]
      (while (< i 4)
        (if (= (% i 2) 0)
          (set! b (box (+ i 7)))
          (set! acc (+ acc (deref b))))
        (+= i 1)))
    acc))

(define (repro-nested-latch [n : i64] [m : i64]) : i64
  (let
    [i : i64 0]
    [acc : i64 0]
    (while (< i n)
      (+= i 1)
      (let
        [p : (Box i64) (box (+ i 40))]
        [j : i64 0]
        (while (< j m)
          (set! (deref p) (+ (deref p) i))
          (set! acc (+ acc (deref p)))
          (+= j 1))))
    acc))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a : i64 (repro-reassigned)]
    [b : i64 (repro-branch 0)]
    [c : i64 (repro-multiblock 0)]
    [d : i64 (repro-nested-latch 2 2)]
    (cond [(!= a 115) 1] [(!= b 2) 2] [(!= c 16) 3] [(!= d 175) 4] [else 42])))