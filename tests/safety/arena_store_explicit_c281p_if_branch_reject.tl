;; C281 precision: an `if` is fresh in an explicit arena only when both of its
;; branches are; a branch holding the caller's allocation still escapes.
(import stdlib.arena)

(define cache-arena : i64
  0)
(define cache : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (keep! [n : i64] [outside : (__tl_dyn-array i64)]) : unit
  (set!
    cache
    (in-arena
      (unsafe
        (arena.from-raw-handle cache-arena))
      (if (< n 8)
        (__tl_make-array i64 8)
        outside))))

(define (main) : i64
  (with-scratch (keep! 4 (__tl_make-array i64 2)))
  0)