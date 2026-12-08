;; Runtime coverage for tl_alloc_zeroed (virgin, recycled, atomic segments;
;; sizes 0..512 including unaligned) and tl_memcpy/tl_memcpy_fresh (disjoint,
;; self, overlapping forward, and overlapping backward; sizes 0..4096).
(import stdlib.arena)

(extern (alloc-zeroed [n : i64]) : (MutPtr u8) (:symbol "tl_alloc_zeroed"))
(extern (copy-bytes [dst : (MutPtr u8)] [src : (Ptr u8)] [n : i64]) : unit (:symbol "tl_memcpy"))
(extern (copy-fresh [dst : (MutPtr u8)] [src : (Ptr u8)] [n : i64]) : unit (:symbol "tl_memcpy_fresh"))

(define (pattern [i : i64]) : u8
  (cast (bit-and (+ (* i 73) 29) 255) : u8))

(define (check-alloc-zeroed-range [p : (MutPtr u8)] [n : i64]) : bool
  (let
    [i : i64 0]
    [ok : bool true]
    (while (and ok (< i n))
      (unsafe
        (when (!= (ptr-read (ptr-offset p i)) (cast 0 : u8)) (set! ok false)))
      (+= i 1))
    ok))

(define (fill-sentinel! [p : (MutPtr u8)] [n : i64] [val : u8]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (unsafe
        (ptr-write! (ptr-offset p i) val))
      (+= i 1))))

(define (test-alloc-zeroed-virgin) : bool
  (let
    [owner : arena.Arena (arena.make)]
    [ok : bool true]
    [n : i64 0]
    (while (and ok (<= n 512))
      (let
        [res : bool
          (in-arena
            owner
            (let
              [p : (MutPtr u8) (alloc-zeroed n)]
              [good : bool (check-alloc-zeroed-range p n)]
              (fill-sentinel! p n (cast 165 : u8))
              good))]
        (unless res (set! ok false)))
      (+= n 1))
    (arena.destroy-safe! owner)
    ok))

(define (test-alloc-zeroed-recycled) : bool
  (let
    [owner : arena.Arena (arena.make)]
    [ok : bool true]
    [n : i64 0]
    (while (and ok (<= n 512))
      (let
        [phase : arena.ArenaPhase (arena.phase owner)]
        [dirty-len : i64 (+ n 32)]
        ;; Allocate and dirty storage, then rewind so the segment is recycled
        ;; and the bytes at the cursor are non-zero.
        [_dirty : i64
          (in-arena
            owner
            (let
              [p : (MutPtr u8) (alloc-zeroed dirty-len)]
              (fill-sentinel! p dirty-len (cast 165 : u8))
              0))]
        (arena.rewind-safe! phase)
        (let
          [phase2 : arena.ArenaPhase (arena.phase owner)]
          [res : bool
            (in-arena
              owner
              (let
                [p : (MutPtr u8) (alloc-zeroed n)]
                [good : bool (check-alloc-zeroed-range p n)]
                ;; Bytes strictly past the requested count must remain untouched.
                [j : i64 n]
                (while (and good (< j dirty-len))
                  (unsafe
                    (when
                      (!= (ptr-read (ptr-offset p j)) (cast 165 : u8))
                      (set! good false)))
                  (+= j 1))
                good))]
          (unless res (set! ok false))
          (arena.rewind-safe! phase2)))
      (+= n 1))
    (arena.destroy-safe! owner)
    ok))

(define (test-alloc-zeroed-atomic) : bool
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [ok : bool true]
    [n : i64 0]
    (while (and ok (<= n 512))
      (let
        [res : bool
          (in-arena
            owner
            (let
              [p : (MutPtr u8) (alloc-zeroed n)]
              [good : bool (check-alloc-zeroed-range p n)]
              (fill-sentinel! p n (cast 90 : u8))
              good))]
        (unless res (set! ok false)))
      (+= n 1))
    (arena.destroy-safe! owner)
    ok))

(define (check-memcpy-case
  [buf-data : (MutPtr u8)]
  [src-data : (MutPtr u8)]
  [buf-len : i64]
  [dst : i64]
  [src : i64]
  [n : i64]
  [mode : i64]) : bool
  (let
    [i : i64 0]
    [ok : bool true]
    (while (< i buf-len)
      (unsafe
        (ptr-write! (ptr-offset buf-data i) (pattern i))
        (ptr-write! (ptr-offset src-data i) (pattern (+ i 3))))
      (+= i 1))
    (unsafe
      (let
        [dst-ptr : (MutPtr u8) (ptr-offset buf-data dst)]
        [src-ptr : (Ptr u8)
          (ptr-cast
            (ptr-offset
              (if (= mode 0)
                buf-data
                src-data)
              src)
            : (Ptr u8))]
        (if (= mode 2)
          (copy-fresh dst-ptr src-ptr n)
          (copy-bytes dst-ptr src-ptr n))))
    (set! i 0)
    (let
      [src-bias : i64
        (if (= mode 0)
          0
          3)]
      (while (and ok (< i buf-len))
        (let
          [expected : u8
            (if (and (>= i dst) (< i (+ dst n)))
              (pattern (+ (+ src (- i dst)) src-bias))
              (pattern i))]
          (unsafe
            (when
              (!= (ptr-read (ptr-offset buf-data i)) expected)
              (set! ok false))))
        (+= i 1)))
    ok))

(define (test-memcpy-size
  [buf-data : (MutPtr u8)]
  [src-data : (MutPtr u8)]
  [buf-len : i64]
  [n : i64]) : bool
  (let
    [ok : bool true]
    [shifts : (Array i64 11) (array 0 1 3 7 8 15 16 17 31 63 65)]
    [base : i64 96]
    [s-idx : i64 0]
    ;; Disjoint copies (tl_memcpy and tl_memcpy_fresh) at unaligned offsets.
    (when
      (and
        ok
        (not
          (check-memcpy-case
            buf-data
            src-data
            buf-len
            (+ base 1)
            (+ base 3)
            n
            1)))
      (set! ok false))
    (when
      (and
        ok
        (not
          (check-memcpy-case
            buf-data
            src-data
            buf-len
            (+ base 7)
            (+ base 2)
            n
            2)))
      (set! ok false))
    ;; Overlapping forward (dst <= src) and backward (dst > src) copies.
    (while (and ok (< s-idx 11))
      (let
        [shift : i64 (array-ref shifts s-idx)]
        (when
          (and
            ok
            (not
              (check-memcpy-case
                buf-data
                src-data
                buf-len
                (- base shift)
                base
                n
                0)))
          (set! ok false))
        (when
          (and
            ok
            (> shift 0)
            (not
              (check-memcpy-case
                buf-data
                src-data
                buf-len
                (+ base shift)
                base
                n
                0)))
          (set! ok false)))
      (+= s-idx 1))
    ok))

(define (test-memcpy-all) : bool
  (let
    [buf-len : i64 4352]
    [buf : (__tl_dyn-array u8) (__tl_make-array u8 buf-len)]
    [src-buf : (__tl_dyn-array u8) (__tl_make-array u8 buf-len)]
    [buf-data : (MutPtr u8)
      (unsafe
        (__tl_array-data buf))]
    [src-data : (MutPtr u8)
      (unsafe
        (__tl_array-data src-buf))]
    [ok : bool true]
    [n : i64 0]
    [large-sizes : (Array i64 19)
      (array
        191
        192
        193
        255
        256
        257
        511
        512
        513
        1023
        1024
        1025
        2047
        2048
        2049
        4093
        4094
        4095
        4096)]
    [idx : i64 0]
    (while (and ok (<= n 140))
      (unless (test-memcpy-size buf-data src-data buf-len n) (set! ok false))
      (+= n 1))
    ;; Exhaustively verify dst = src - 1 (and -2, -3, -7) forward overlap
    ;; across every unaligned and aligned length n = 65..257.
    (set! n 65)
    (while (and ok (<= n 257))
      (when
        (or
          (not (check-memcpy-case buf-data src-data buf-len 95 96 n 0))
          (not (check-memcpy-case buf-data src-data buf-len 94 96 n 0))
          (not (check-memcpy-case buf-data src-data buf-len 93 96 n 0))
          (not (check-memcpy-case buf-data src-data buf-len 89 96 n 0)))
        (set! ok false))
      (+= n 1))
    (while (and ok (< idx 19))
      (unless
        (test-memcpy-size buf-data src-data buf-len (array-ref large-sizes idx))
        (set! ok false))
      (+= idx 1))
    ok))

(define (main) : i64
  (cond
    [(not (test-alloc-zeroed-virgin)) 1]
    [(not (test-alloc-zeroed-recycled)) 2]
    [(not (test-alloc-zeroed-atomic)) 3]
    [(not (test-memcpy-all)) 4]
    [else 42]))