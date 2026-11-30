;; #9098: as callable_binder_arena_end_owned_result_reject, read before the
;; arena ends.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [o (arena.make-atomic)]
    [t
      (in-arena
        o
        (string.append "forty-two bytes of owner text, " "exactly so."))]
    [pick
      (lambda ([q : (& str)]) : (& str)
        q)]
    [view (pick (& t))]
    [n : i64 (string.string-length view)]
    (begin
      (arena.destroy-safe! o)
      n)))