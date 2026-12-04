;; #10397: inner keeps its first referent q when c is false, so the reborrow t of inner keeps q's loan and the write to q conflicts (Rust E0506).
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (keep [x : (&mut r i64)]) : (&mut r i64)
  x)

(define (put [x : (&mut r i64)]) : unit
  (set! (deref x) 1))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [c : bool]) : i64
  (let
    [h (Holder p)]
    [inner (&mut (deref q))]
    (begin
      (when c (set! inner (&mut (deref h.slot))))
      (let
        [t (&mut (deref inner))]
        (begin
          (set! (deref q) 5)
          (put t)
          0)))))

(define (main) : i64
  0)