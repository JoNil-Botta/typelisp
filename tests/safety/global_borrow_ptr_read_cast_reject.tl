;; #11159: casting `(ptr-addr-of g.x)` inside `ptr-read` is not an immediate
;; `(ptr-read (ptr-addr-of place))` and must still count as a write (E0222).
(defstruct State
  (x i64)
  (y i64))

(define g : State
  (State 20 22))

(define (peek-via-cast) : i64
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of g.x) : (Ptr i64)))))

(define (add-y [r : (& r State)] [n : i64]) : i64
  (+ r.y n))

(define (main) : i64
  (add-y (& g) (peek-via-cast)))