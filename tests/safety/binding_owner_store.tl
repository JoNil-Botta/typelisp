(defenum Entry
  (Text String)
  (Vacant))

(define current : Entry
  (Text "borrowed"))

(define (clear) : unit
  (set! current (Vacant)))