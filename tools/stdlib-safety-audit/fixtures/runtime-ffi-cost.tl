;; One successful C-string marshalling and one owned substring per iteration.
;; The checksum consumes both copies. Only scalars leave the per-job arena.
(import stdlib.ffi)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.runtime)

(define (work [iterations : i64]) : i64
  (let
    [checksum : i64 0]
    [i : i64 0]
    (while (< i iterations)
      (let
        [foreign : (Ptr u8) (ffi.cstr "runtime-ffi")]
        [owned : String
          (unsafe
            (runtime.substring foreign 1 4))]
        (+=
          checksum
          (+
            (runtime.string-length owned)
            (cast
              (unsafe
                (ptr-read foreign))
              : i64))))
      (+= i 1))
    checksum))

(define (main) : i64
  (let
    [before : i64 (profile.alloc-total)]
    [live : i64 (profile.alloc-live)]
    [iterations : i64 200000]
    (profile.alloc-reset-peak)
    (let
      [start : i64 (profile.now-ticks)]
      [result : i64 (with-arena job (work iterations))]
      [elapsed : i64 (- (profile.now-ticks) start)]
      [bytes : i64 (- (profile.alloc-total) before)]
      [peak : i64 (- (profile.alloc-peak) live)]
      (io.print "{} {} {} {}\n" result elapsed bytes peak)
      (if (= result (* iterations 118))
        0
        1))))