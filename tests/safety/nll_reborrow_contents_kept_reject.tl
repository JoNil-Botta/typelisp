;; #10397: the loan of zr stored into p's referent stays in cur's current value when c is false, so the reborrow t of cur reaches it and the write to zr conflicts.
(defstruct Node
  (:lifetimes a)
  (field (&mut a i64)))

(define (f
  [p : (&mut r (Node a))]
  [q : (&mut r (Node a))]
  [zr : (&mut a i64)]
  [c : bool]) : i64
  (let
    [cur p]
    (begin
      (set! (deref cur).field (&mut (deref zr)))
      (when c (set! cur q))
      (set! (deref zr) 5)
      (let
        [t (&mut (deref cur))]
        (begin
          (set! (deref (deref t).field) 1)
          0)))))

(define (main) : i64
  0)