;; #11159: an immediate `(ptr-read (ptr-addr-of g.x))` reads `g` without
;; writing or letting its address escape, so calling it across `(& g)` is OK.
(defstruct State
  (x i64)
  (y i64))

(define g : State
  (State 20 22))

(define (peek-x) : i64
  (unsafe
    (ptr-read (ptr-addr-of g.x))))

(define (add-y [r : (& r State)] [n : i64]) : i64
  (+ r.y n))

(define (main) : i64
  (add-y (& g) (peek-x)))