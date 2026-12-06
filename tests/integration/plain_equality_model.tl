(defstruct Payload
  (a i64)
  (b i64)
  (c i64))

(defenum Wrapped
  (Value Payload)
  (Empty))

(define (wrap [n : i64]) : Wrapped
  (Value (Payload 1 2 n)))