;; A variable-length array must read as zero even when its storage is reused.
;; Under -Os the backend replaces each `tl_alloc` followed by `tl_array_zero` of
;; the same buffer with one `tl_alloc_zeroed` entry. A rewind hands the same
;; bytes out again, now dirty, so every fresh array below must still be all
;; zero: short (below the virgin-arena check), long (above it) and a byte array
;; whose length leaves a tail that is not a whole word.
(import stdlib.arena)
(import stdlib.io)

;; The nonzero elements of a fresh `n`-element array, after which every element
;; is overwritten with `fill` so the next array at that address starts dirty.
(define (dirty-words [n : i64] [fill : i64]) : i64
  (let
    [words : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [bad : i64 0]
    [i : i64 0]
    (while (< i (array-length words))
      (when (!= (array-ref words i) 0) (set! bad (+ bad 1)))
      (set! (array-ref words i) fill)
      (set! i (+ i 1)))
    bad))

(define (dirty-bytes [n : i64]) : i64
  (let
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 n)]
    [bad : i64 0]
    [i : i64 0]
    (while (< i (array-length bytes))
      (when (!= (array-ref bytes i) 0) (set! bad (+ bad 1)))
      (set! (array-ref bytes i) 255)
      (set! i (+ i 1)))
    bad))

;; Each pass allocates every shape at the start of a phase, dirties it, and
;; rewinds the phase, so the next pass reuses exactly the same storage.
(define (main) : i64
  (let
    [extra : i64 (io.arg-count)]
    [short : i64 (+ 3 extra)]
    [long : i64 (+ 100 extra)]
    [odd : i64 (+ 77 extra)]
    [owner : arena.Arena (arena.make)]
    [bad : i64 0]
    [round : i64 0]
    (while (< round 3)
      (let
        [phase : arena.ArenaPhase (arena.phase owner)]
        [found : i64
          (in-arena
            owner
            (+
              (dirty-words short -1)
              (+ (dirty-words long 6148914691236517205) (dirty-bytes odd))))]
        (arena.rewind-safe! phase)
        (set! bad (+ bad found))
        (set! round (+ round 1))))
    (arena.destroy-safe! owner)
    (if (= bad 0)
      42
      bad)))