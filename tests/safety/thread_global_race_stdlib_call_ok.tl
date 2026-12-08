;; Spawned tasks may safely call synchronized stdlib helpers whose internal
;; implementation updates lock/atomic-protected stdlib globals (such as
;; `stdlib.crypto_secret/secret-generation`).
(import stdlib.crypto_secret as secret)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (worker) : i64
  (with
    ([s (secret.fixed-zero (secret.Secret32)) secret.close-fixed])
    (if (= (secret.fixed-length (& s)) 32)
      42
      1)))

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (worker)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))