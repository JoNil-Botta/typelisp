(import stdlib.crypto_aes256_ctr as ctr)

(define (main) : i64
  (let
    [counter : (Array u8 16) (make-array u8 16)]
    (ctr.increment-counter! (ptr-cast (ptr-addr-of counter) : (MutPtr u8)))
    42))