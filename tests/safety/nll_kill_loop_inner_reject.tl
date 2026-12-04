;; #10397: no overwrite of h.slot: the loop's reborrow still conflicts with the write after the loop.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    [inner (&mut (deref h.slot))]
    [i 0]
    (begin
      (while (< i 3)
        (begin
          (set! inner (&mut (deref h.slot)))
          (set! i (+ i 1))))
      (set! (deref h.slot) 2)
      (set! (deref inner) 1)
      0)))

(define (main) : i64
  0)