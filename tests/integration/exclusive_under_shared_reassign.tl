;; #10326: reassigning `h.slot` writes the reference, not its referent, so a
;; live exclusive reborrow of the old referent stays usable, as in Rust.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [p : (&mut r i64)] [q : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    [inner (&mut (deref h.slot))]
    (set! h.slot q)
    (set! (deref inner) 40)
    (+ (deref inner) 2)))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    (exercise (&mut first) (&mut second))))