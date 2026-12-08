;; #7063 adversarial stdlib: a channel of borrowed references is rejected.
(import stdlib.sync)
(import (sync.channel i64) as chi)
(import (sync.channel String) as chs)
(import (sync.mutex i64) as mi)
(import (sync.channel (& static str)) as chr)

(define (main) : i64
  42)