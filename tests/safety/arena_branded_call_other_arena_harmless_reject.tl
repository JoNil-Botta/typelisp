;; #9256, still open: the harmless twin of `arena_branded_call_other_arena_reject`.
;; The call binds `r` to arena `b` and takes a value of arena `a`; the result is
;; read before either arena is destroyed, so no storage is used after its
;; arena ends. The ownership graph sees first-class arena values only through
;; their brands and does not represent this call, so it is rejected with the
;; unsound one. It becomes a run-exit row (42) once first-class arenas are
;; tracked by identity.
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