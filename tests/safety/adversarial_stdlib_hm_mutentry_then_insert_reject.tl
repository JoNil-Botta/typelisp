;; #7063 adversarial stdlib: map insert while a MutEntry is live is rejected.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)

(define (main) : i64
  (let
    [m : imap.Map (imap.new)]
    (imap.insert-ref! (&mut m) 1 1)
    (let
      [e (imap.get-mut-entry (&mut m) 1)]
      (imap.insert-ref! (&mut m) 2 2)
      (imap.mut-entry-set! e 5))
    42))