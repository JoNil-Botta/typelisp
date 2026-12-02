(define (read-number [number : (& i64)]) : i64
  (deref number))

(define (escape [number : i64]) : (Tuple (-> (& number i64) i64) (& number i64))
  (tuple read-number (& number)))

(define (main) : i64
  0)