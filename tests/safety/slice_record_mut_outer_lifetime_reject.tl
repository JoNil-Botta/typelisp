;; A fixed array of lifetime-parameterized records borrowed as a mutable Slice
;; keeps its reference lifetime: the borrow of `items` cannot be passed where
;; the formal requires the element lifetime `text`.
(defstruct Item
  (:lifetimes source)
  (text (& source str)))

(define (count-mut [items : (&mut source (Slice (Item source)))]) : i64
  (array-length items))

(define (bad) : i64
  (let
    [text : String "p"]
    [items : (Array (Item text) 1) (array (Item (& text)))]
    (count-mut (&mut items))))

(define (main) : i64
  0)