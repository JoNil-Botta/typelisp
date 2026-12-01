;; #9256, still open: the harmless twin of `arena_branded_call_other_arena_reject`.
;; The call binds `r` to arena `b` and takes a value of arena `a`; the result is
;; read before either arena is destroyed, so no storage is used after its
;; arena ends. With the call represented the ownership graph accepts this
;; program by the arenas' identity (inline test `arena-lender-owner-loans`),
;; but it would also accept the same call followed by a rewind of the value's
;; phase (`arena_branded_call_other_arena_rewind_reject`), so typing still does
;; not represent the call and this row is rejected with the unsound one. It
;; becomes a run-exit row (42) once phases are lenders.
(import stdlib.arena)
(import stdlib.string)

(define (keep [_o : (& x (arena.Arena r))] [t : (in r String)]) : (in r String)
  t)

(define (main) : i64
  (let
    [a (arena.make)]
    [b (arena.make)]
    [text (in-arena a (string.append "a" "b"))]
    [kept (keep (& b) text)]
    [n : i64 (string.string-length kept)]
    (begin
      (arena.destroy-safe! a)
      (arena.destroy-safe! b)
      (+ n 40))))