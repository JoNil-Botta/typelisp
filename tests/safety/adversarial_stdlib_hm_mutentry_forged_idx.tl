;; #7063 adversarial stdlib: a hand-built MutEntry with an index past capacity traps on set.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)

(define (main) : i64
  (let
    [m : imap.Map (imap.new)]
    (imap.insert-ref! (&mut m) 1 42)
    (imap.mut-entry-set! (imap.MutEntry (&mut m.slots) 1000 true 1 0) 5)
    42))