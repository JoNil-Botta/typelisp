;; compiler_profile_peak.tl - a compile job's compile-wide allocator peak.
;;
;; The runtime exposes one resettable peak counter, while compiler phase
;; profiling nests driver, typecheck, lower, optimize and backend resets. A job
;; keeps a second accumulator in three consecutive cells of its own metric
;; array (active, start live bytes, best peak delta), so those local resets
;; cannot erase the compile-wide high-water mark and two jobs never share one.
;; The cells are passed by raw address because typecheck reaches them through
;; its raw metrics view and cannot import `compiler_profile_state`.
(cfg (any compile-profile test) (import stdlib.profile))

;; The cells occupy metric slots 384-386 of `CompilerProfileState`.
;; Typecheck's raw metrics view starts at slot 242, so they sit at offset 142
;; in that view.
(define compiler-profile-peak-metric : i64
  384)
(define compiler-profile-peak-typecheck-view-offset : i64
  142)

;; A typecheck metrics view that is not backed by `CompilerProfileState` (a
;; serial job's private view) must still reach the three cells, which stay
;; zero there: inactive, so the job reports no compile-wide peak.
(define compiler-profile-peak-typecheck-view-capacity : i64
  145)

(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-cell [cells : u64] [index : i64]) : i64
    (unsafe
      (ptr-read (ptr-offset (int->ptr cells : (Ptr i64)) index)))))

(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-cell-set!
    [cells : u64]
    [index : i64]
    [value : i64]) : unit
    (unsafe
      (ptr-write! (ptr-offset (int->ptr cells : (MutPtr i64)) index) value))))

;; Fold the runtime peak observed since the last reset into the job's best.
(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-note! [cells : u64]) : unit
    (if (or (= cells (cast 0 : u64)) (= (compiler-profile-peak-cell cells 0) 0))
      unit
      (let
        [delta : i64
          (- (profile.alloc-peak) (compiler-profile-peak-cell cells 1))]
        (if (> delta (compiler-profile-peak-cell cells 2))
          (compiler-profile-peak-cell-set! cells 2 delta)
          unit)))))

(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-start! [cells : u64]) : unit
    (compiler-profile-peak-cell-set! cells 1 (profile.alloc-live))
    (compiler-profile-peak-cell-set! cells 2 0)
    (compiler-profile-peak-cell-set! cells 0 1)
    ;; Discard any process-lifetime peak from before this compile.
    (profile.alloc-reset-peak)))

(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-finish! [cells : u64]) : i64
    (compiler-profile-peak-note! cells)
    (compiler-profile-peak-cell-set! cells 0 0)
    (compiler-profile-peak-cell cells 2)))

;; Absolute compile-wide allocator high-water mark observed so far. Lifetime
;; ledgers snapshot this value at nested boundaries because phase timers
;; legitimately reset the runtime counter.
(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-current [cells : u64]) : i64
    (if (= cells (cast 0 : u64))
      0
      (begin
        (compiler-profile-peak-note! cells)
        (+
          (compiler-profile-peak-cell cells 1)
          (compiler-profile-peak-cell cells 2))))))

;; Phase timers reset the runtime peak through this, so the job's compile-wide
;; accumulator first absorbs the interval the reset is about to discard.
(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-reset-runtime! [cells : u64]) : unit
    (compiler-profile-peak-note! cells)
    (profile.alloc-reset-peak)))

;; The job's peak cells as seen from typecheck's raw metrics view, or zero when
;; the typecheck job carries no profile owner.
(cfg
  (any compile-profile test)
  (define (compiler-profile-peak-typecheck-cells [view : u64]) : u64
    (if (= view (cast 0 : u64))
      view
      (unsafe
        (ptr->int
          (ptr-offset
            (int->ptr view : (Ptr i64))
            compiler-profile-peak-typecheck-view-offset))))))