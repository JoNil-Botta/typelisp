;; #8116 negative twin, a known limitation: a cleanup that repeats one
;; lifetime is rejected for a resource borrowing two distinct locals.
;; Shortening both to a common lifetime would be sound, as an ordinary call
;; coerces its argument, but `with` compares the instantiated resource type
;; for exact equality.
(define cleanup-observed : i64
  0)

(define (read-left [view : (& a i64)]) : unit
  (set! cleanup-observed (+ cleanup-observed (deref view))))

(define (read-right [view : (& b i64)]) : unit
  (set! cleanup-observed (+ cleanup-observed (deref view))))

(defstruct Pair
  (:lifetimes a b)
  (:cleanup cleanup-pair)
  (left (& a i64) (:cleanup read-left))
  (right (& b i64) (:cleanup read-right)))

(define (close-same [pair : (Pair same same)]) : unit
  (cleanup-pair pair))

(define (make-pair [l : (& x i64)] [r : (& y i64)]) : (Pair x y)
  (Pair l r))

(define (main) : i64
  (let
    [first : i64 20]
    (let
      [second : i64 22]
      (begin
        (with ([resource (make-pair (& first) (& second)) close-same]) unit)
        cleanup-observed))))