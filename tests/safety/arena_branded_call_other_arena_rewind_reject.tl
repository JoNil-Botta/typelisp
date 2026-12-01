;; #9256: why the cross-arena call stays unrepresented. `text` is allocated in
;; a phase of `a`, the call binds `r` to arena `b`, so `kept` names `b` alone
;; and the rewind's end by brand does not reach it. A rewind ends no lender
;; loan either (a phase is not a lender yet), so with the call represented
;; this use of rewound storage would be accepted.
(import stdlib.arena)
(import stdlib.string)

(define (keep [_o : (& x (arena.Arena r))] [t : (in r String)]) : (in r String)
  t)

(define (main) : i64
  (let
    [a (arena.make)]
    [b (arena.make)]
    [phase (arena.phase a)]
    [text (in-arena a (string.append "a" "b"))]
    [kept (keep (& b) text)]
    (begin
      (arena.rewind-safe! phase)
      (string.string-length kept))))