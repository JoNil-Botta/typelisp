;; #10397: an overwrite in one match arm only kills on that arm's path.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Node
  (:lifetimes r)
  (v i64))

(defstruct Two
  (:lifetimes r)
  (a (&mut r i64))
  (b (&mut r i64)))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    [inner (&mut (deref h.slot))]
    (begin
      (match c
        [true (set! h.slot q)]
        [false unit])
      (set! (deref h.slot) 2)
      (set! (deref inner) 3)
      0)))

(define (main) : i64
  0)