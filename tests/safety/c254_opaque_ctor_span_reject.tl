;; #11145: E0221 opaque-constructor errors point at the offending constructor
;; call, not the enclosing let.
(import stdlib.arena)

(define (main) : i64
  (let
    [acc : i64 0]
    (set! acc 1)
    (set! acc (arena.raw-handle (arena.Arena 12345)))
    acc))