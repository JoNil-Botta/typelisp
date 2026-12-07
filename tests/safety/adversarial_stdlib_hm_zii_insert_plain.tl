;; #7063 adversarial stdlib: a zero-initialised i64 map grows on its first insert.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)

(define (main) : i64
  (let
    [ms : (Array imap.Map 1) (make-array imap.Map 1)]
    (imap.insert-ref! (&mut (array-ref ms 0)) 1 41)
    (imap.insert-ref! (&mut (array-ref ms 0)) 2 1)
    (+
      (imap.get-value-or (& (array-ref ms 0)) 1 0)
      (imap.get-value-or (& (array-ref ms 0)) 2 0))))