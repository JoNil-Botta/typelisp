;; #7063 adversarial stdlib: 10000 insert/remove pairs keep the probe loop bounded.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)
(import stdlib.iterator)

(define (main) : i64
  (let
    [m : imap.Map (imap.with-capacity 8)]
    (for [i (iterator.range 0 10000)]
      (imap.insert-ref! (&mut m) i i)
      (imap.remove-ref! (&mut m) i))
    (imap.insert-ref! (&mut m) 5 42)
    (imap.get-value-or (& m) 5 0)))