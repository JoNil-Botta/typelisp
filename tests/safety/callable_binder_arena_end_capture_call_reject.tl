;; #9098: a closure that captures arena data cannot be called after the arena
;; ends, whatever lifetimes its own parameters choose.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [o (arena.make-atomic)]
    [t (in-arena o (string.append "owner" "-text"))]
    [len
      (lambda ([q : (& i64)]) : i64
        (+ (deref q) (string.string-length t)))]
    [one : i64 1]
    (begin
      (arena.destroy-safe! o)
      (len (& one)))))