(import stdlib.profile)

(define (allocate-last [count : i64]) : i64
  (let
    [items : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (set! (array-ref items (- count 1)) 19)
    (array-ref items (- count 1))))

;; Observe one allocation interval through the runtime counters. Only the
;; marker escapes the transient arena. A compile job's compile-wide peak
;; accumulator is covered by compile_profile_nested_peak_reset.tl.
(define (job-ok? [count : i64]) : bool
  (let
    [live : i64 (profile.alloc-live-hook)]
    [total : i64 (profile.alloc-total-hook)]
    (profile.alloc-reset-peak-hook)
    (unless (= (profile.alloc-peak-hook) live) (return false))
    (let
      [marker : i64 (with-arena scratch (allocate-last count))]
      [peak : i64 (profile.alloc-peak-hook)]
      [charged : i64 (- (profile.alloc-total-hook) total)]
      (unless (= marker 19) (return false))
      (unless (= (profile.alloc-live-hook) live) (return false))
      (unless (>= charged (* count 8)) (return false))
      (unless (>= peak (+ live (* count 8))) (return false))
      (profile.alloc-reset-peak)
      (unless (= (profile.alloc-total-hook) (+ total charged)) (return false))
      (unless
        (= (profile.alloc-peak-hook) (profile.alloc-live-hook))
        (return false))
      true)))

(define (independent-arrays?) : bool
  (let
    [first (profile.test-allocation)]
    [second (profile.test-allocation)]
    (unless (= (array-length first) 4) (return false))
    (unless (= (array-ref first 3) 0) (return false))
    (set! (array-ref first 0) 37)
    (= (array-ref second 0) 12)))

(define (main) : i64
  (if (and (job-ok? 4096) (job-ok? 16) (independent-arrays?))
    42
    1))