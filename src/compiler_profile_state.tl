;; compiler_profile_state.tl - job-owned compile-profile storage.
;;
;; The public handle stays one word: profile builds point at a single storage
;; cell, while ordinary builds carry only a zero sentinel and allocate nothing.
;; Profile hooks pass the handle explicitly, so two compiler jobs never select
;; or mutate one process-global counter or summary table. Allocate ranked
;; summary tables only when that reporting mode (or this module's tests) is
;; actually selected.
(cfg (any compile-profile test) (import stdlib.iterator))
(cfg (any compile-profile test) (import compiler_profile_peak as profile_peak))
(cfg test (import stdlib.test))
(import compiler_allocation_profile as allocation_profile)
(cfg test (import stdlib.profile))
(cfg test (import stdlib.arena))

(define compiler-profile-state-metric-capacity : i64
  (cfg (any compile-profile test) 387 0))
(define compiler-profile-state-summary-row-capacity : i64
  (cfg (any compile-profile-summary test) 40 0))
(define compiler-profile-state-summary-scope-capacity : i64
  (cfg (any compile-profile-summary test) 5 0))
(define compiler-profile-state-summary-exact-table-capacity : i64
  (cfg (any compile-profile-summary test) 8448 0))
(define compiler-profile-state-summary-exact-scope-capacity : i64
  (cfg (any compile-profile-summary test) 3 0))
(define compiler-profile-state-summary-exact-row-capacity : i64
  (cfg (any compile-profile-summary test) 4224 0))
(define compiler-profile-state-summary-exact-top-capacity : i64
  (cfg (any compile-profile-summary test) 24 0))

(cfg
  (any compile-profile compile-profile-summary test)
  (defstruct CompilerProfileStateStorage
    ;; Cached element-buffer address of `metrics`, kept first so leaf metric
    ;; views read one word regardless of dynamic-array representation.
    (metrics-address u64)
    (metrics (__tl_dyn-array i64))
    (summary-keys (__tl_dyn-array i64))
    (summary-names (__tl_dyn-array String))
    (summary-elapsed (__tl_dyn-array i64))
    (summary-calls (__tl_dyn-array i64))
    (summary-counts (__tl_dyn-array i64))
    (summary-total-elapsed (__tl_dyn-array i64))
    (summary-total-calls (__tl_dyn-array i64))
    (summary-exact-slots (__tl_dyn-array i64))
    (summary-exact-counts (__tl_dyn-array i64))
    (summary-exact-names (__tl_dyn-array String))
    (summary-exact-keys (__tl_dyn-array i64))
    (summary-exact-elapsed (__tl_dyn-array i64))
    (summary-exact-calls (__tl_dyn-array i64))
    (summary-exact-top (__tl_dyn-array i64))
    ;; The `--profile-allocations` session word this job reports to. It lives
    ;; in the storage cell so the handle below stays one word in every build.
    (allocation-profile i64)))

(cfg
  (any compile-profile compile-profile-summary test)
  (defstruct CompilerProfileState
    ;; Address of the job's single storage cell. A plain word keeps the
    ;; handle Copy, so holders pass it by value without a shallow view.
    (storage u64)))

;; Hot instrumentation passes this one-word view instead of repeatedly copying
;; the wide profile storage record out of its job-owned array.
(cfg
  (any compile-profile test)
  (defstruct CompilerProfileMetrics
    (values (__tl_dyn-array i64))))

(cfg
  (not (any compile-profile test))
  (defstruct CompilerProfileMetrics
    (disabled i64)))

(cfg
  (not (any compile-profile compile-profile-summary test))
  (defstruct CompilerProfileState
    ;; Ordinary builds carry only the `--profile-allocations` session word.
    (allocation-profile i64)))

(defmacro (compiler-profile-state-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defmacro (compiler-profile-state-storage-field-shared-view
  [state : Expr]
  [field : Expr]) : Expr
  `(let
    [storage (compiler-profile-state-storage ,state)]
    (compiler-profile-state-shared-view (__tl-project-field storage ,field))))

(define (compiler-profile-state-new) : CompilerProfileState
  (compiler-profile-state-new-with-allocation-profile
    (allocation_profile.compiler-allocation-profile-none)))

;; A job created under `--profile-allocations` receives the command's session
;; word here, before any phase copies the handle.
(define (compiler-profile-state-new-with-allocation-profile
  [allocation-profile : allocation_profile.CompilerAllocationProfile]) : CompilerProfileState
  (cfg
    (any compile-profile compile-profile-summary test)
    (let
      [storage : (__tl_dyn-array CompilerProfileStateStorage)
        (__tl_make-array CompilerProfileStateStorage 1)]
      [metrics : (__tl_dyn-array i64)
        (__tl_make-array i64 compiler-profile-state-metric-capacity)]
      [metrics-address : u64
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data metrics) : (Ptr i64))))]
      (set!
        (array-ref storage 0)
        (CompilerProfileStateStorage
          metrics-address
          metrics
          (__tl_make-array i64 compiler-profile-state-summary-row-capacity)
          (__tl_make-array String compiler-profile-state-summary-row-capacity)
          (__tl_make-array i64 compiler-profile-state-summary-row-capacity)
          (__tl_make-array i64 compiler-profile-state-summary-row-capacity)
          (__tl_make-array i64 compiler-profile-state-summary-scope-capacity)
          (__tl_make-array i64 compiler-profile-state-summary-scope-capacity)
          (__tl_make-array i64 compiler-profile-state-summary-scope-capacity)
          (__tl_make-array
            i64
            compiler-profile-state-summary-exact-table-capacity)
          (__tl_make-array
            i64
            compiler-profile-state-summary-exact-scope-capacity)
          (__tl_make-array
            String
            compiler-profile-state-summary-exact-row-capacity)
          (__tl_make-array
            i64
            compiler-profile-state-summary-exact-row-capacity)
          (__tl_make-array
            i64
            compiler-profile-state-summary-exact-row-capacity)
          (__tl_make-array
            i64
            compiler-profile-state-summary-exact-row-capacity)
          (__tl_make-array
            i64
            compiler-profile-state-summary-exact-top-capacity)
          allocation-profile.word))
      (CompilerProfileState
        (unsafe
          (ptr->int (__tl_array-data storage)))))
    (CompilerProfileState allocation-profile.word)))

(define (compiler-profile-state-allocation-profile
  [state : (& CompilerProfileState)]) : allocation_profile.CompilerAllocationProfile
  (cfg
    (any compile-profile compile-profile-summary test)
    (allocation_profile.CompilerAllocationProfile
      (unsafe
        (ptr-read
          (ptr-cast
            (ptr-offset
              (int->ptr state.storage : (Ptr u8))
              (comptime
                (offset-of
                  (type CompilerProfileStateStorage)
                  allocation-profile)))
            : (Ptr i64)))))
    (allocation_profile.CompilerAllocationProfile state.allocation-profile)))

(cfg
  (any compile-profile compile-profile-summary test)
  (define (compiler-profile-state-storage [state : CompilerProfileState]) : CompilerProfileStateStorage
    (unsafe
      (ptr-read (int->ptr state.storage : (Ptr CompilerProfileStateStorage))))))

(define (compiler-profile-state-metrics [_state : CompilerProfileState]) : CompilerProfileMetrics
  (cfg
    (any compile-profile test)
    (CompilerProfileMetrics
      (compiler-profile-state-storage-field-shared-view _state metrics))
    (CompilerProfileMetrics 0)))

;; Leaf compiler subsystems cannot import this module without creating a cycle.
;; Give those owners a raw, one-word view of the fixed metric array instead;
;; the array remains owned by `CompilerProfileState` for the whole job.
(defmacro (compiler-profile-state-metrics-address [_state : Expr]) : Expr
  (cfg
    (any compile-profile test)
    ;; `metrics-address` is the storage cell's first field, so the cell's
    ;; address is the address of the cached metrics buffer pointer.
    `(unsafe
      (ptr-read
        (int->ptr ,(comptime.expr-struct-get _state "storage") : (Ptr u64))))
    `(cast 0 : u64)))

;; Typecheck owns slots 242-382 as one raw metrics view. Lowering uses
;; 374-378. The driver load ledger also addresses 350-360, 368-369 and
;; 379; macro boundary starts occupy 362-367, 370-374 and 380-382. Phases
;; reuse the lower counters only after the macro ledger has been emitted.
;; The job's compile-wide allocator peak occupies 384-386 (`compiler_profile_peak`).
;; Centralizing the offset keeps leaf metric families job-owned.
(defmacro (compiler-profile-state-typecheck-metrics-address [_state : Expr]) : Expr
  (cfg
    (any compile-profile test)
    `(unsafe
      (ptr->int
        (ptr-offset
          (int->ptr
            (ptr-read
              (int->ptr
                ,(comptime.expr-struct-get _state "storage")
                : (Ptr u64)))
            : (Ptr i64))
          242)))
    `(cast 0 : u64)))

;; Address of the job's three compile-wide peak cells (`compiler_profile_peak`).
(cfg
  (any compile-profile test)
  (define (compiler-profile-state-peak-cells [state : CompilerProfileState]) : u64
    (unsafe
      (ptr->int
        (ptr-offset
          (int->ptr (compiler-profile-state-metrics-address state) : (Ptr i64))
          profile_peak.compiler-profile-peak-metric)))))

(cfg
  (any compile-profile test)
  (define (compiler-profile-state-peak-start! [state : CompilerProfileState]) : unit
    (profile_peak.compiler-profile-peak-start!
      (compiler-profile-state-peak-cells state))))

(cfg
  (any compile-profile test)
  (define (compiler-profile-state-peak-finish! [state : CompilerProfileState]) : i64
    (profile_peak.compiler-profile-peak-finish!
      (compiler-profile-state-peak-cells state))))

(cfg
  (any compile-profile test)
  (define (compiler-profile-state-peak-current [state : CompilerProfileState]) : i64
    (profile_peak.compiler-profile-peak-current
      (compiler-profile-state-peak-cells state))))

;; Phase timers reset the runtime peak counter through the job that owns them.
(cfg
  (any compile-profile test)
  (define (compiler-profile-state-peak-reset-runtime!
    [state : CompilerProfileState]) : unit
    (profile_peak.compiler-profile-peak-reset-runtime!
      (compiler-profile-state-peak-cells state))))

(cfg
  (any compile-profile test)
  (define (compiler-profile-metrics-value
    [metrics : CompilerProfileMetrics]
    [metric : i64]) : i64
    (array-ref metrics.values metric)))

(cfg
  (any compile-profile test)
  (define (compiler-profile-metrics-set!
    [metrics : CompilerProfileMetrics]
    [metric : i64]
    [value : i64]) : unit
    (set! (array-ref metrics.values metric) value)))

(cfg
  (any compile-profile test)
  (define (compiler-profile-metrics-add!
    [metrics : CompilerProfileMetrics]
    [metric : i64]
    [value : i64]) : unit
    (+= (array-ref metrics.values metric) value)))

(cfg
  (any compile-profile test)
  (define (compiler-profile-metrics-reset-range!
    [metrics : CompilerProfileMetrics]
    [start : i64]
    [end : i64]) : unit
    (for [metric (iterator.range start end)]
      (set! (array-ref metrics.values metric) 0))))

(cfg
  (any compile-profile test)
  (define (compiler-profile-state-metric-value
    [state : CompilerProfileState]
    [metric : i64]) : i64
    (compiler-profile-metrics-value
      (compiler-profile-state-metrics state)
      metric)))

(cfg
  (any compile-profile test)
  (define (compiler-profile-state-metric-set!
    [state : CompilerProfileState]
    [metric : i64]
    [value : i64]) : unit
    (compiler-profile-metrics-set!
      (compiler-profile-state-metrics state)
      metric
      value)))

(cfg
  (any compile-profile test)
  (define (compiler-profile-state-metric-add!
    [state : CompilerProfileState]
    [metric : i64]
    [value : i64]) : unit
    (compiler-profile-metrics-add!
      (compiler-profile-state-metrics state)
      metric
      value)))

(cfg
  (any compile-profile test)
  (define (compiler-profile-state-metric-reset-range!
    [state : CompilerProfileState]
    [start : i64]
    [end : i64]) : unit
    (compiler-profile-metrics-reset-range!
      (compiler-profile-state-metrics state)
      start
      end)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-keys [state : CompilerProfileState]) : (__tl_dyn-array
      i64)
    (compiler-profile-state-storage-field-shared-view state summary-keys)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-names [state : CompilerProfileState]) : (__tl_dyn-array
      String)
    (compiler-profile-state-storage-field-shared-view state summary-names)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-elapsed
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view state summary-elapsed)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-calls [state : CompilerProfileState]) : (__tl_dyn-array
      i64)
    (compiler-profile-state-storage-field-shared-view state summary-calls)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-counts [state : CompilerProfileState]) : (__tl_dyn-array
      i64)
    (compiler-profile-state-storage-field-shared-view state summary-counts)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-total-elapsed
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view
      state
      summary-total-elapsed)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-total-calls
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view state summary-total-calls)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-exact-slots
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view state summary-exact-slots)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-exact-counts
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view
      state
      summary-exact-counts)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-exact-names
    [state : CompilerProfileState]) : (__tl_dyn-array String)
    (compiler-profile-state-storage-field-shared-view state summary-exact-names)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-exact-keys
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view state summary-exact-keys)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-exact-elapsed
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view
      state
      summary-exact-elapsed)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-exact-calls
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view state summary-exact-calls)))

(cfg
  (any compile-profile-summary test)
  (define (compiler-profile-state-summary-exact-top
    [state : CompilerProfileState]) : (__tl_dyn-array i64)
    (compiler-profile-state-storage-field-shared-view state summary-exact-top)))

(cfg
  test
  (test
    compiler-profile-state-metric-job-isolation
    (let
      [left : CompilerProfileState (compiler-profile-state-new)]
      [right : CompilerProfileState (compiler-profile-state-new)]
      (compiler-profile-state-metric-set! left 3 11)
      (compiler-profile-state-metric-set! right 3 29)
      (compiler-profile-state-metric-add! left 3 7)
      (compiler-profile-state-metric-set! left 4 41)
      (compiler-profile-state-metric-set! right 4 43)
      ;; Exercise the first backend slot and the final regalloc slot so the
      ;; owner test covers the complete census range, not only legacy
      ;; compile-profile ids.
      (compiler-profile-state-metric-set! left 140 47)
      (compiler-profile-state-metric-set! right 140 53)
      (compiler-profile-state-metric-set! left 222 59)
      (compiler-profile-state-metric-set! right 222 61)
      ;; Exercise the first load-lifetime slot and both ends of the packed
      ;; typecheck/lifetime view so the central owner test pins the complete
      ;; reservation and a reset of one job cannot erase another ledger.
      (compiler-profile-state-metric-set! left 242 67)
      (compiler-profile-state-metric-set! left 350 71)
      (compiler-profile-state-metric-set! right 350 73)
      (compiler-profile-state-metric-set! left 382 79)
      (compiler-profile-state-metric-set! right 382 83)
      (compiler-profile-state-metric-reset-range! right 3 5)
      (test.assert-i64-eq
        (compiler-profile-state-metric-value left 3)
        18
        "left job keeps interleaved metric")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value left 4)
        41
        "right reset does not erase left range")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value right 3)
        0
        "right reset clears its first metric")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value right 4)
        0
        "right reset clears its second metric")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value left 140)
        47
        "left backend metric remains isolated")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value right 140)
        53
        "right backend metric remains isolated")
      (compiler-profile-state-metric-reset-range! left 140 223)
      (test.assert-i64-eq
        (compiler-profile-state-metric-value left 222)
        0
        "left census reset reaches the final metric")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value right 222)
        61
        "left census reset leaves right owner intact")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value left 242)
        67
        "first typecheck metric belongs to left owner")
      (compiler-profile-state-metric-reset-range! right 350 383)
      (test.assert-i64-eq
        (compiler-profile-state-metric-value left 350)
        71
        "right lifetime reset leaves left load metric intact")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value right 350)
        0
        "right lifetime reset clears its load metric")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value left 382)
        79
        "right lifetime reset leaves left final macro metric intact")
      (test.assert-i64-eq
        (compiler-profile-state-metric-value right 382)
        0
        "right lifetime reset reaches its final macro metric"))))

(cfg
  test
  (define (compiler-profile-state-test-transient-peak [count : i64]) : i64
    (with-arena
      transient
      (let
        [items : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        (set! (array-ref items (- count 1)) 19)
        (array-ref items (- count 1))))))

(cfg
  test
  (test
    compiler-profile-state-peak-job-isolation
    (let
      [left : CompilerProfileState (compiler-profile-state-new)]
      [right : CompilerProfileState (compiler-profile-state-new)]
      [left-cells : u64 (compiler-profile-state-peak-cells left)]
      [right-cells : u64 (compiler-profile-state-peak-cells right)]
      [left-live : i64 (profile.alloc-live)]
      (compiler-profile-state-peak-start! left)
      (test.assert-i64-eq
        (compiler-profile-state-test-transient-peak 8192)
        19
        "left transient allocation completes")
      ;; A nested phase reset notes the left interval before discarding it.
      (compiler-profile-state-peak-reset-runtime! left)
      (test.assert-i64-eq
        (profile.alloc-peak)
        (profile.alloc-live)
        "nested reset clears the runtime peak")
      (let
        [left-peak : i64 (compiler-profile-state-peak-current left)]
        [right-live : i64 (profile.alloc-live)]
        (test.assert-true
          (>= left-peak (+ left-live (* 8192 8)))
          "left keeps its high-water mark across the nested reset")
        (compiler-profile-state-peak-start! right)
        (test.assert-i64-eq
          (compiler-profile-state-test-transient-peak 512)
          19
          "right transient allocation completes")
        (profile_peak.compiler-profile-peak-note! right-cells)
        (profile_peak.compiler-profile-peak-note! left-cells)
        (test.assert-i64-eq
          (compiler-profile-state-peak-current left)
          left-peak
          "right's smaller interval leaves left's high-water mark intact")
        (let
          [right-peak : i64 (compiler-profile-state-peak-current right)]
          (test.assert-true
            (>= right-peak (+ right-live (* 512 8)))
            "right observes its own allocation")
          (test.assert-true
            (< right-peak left-peak)
            "right never reports left's larger interval")
          ;; Finish in reverse order of starting.
          (test.assert-i64-eq
            (compiler-profile-state-peak-finish! right)
            (- right-peak right-live)
            "right finishes with its own peak delta")
          (test.assert-i64-eq
            (profile_peak.compiler-profile-peak-cell left-cells 0)
            1
            "finishing right leaves left active")
          (test.assert-i64-eq
            (compiler-profile-state-peak-finish! left)
            (- left-peak left-live)
            "left finishes with its own peak delta")
          (test.assert-i64-eq
            (profile_peak.compiler-profile-peak-cell right-cells 0)
            0
            "right stays finished")
          ;; An inactive note cannot update a completed interval.
          (test.assert-i64-eq
            (compiler-profile-state-test-transient-peak 16384)
            19
            "post-finish allocation completes")
          (test.assert-i64-eq
            (compiler-profile-state-peak-current left)
            left-peak
            "finished left ignores later allocation")
          (test.assert-i64-eq
            (compiler-profile-state-peak-current right)
            right-peak
            "finished right ignores later allocation"))))))

(cfg
  test
  (test
    compiler-profile-state-allocation-profile-job-isolation
    (let
      ;; The right session enters a scoped arena while the left one is live.
      [left-entry : i64 (arena.tl_arena_current)]
      [right-entry : i64 (with-arena right-arena (arena.tl_arena_current))]
      [left : CompilerProfileState
        (compiler-profile-state-new-with-allocation-profile
          (allocation_profile.compiler-allocation-profile-for-entry-arena
            left-entry))]
      [right : CompilerProfileState
        (compiler-profile-state-new-with-allocation-profile
          (allocation_profile.compiler-allocation-profile-for-entry-arena
            right-entry))]
      [idle : CompilerProfileState (compiler-profile-state-new)]
      [left-profile : allocation_profile.CompilerAllocationProfile
        (compiler-profile-state-allocation-profile (& left))]
      [right-profile : allocation_profile.CompilerAllocationProfile
        (compiler-profile-state-allocation-profile (& right))]
      [idle-profile : allocation_profile.CompilerAllocationProfile
        (compiler-profile-state-allocation-profile (& idle))]
      (test.assert-true
        (not (= left-entry right-entry))
        "the two sessions enter distinct arenas")
      (test.assert-i64-eq
        (allocation_profile.compiler-allocation-profile-control!
          left-profile
          0
          ""
          ""
          0)
        1
        "left session is active")
      (test.assert-i64-eq
        (allocation_profile.compiler-allocation-profile-control!
          right-profile
          0
          ""
          ""
          0)
        1
        "right session is active")
      (test.assert-i64-eq
        (allocation_profile.compiler-allocation-profile-control!
          idle-profile
          0
          ""
          ""
          0)
        0
        "a job without a session stays inactive")
      (test.assert-i64-eq
        (allocation_profile.compiler-allocation-profile-entry-arena-handle
          left-profile)
        left-entry
        "left keeps its own entry arena")
      (test.assert-i64-eq
        (allocation_profile.compiler-allocation-profile-entry-arena-handle
          right-profile)
        right-entry
        "right keeps its own entry arena")
      ;; A snapshot on the idle job prints nothing and changes no session.
      (test.assert-i64-eq
        (allocation_profile.compiler-allocation-profile-control!
          idle-profile
          2
          "test"
          "idle"
          left-entry)
        0
        "inactive snapshot is a no-op")
      (test.assert-i64-eq
        (allocation_profile.compiler-allocation-profile-entry-arena-handle
          (compiler-profile-state-allocation-profile (& left)))
        left-entry
        "right and idle activity leave left's entry arena intact")
      ;; A session entered with no current arena is still active.
      (let
        [rootless : allocation_profile.CompilerAllocationProfile
          (allocation_profile.compiler-allocation-profile-for-entry-arena 0)]
        (test.assert-i64-eq
          (allocation_profile.compiler-allocation-profile-control!
            rootless
            0
            ""
            ""
            0)
          1
          "a zero entry arena session is active")
        (test.assert-i64-eq
          (allocation_profile.compiler-allocation-profile-entry-arena-handle
            rootless)
          0
          "a zero entry arena session reports entry arena zero")))))