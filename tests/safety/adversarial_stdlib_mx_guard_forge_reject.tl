;; #7063 adversarial stdlib: safe code cannot forge a mutex Guard.
(import stdlib.sync)
(import (sync.channel i64) as chi)
(import (sync.channel String) as chs)
(import (sync.mutex i64) as mi)

(define (main) : i64
  (let
    [g : mi.Guard (mi.Guard (box 0))]
    (mi.get (& g))))