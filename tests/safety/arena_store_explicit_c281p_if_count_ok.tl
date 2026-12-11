;; C281 precision: an explicit arena's array whose count is an `if` is fresh
;; there, so storing it into a global under a scratch arena is no escape.
(import stdlib.arena)

(define cache-arena : i64
  0)
(define cache : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (grow! [n : i64]) : unit
  (set!
    cache
    (in-arena
      (unsafe
        (arena.from-raw-handle cache-arena))
      (__tl_make-array
        i64
        (if (< n 8)
          8
          (* n 2))))))

(define (main) : i64
  (with-scratch (grow! 4))
  0)