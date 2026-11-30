;; #9256: a function cannot return a value allocated in its own atomic arena
;; owner. Only the early-exit boundary check rejects this: the exit-flow check
;; exempts an active atomic owner, and the ownership graph tracks no first-class
;; arena by identity yet, so this row keeps that check from being deleted as
;; redundant.
(import stdlib.arena)
(import stdlib.string)

(define (leak) : String
  (let
    [o (arena.make-atomic)]
    ; Must fail: the result is allocated in `o`, which the caller cannot name.
    (return (in-arena o (string.append "a" "b")))))

(define (main) : i64
  (string.string-length (leak)))