;; A valid raw transfer for a distinct payload of the same size is rejected.
(import stdlib.sync)
(import (sync.mutex i64) as signed)
(import (sync.mutex u64) as unsigned)

(define (main) : i64
  (match (unsigned.create (cast 23 : u64))
    [(CreateErr _) 1]
    [(CreateOk mutex-owned)
      (with
        ([mutex mutex-owned unsigned.release])
        (let
          [words : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          (if (unsafe
            (unsigned.store-raw! (& mutex) (&mut words) 0))
            (with
              ([alias
                  (unsafe
                    (signed.load-raw (& words) 0))
                  signed.release])
              (with
                ([guard (signed.lock (& alias)) signed.unlock])
                (signed.get guard)))
            2)))]))