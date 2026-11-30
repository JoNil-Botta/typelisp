;; #9097: a local closure inside an immediately called lambda; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

;; Only written: the lint does not count a field write as a use.
;; lint-allow: unused-variable
(define (store [p : (& keep i64)] [b : (&mut holder (RefBox keep))]) : unit
  ((lambda () : unit
      (let
        [put
          (lambda ([q : (& keep i64)]) : unit
            (set! b.value q))]
        (put p)))))

(define (main) : i64
  (let
    [value : i64 42]
    [other : i64 1]
    [cell (RefBox (& other))]
    (store (& value) (&mut cell))
    (deref cell.value)))