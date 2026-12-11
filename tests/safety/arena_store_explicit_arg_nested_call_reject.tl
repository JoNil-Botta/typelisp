;; Inside an `in-arena` over an arena with no region, an explicit call's
;; argument exempts only that call's own mutable borrow. A nested call in the
;; argument stores the caller's allocation through `&mut names`: rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define facts-arena : i64
  0)
(define names : svec.Vec
  (svec.new))

(define (push-count [v : (&mut svec.Vec)] [s : String]) : i64
  (svec.push-ref! v s)
  1)

(define (keep [x : i64]) : i64
  x)

(define (add-fact) : unit
  (let
    [name : String (string.int->string 1234567)]
    (in-arena
      (unsafe
        (arena.from-raw-handle facts-arena))
      (keep (+ (push-count (&mut names) name) 0)))
    unit))

(define (main) : i64
  (with-arena phase (add-fact))
  (svec.len (& names)))