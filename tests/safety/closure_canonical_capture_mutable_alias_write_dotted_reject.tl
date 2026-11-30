;; #9097: a `&mut`-capturing closure is aliased (SPEC 3.10.4); the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (store [p : (& keep i64)] [b : (&mut holder (RefBox keep))]) : unit
  (let
    [put
      (lambda ([q : (& keep i64)]) : unit
        (set! b.value q))]
    (let
      [alias put]
      (alias p))))

(define (main) : i64
  0)