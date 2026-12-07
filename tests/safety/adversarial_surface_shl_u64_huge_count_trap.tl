;; A u64 count of 2^63 is not reinterpreted as a small or negative count.
(define g : u64
  0)

(define (main) : i64
  (set! g (shl (cast 1 : u64) 63))
  (shl 1 g))