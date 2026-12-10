;; compile_profile_nested_peak_reset.tl - Compile-wide peak reset fixture.
;;
;; A compile job's compile-wide peak lives in three caller-owned cells
;; (active, start live bytes, best delta); see `compiler_profile_peak`.
(import stdlib.profile)
(cfg compile-profile (import compiler_profile_peak as profile_peak))

(define (transient-allocation [count : i64]) : i64
  (let
    [items : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (set! (array-ref items (- count 1)) 37)
    (array-ref items (- count 1))))

(cfg
  compile-profile
  (define (main) : i64
    (let
      [storage : (__tl_dyn-array i64) (__tl_make-array i64 3)]
      [cells : u64
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data storage) : (Ptr i64))))]
      [before-live : i64 (profile.alloc-live)]
      (profile_peak.compiler-profile-peak-start! cells)
      (unless (= (array-ref storage 0) 1) (return 2))
      (unless (= (array-ref storage 1) before-live) (return 3))
      (unless (= (array-ref storage 2) 0) (return 4))
      (let
        [marker : i64 (with-arena transient (transient-allocation 4096))]
        [after-live : i64 (profile.alloc-live)]
        [peak : i64 (profile.alloc-peak)]
        (unless (>= peak (+ before-live (* 4096 8))) (return 5))
        ;; A phase timer's nested reset notes the job's interval first. The
        ;; scoped arena restored live bytes, so the runtime peak is back at the
        ;; baseline and only the job's accumulator keeps the transient peak.
        (profile_peak.compiler-profile-peak-reset-runtime! cells)
        (unless (= (profile.alloc-peak) (profile.alloc-live)) (return 6))
        (unless
          (= (profile_peak.compiler-profile-peak-current cells) peak)
          (return 7))
        (let
          [compile-wide-peak : i64
            (profile_peak.compiler-profile-peak-finish! cells)]
          (unless (= compile-wide-peak (- peak before-live)) (return 8))
          (unless (= (array-ref storage 0) 0) (return 9))
          (unless (= (array-ref storage 2) (- peak before-live)) (return 10))
          ;; An inactive note cannot update the completed interval.
          (with-arena later (transient-allocation 8192))
          (profile_peak.compiler-profile-peak-note! cells)
          (unless
            (= (profile_peak.compiler-profile-peak-current cells) peak)
            (return 11))
          (if (and
            (= marker 37)
            (= after-live before-live)
            (> compile-wide-peak 0))
            0
            1))))))

(cfg
  (not compile-profile)
  (define (main) : i64
    ;; Keep the profile import live under the lint configuration too.
    (profile.alloc-live)
    42))