;; A fixed array of lifetime-parameterized records can be borrowed as a shared
;; Slice (#8111); this row checks that the borrow keeps its owners' lifetimes.
(defstruct Item
  (:lifetimes source)
  (text (& source str)))

;; A mutable Slice cannot shorten the element lifetime: a write through it could
;; store a shorter-lived reference into the array. The pin fixes `source` to
;; the shorter `short` while the Slice borrow's own lifetime is free.
(define (count-mut
  [pin : (&mut q (Item source))]
  [items : (&mut r (Slice (Item source)))]) : i64
  (array-length items))

(define (bad) : i64
  (let
    [text : String "p"]
    [items : (Array (Item text) 1) (array (Item (& text)))]
    [short : String "q"]
    [one : (Item short) (Item (& short))]
    (count-mut (&mut one) (&mut items))))

(define (main) : i64
  0)