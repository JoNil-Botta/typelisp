;; Tail calls whose arguments are phis of the caller's own parameters, in
;; swapped order, with stack-passed (overflow) arguments or a float argument.
;; Such arguments are memory-rule call arguments. They stay out of their
;; source parameter's coalesce class, so each phi copies the parameter into
;; the argument's own frame slot at the end of its predecessor block, before
;; the call is marshalled. Marshalling then reads only those slots, so the
;; parameters may keep their incoming-register pins: writing an argument
;; register cannot clobber a value marshalling still has to read (#8906).
(define (leaf7
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [g : i64]) : i64
  (if (< a 0)
    (leaf7 (- 0 a) b c d e f g)
    (+ (* 3 a) (+ b (+ c (+ d (+ e (+ f g))))))))

(define (swap7 [a : i64] [b : i64] [k : i64]) : i64
  (if (> k 5)
    (swap7 b a (- k 1))
    (leaf7 b a 0 0 0 0 (- k k))))

(define (leaf-f [a : i64] [b : i64] [s : f64]) : i64
  (if (< a 0)
    (leaf-f (- 0 a) b s)
    (+ (* 3 a) (+ b (cast s : i64)))))

(define (swap-f [a : i64] [b : i64] [k : i64]) : i64
  (if (> k 5)
    (swap-f b a (- k 1))
    (leaf-f b a (cast k : f64))))

;; The self tail calls swap a and b once per step, so the forwarded a and b
;; are loop phis. swap7: leaf7(10, 7, 0, ...) = 37 either way.
;; swap-f 7 10 6 ends in leaf-f(7, 10, 5.0) = 36.
(define (main) : i64
  (if (and
    (= (swap7 7 10 0) 37)
    (= (swap7 7 10 7) 37)
    (= (swap-f 7 10 0) 37)
    (= (swap-f 7 10 6) 36))
    42
    1))