;; #9256: the `try` twin of `arena_atomic_owner_return_reject`. The error
;; payload is allocated in the function's own atomic arena owner; only the
;; early-exit boundary check on `try`'s error exit rejects it.
(import stdlib.arena)
(import stdlib.string)

(defenum TextResult
  (Ok i64)
  (Err String))

(define (inner) : TextResult
  (let
    [o (arena.make-atomic)]
    [r : TextResult (in-arena o (TextResult.Err (string.append "a" "b")))]
    ; Must fail: the propagated error is allocated in `o`.
    [n : i64 (try r)]
    (TextResult.Ok n)))

(define (main) : i64
  (match (inner)
    [(TextResult.Ok n) n]
    [(TextResult.Err s) (string.string-length (& s))]))