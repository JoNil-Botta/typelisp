(import stdlib.fs_rooted_windows as rooted)

(define (duplicate [dir : rooted.Directory]) : i64
  (with
    ([first dir rooted.drop-directory])
    (with ([_copy first rooted.drop-directory]) 0)))

(define (main) : i64
  0)