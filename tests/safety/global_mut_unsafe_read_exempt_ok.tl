;; #11464: the deliberate `unsafe` exemption. Deriving a raw pointer from a
;; global (here `ptr-addr-of x`) inside `unsafe` takes its address rather than
;; reading it safely, so it is accepted while a `&mut` of the global is live;
;; what the pointer is used for is the `unsafe` author's responsibility.
(define x : i64
  5)

(define (rd) : i64
  (unsafe
    (ptr-read (ptr-addr-of x))))

(define (bump [m : (&mut i64)]) : unit
  (set! (deref m) (+ (rd) 1)))

(define (main) : i64
  (bump (&mut x))
  x)