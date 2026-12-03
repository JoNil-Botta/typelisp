;; #8116 twin: two distinct lifetimes are each chosen from the resource.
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

(define (make-pair [l : (& x i64)] [r : (& y i64)]) : (Pair x y)
  (Pair l r))

(define (main) : i64
  (let
    [first : i64 20]
    (let
      [second : i64 22]
      (begin
        (with ([resource (make-pair (& first) (& second)) cleanup-pair]) unit)
        cleanup-observed))))