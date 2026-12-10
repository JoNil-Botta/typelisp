;; compile_profile_nested_child_peak.tl - Nested child job peak fixture.
;;
;; A job that creates a nested job while its compile-wide interval is open
;; notes its peak first: the child's interval start and phase resets clear the
;; runtime peak, and the child owns fresh cells, so nothing the child does
;; records into the enclosing job. See `compiler_profile_peak`.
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
      [parent-storage : (__tl_dyn-array i64) (__tl_make-array i64 3)]
      ;; An enclosing job that does not note before the child: the control.
      [unnoted-storage : (__tl_dyn-array i64) (__tl_make-array i64 3)]
      [child-storage : (__tl_dyn-array i64) (__tl_make-array i64 3)]
      [parent : u64
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data parent-storage) : (Ptr i64))))]
      [unnoted : u64
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data unnoted-storage) : (Ptr i64))))]
      [child : u64
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data child-storage) : (Ptr i64))))]
      (profile_peak.compiler-profile-peak-start! unnoted)
      (profile_peak.compiler-profile-peak-start! parent)
      (with-arena parent-transient (transient-allocation 8192))
      ;; The parent records its interval before creating the child.
      (profile_peak.compiler-profile-peak-note! parent)
      (let
        [parent-best : i64 (array-ref parent-storage 2)]
        (unless (>= parent-best (* 8192 8)) (return 2))
        ;; A fresh child owner: starting it resets the runtime peak.
        (profile_peak.compiler-profile-peak-start! child)
        (unless (= (profile.alloc-peak) (profile.alloc-live)) (return 3))
        (with-arena child-transient (transient-allocation 1024))
        ;; The child's phase reset notes only into the child.
        (profile_peak.compiler-profile-peak-reset-runtime! child)
        (unless (= (array-ref parent-storage 2) parent-best) (return 4))
        (unless (= (array-ref unnoted-storage 2) 0) (return 5))
        (let
          [child-peak : i64 (profile_peak.compiler-profile-peak-finish! child)]
          [child-absolute : i64 (+ (array-ref child-storage 1) child-peak)]
          [parent-peak : i64
            (profile_peak.compiler-profile-peak-finish! parent)]
          [parent-absolute : i64 (+ (array-ref parent-storage 1) parent-peak)]
          [unnoted-peak : i64
            (profile_peak.compiler-profile-peak-finish! unnoted)]
          (unless (>= child-peak (* 1024 8)) (return 6))
          (unless (>= parent-peak child-peak) (return 7))
          (unless (>= parent-absolute child-absolute) (return 8))
          (unless (= parent-peak parent-best) (return 9))
          ;; Without the note, the child's start discarded the enclosing
          ;; job's larger interval.
          (if (< unnoted-peak (* 8192 8))
            0
            10))))))

(cfg
  (not compile-profile)
  (define (main) : i64
    ;; Keep the profile import live under the lint configuration too.
    (profile.alloc-live)
    42))