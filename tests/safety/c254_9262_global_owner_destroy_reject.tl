;; #9262: a module-global atomic arena never ends, so no lost worker can outlive
;; it: it cannot be destroyed.
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (main) : i64
  (begin
    (arena.destroy-safe! g-owner)
    42))