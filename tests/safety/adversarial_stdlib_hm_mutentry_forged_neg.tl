;; #7063 adversarial stdlib: a hand-built MutEntry with index -1 traps on read.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)

(define (main) : i64
  (let
    [m : imap.Map (imap.new)]
    (imap.insert-ref! (&mut m) 1 42)
    (imap.mut-entry-value-or (& (imap.MutEntry (&mut m.slots) -1 true 1 0)) 5)))