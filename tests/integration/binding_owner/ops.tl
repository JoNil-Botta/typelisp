(define (step [x : i64]) : i64
  (+ x 1))

(define (twice [x : i64]) : i64
  (* x 2))

(define (invoke [f : (-> i64 i64)]) : i64
  (f 41))

(define (run) : i64
  (invoke step))

(define callback : (-> i64 i64)
  step)

(defstruct Triple
  (a i64)
  (b i64)
  (c i64))

(define (triple [x : i64]) : Triple
  (Triple x x x))

(define produce : (-> i64 Triple)
  triple)

(define (check-cells) : i64
  (when (!= (invoke callback) 42) (return 1))
  (set! callback twice)
  (when (!= (callback 21) 42) (return 2))
  (let
    [t : Triple (produce 14)]
    (+ t.a t.b t.c)))