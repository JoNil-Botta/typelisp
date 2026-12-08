;; Or-pattern alternatives binding the same type from different payload positions read the right slot.
(defenum E
  (A i64 u8)
  (B u8 i64))

(define (f [e : E]) : i64
  (match e
    [(or (A x _) (B _ x)) x]))

(define (main) : i64
  (+ (f (A 5 (cast 1 : u8))) (f (B (cast 2 : u8) 7))))