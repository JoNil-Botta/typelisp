;; #10929: pushing (in-arena s ...) inside (with-escape s ...) into an outer Vec must be rejected (E0205).
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (main) : i64
  (let
    [s (arena.make)]
    [v (in-arena s (svec.new))]
    (with-escape
      s
      (in-arena s (svec.push-ref! (&mut v) (string.int->string 123456789)))
      0)
    (svec.len (& v))))