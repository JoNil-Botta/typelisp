;; #11159: binding `(ptr-addr-of g.x)` in a let before `ptr-read` lets the
;; address escape the immediate read and must still count as a write (E0222).
(defstruct State
  (x i64)
  (y i64))

(define g : State
  (State 20 22))

(define (peek-via-let) : i64
  (unsafe
    (let
      [p : (MutPtr i64) (ptr-addr-of g.x)]
      (ptr-read p))))

(define (add-y [r : (& r State)] [n : i64]) : i64
  (+ r.y n))

(define (main) : i64
  (add-y (& g) (peek-via-let)))