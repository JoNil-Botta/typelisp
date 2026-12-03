;; An issued handle token cannot grant access to the guarded payload.
(import stdlib.sync)
(import (sync.mutex i64) as mutex_i64)

(define (main) : i64
  (match (mutex_i64.create 7)
    [(CreateErr _) 1]
    [(CreateOk mutex-owned)
      (with
        ([mutex mutex-owned mutex_i64.release])
        (let
          [words : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          (if (unsafe
            (mutex_i64.store-raw! (& mutex) (&mut words) 0))
            (let
              [token : (Box i64)
                (unsafe
                  (sync.mutex-token-at (array-ref words 0)))]
              (unsafe
                (sync.mutex-guard-payload (mutex_i64.family) (& token))))
            2)))]))