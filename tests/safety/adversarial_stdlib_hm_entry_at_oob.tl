;; #7063 adversarial stdlib: map entry-at returns EntryNone at -1, capacity and i64-max.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)

(define (main) : i64
  (let
    [m : imap.Map (imap.new)]
    (imap.insert-ref! (&mut m) 1 42)
    (+
      (imap.entry-value-or (imap.entry-at (& m) -1) 0)
      (imap.entry-value-or (imap.entry-at (& m) 4) 0)
      (imap.entry-value-or (imap.entry-at (& m) 9223372036854775807) 0)
      (imap.entry-value-or
        (imap.entry-at (& m) (imap.next-occupied (& m) -9223372036854775808))
        0))))