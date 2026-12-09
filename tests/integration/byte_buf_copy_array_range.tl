;; `byte-buf-builder-copy-array-range-into` copies empty, full and offset
;; ranges exactly and leaves bytes outside the destination range untouched.
(import stdlib.byte_buf_core as core)
(import stdlib.iterator)

(define (filled [count : i64] [base : i64]) : (__tl_dyn-array u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 count)]
    (for [i (iterator.range 0 count)]
      (set! (array-ref out i) (cast (+ base i) : u8)))
    out))

;; True when `dst[i] = expected-base + i` for every `i` in `[start, end)`.
(define (run-of?
  [dst : (& (__tl_dyn-array u8))]
  [start : i64]
  [end : i64]
  [base : i64]) : bool
  (all? [i (iterator.range start end)]
    (= (array-ref dst i) (cast (+ base (- i start)) : u8))))

(define (main) : i64
  (let
    [src : (__tl_dyn-array u8) (filled 40 100)]
    [dst : (__tl_dyn-array u8) (filled 40 0)]
    [score : i64 0]
    ;; Empty ranges, including at the very end of both arrays.
    (core.byte-buf-builder-copy-array-range-into (&mut dst) 0 (& src) 0 0)
    (core.byte-buf-builder-copy-array-range-into (&mut dst) 40 (& src) 40 0)
    (when (run-of? (& dst) 0 40 0) (+= score 10))
    ;; Full range.
    (core.byte-buf-builder-copy-array-range-into (&mut dst) 0 (& src) 0 40)
    (when (run-of? (& dst) 0 40 100) (+= score 10))
    ;; Offset range in both arrays; the bytes around it keep their values.
    (let
      [out : (__tl_dyn-array u8) (filled 40 0)]
      (core.byte-buf-builder-copy-array-range-into (&mut out) 3 (& src) 17 21)
      (when
        (and
          (run-of? (& out) 0 3 0)
          (run-of? (& out) 3 24 117)
          (run-of? (& out) 24 40 24))
        (+= score 10)))
    ;; The builder paths that go through the same copy.
    (let
      [buf : core.ByteBufBuilder (core.byte-buf-builder-with-capacity 1)]
      (core.byte-buf-builder-append-array-range (&mut buf) (& src) 5 30)
      (core.byte-buf-builder-append-array-range (&mut buf) (& src) 0 0)
      (let
        [range : (__tl_dyn-array u8)
          (core.byte-buf-builder-copy-range (& buf) 2 9)]
        (when
          (and
            (= (core.byte-buf-builder-len (& buf)) 30)
            (run-of? (& buf.slots) 0 30 105)
            (= (array-length range) 9)
            (run-of? (& range) 0 9 107))
          (+= score 12))))
    score))