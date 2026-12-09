;; #10946: a zero-capacity i64 map with a forged growth-limit grows before its first insert.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)

(define (main) : i64
  (let
    [ms : (Array imap.Map 1) (make-array imap.Map 1)]
    (set! (array-ref ms 0).growth-limit 100)
    (imap.insert-ref! (&mut (array-ref ms 0)) 123456789 42)
    (imap.get-value-or (& (array-ref ms 0)) 123456789 0)))