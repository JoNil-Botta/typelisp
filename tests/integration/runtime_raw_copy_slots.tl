(import stdlib.arena)
(import stdlib.runtime)

;; The large zero call must immediately follow the allocation. Rewinding
;; dirtied storage makes the same logical allocation exercise the refill.
(define (fresh-zero?) : bool
  (unsafe
    (let
      [dst : (MutPtr u8) (runtime.runtime-alloc 65)]
      (runtime.array-zero dst 65)
      (let
        [i : i64 0]
        (while (< i 65)
          (unless
            (= (ptr-read (ptr-offset dst i)) (cast 0 : u8))
            (return false))
          (ptr-write! (ptr-offset dst i) (cast 99 : u8))
          (+= i 1))
        true))))

(define (main) : i64
  (let
    [storage : (__tl_dyn-array u8) (__tl_make-array u8 5)]
    [owner : arena.Arena (arena.make)]
    [phase : arena.ArenaPhase (arena.phase owner)]
    [first : bool (in-arena owner (fresh-zero?))]
    (arena.rewind-safe! phase)
    (let
      [second : bool (in-arena owner (fresh-zero?))]
      (arena.destroy-safe! owner)
      (unless first (return 1))
      (unless second (return 2)))
    (unsafe
      (let
        [dst : (MutPtr u8) (__tl_array-data storage)]
        [src : (Ptr u8) (string-data "abc")]
        (ptr-write! dst (cast 77 : u8))
        (ptr-write! (ptr-offset dst 4) (cast 88 : u8))
        (runtime.runtime-copy-bytes! (ptr-offset dst 1) src 3)
        (runtime.runtime-copy-bytes! dst src 0)
        (unless (= (array-ref storage 1) (cast 97 : u8)) (return 3))
        (unless (= (array-ref storage 3) (cast 99 : u8)) (return 4))
        (runtime.array-zero (ptr-offset dst 2) 1)
        (unless (= (array-ref storage 2) (cast 0 : u8)) (return 5))
        (runtime.array-zero dst 0)
        (unless (= (array-ref storage 0) (cast 77 : u8)) (return 6))
        (unless (= (array-ref storage 4) (cast 88 : u8)) (return 7))))
    (let
      [site : (Array i64 4) (array 0 0 12 9)]
      (unsafe
        (let
          [row : (Ptr i64) (ptr-cast (ptr-addr-of site) : (Ptr i64))]
          (unless (= (runtime.abort-site-word row 2) 12) (return 8))
          (unless (= (runtime.abort-site-word row 3) 9) (return 9)))))
    42))