;; #10291: passing `x` reborrows `*x` exclusively, which reaches what the
;; `&mut` in `*x` reaches (Rust E0499): `poke` writes the place `inner`
;; reborrows, through a second exclusive reference.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (poke [h : (&mut a (Holder r))]) : unit
  (set! (deref h.slot) 7))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    (poke x)
    (set! (deref inner) (+ (deref inner) 100))
    (deref inner)))

(define (main) : i64
  0)