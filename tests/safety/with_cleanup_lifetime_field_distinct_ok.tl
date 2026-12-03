;; #8116 twin: a field's cleanup hook spells its lifetime unlike the field
;; type; the hook's lifetime is chosen from the field.
(define cleanup-observed : i64
  0)

(define (read-on-close [view : (& owner i64)]) : unit
  (set! cleanup-observed (+ cleanup-observed (deref view))))

(defstruct Pair
  (:lifetimes a b)
  (:cleanup cleanup-pair)
  (left (& a i64) (:cleanup read-on-close))
  (right (& b i64) (:cleanup read-on-close)))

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