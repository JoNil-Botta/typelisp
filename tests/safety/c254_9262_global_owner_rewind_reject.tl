;; #9262: a module-global atomic arena never ends, so no lost worker can outlive
;; it: it cannot be rewound.
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (main) : i64
  (let
    [ph (arena.phase g-owner)]
    (arena.rewind-safe! ph)
    42))