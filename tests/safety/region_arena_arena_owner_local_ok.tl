;; Migrated for D-C121: its arena was spelled like the caller lifetime `r`,
;; which is now rejected at entry, so it is renamed to `ar` together with the
;; uses that meant it (#9593). It pins that a local arena owner named `r` inside
;; an arena is an ordinary owner whose `(& r r)` borrows it; runs to 42.
;; The lambda's brand is a name of its own (#9098): spelled like the enclosing
;; arena `ar` it would be fixed to that arena and reject the fresh one.
(import stdlib.arena)

(define (probe [p : (& r i64)]) : i64
  (with-arena
    ar
    (let
      [f
        (lambda ([owner : (arena.Arena own)]) : i64
          (let
            [r : (arena.Arena own) owner]
            (begin
              (& r r)
              42)))]
      (f (arena.make)))))

(define (main) : i64
  (let
    [seed : i64 0]
    (probe (& seed))))