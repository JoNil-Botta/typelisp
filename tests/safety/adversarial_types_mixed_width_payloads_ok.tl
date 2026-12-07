;; Mixed-width variant payloads read back with their own sign and width at every opt level.
(defenum E
  (A u8)
  (B i64)
  (C (Tuple i32 i32))
  (D)
  (F u16))

(define (f [e : E]) : i64
  (match e
    [(A x) (cast x : i64)]
    [(B x) x]
    [(C (tuple a b)) (cast (+ a b) : i64)]
    [D 1]
    [(F x) (cast x : i64)]))

(define (main) : i64
  (+
    (f (A (cast 255 : u8)))
    (+
      (f (B -230))
      (+
        (f (C (tuple (cast 2 : i32) (cast 3 : i32))))
        (+ (f D) (f (F (cast 4 : u16))))))))