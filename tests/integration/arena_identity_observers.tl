(import stdlib.arena)
(import stdlib.string)

(define (observe-marks) : bool
  (let
    [before (arena.mark)]
    [word (arena.mark-raw-handle before)]
    [restored
      (unsafe
        (arena.mark-from-raw-handle word))]
    [inactive
      (unsafe
        (arena.mark-from-raw-handle 0))]
    [allocated (string.concat "mark" "-advance")]
    [after (arena.mark)]
    (unless (= (string.string-length allocated) 12) (return false))
    (unless (= (arena.mark-raw-handle restored) word) (return false))
    (unless (= (arena.mark-raw-handle inactive) 0) (return false))
    (unless (arena.mark-eq? before restored) (return false))
    (unless (!= (arena.mark-raw-handle after) word) (return false))
    (when (arena.mark-eq? before after) (return false))
    true))

(define (main) : i64
  (let
    [home (arena.current)]
    [owner : arena.Arena (arena.make)]
    [raw (arena.raw-handle owner)]
    [view
      (unsafe
        (arena.from-raw-handle raw))]
    [zero
      (unsafe
        (arena.from-raw-handle 0))]
    [marks-ok (in-arena owner (observe-marks))]
    [observed
      (and
        (arena.eq? owner view)
        (not (arena.eq? owner home))
        (not (arena.eq? owner zero))
        (= (arena.raw-handle view) raw)
        (= (arena.raw-handle zero) 0)
        (arena.eq? (arena.current) home))]
    (arena.destroy-safe! owner)
    (if (and marks-ok observed)
      42
      1)))