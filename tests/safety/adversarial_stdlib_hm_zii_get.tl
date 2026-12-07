;; #7063 adversarial stdlib: lookups on a zero-capacity map with a forged growth-limit miss cleanly.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)

(define (main) : i64
  (let
    [ms : (Array imap.Map 1) (make-array imap.Map 1)]
    (set! (array-ref ms 0).growth-limit 100)
    (+
      (imap.get-value-or (& (array-ref ms 0)) 5 40)
      (if (imap.contains? (& (array-ref ms 0)) 5)
        0
        2))))