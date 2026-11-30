;; #9536 control: a write through `(deref x)` of an arena-branded
;; `(in r (&mut r T))` parameter that is read back stays unsupported. Reading
;; the parameter as the reference itself in place would let more shapes reach
;; a write that is not checked against live borrows (#10290), so this fails
;; closed until that check exists.
(import stdlib.arena)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (begin
    (set! (deref x) (+ (deref x) 1))
    (let
      [read : i64 (deref x)]
      (arena.destroy-safe! owner)
      read)))

(define (main) : i64
  0)