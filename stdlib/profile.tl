;# Runtime profiling helper API.
;#
;# Provides allocation counters and a coarse monotonic millisecond timestamp.
;# Time is implemented here over platform FFI/syscalls; allocation counters remain
;# allocator-runtime hooks. Import explicitly with `(import stdlib.profile)`.
;: Windows kernel32 high-resolution performance counter bindings.
(cfg
  windows
  (extern (windows-query-performance-counter [arg0 : (MutPtr i64)]) : i32 (:symbol "QueryPerformanceCounter")))
(cfg
  windows
  (extern (windows-query-performance-frequency [arg0 : (MutPtr i64)]) : i32 (:symbol "QueryPerformanceFrequency")))

;: Runtime hook backing `alloc-total`.
(extern (alloc-total-hook) : i64 (:symbol "tl_profile_alloc_total"))

;: Runtime hook backing `alloc-live`.
(extern (alloc-live-hook) : i64 (:symbol "tl_profile_alloc_live"))

;: Runtime hook backing `alloc-peak`.
(extern (alloc-peak-hook) : i64 (:symbol "tl_profile_alloc_peak"))

;: Runtime hook backing `alloc-reset-peak`.
(extern (alloc-reset-peak-hook) : unit (:symbol "tl_profile_alloc_reset_peak"))

;: Linux `clock_gettime(CLOCK_MONOTONIC)` via raw syscall 228.
(cfg
  (not windows)
  (define (linux-now-ticks) : i64
    (let
      [timespec : (Array i64 2) (array 0 0)]
      [status : i64
        (unsafe
          (syscall
            228
            1
            (cast (ptr->int (ptr-cast (ptr-addr-of timespec) : (Ptr u8))) : i64)))]
      (if (< status 0)
        0
        (+ (* (array-ref timespec 0) 1000000000) (array-ref timespec 1))))))

;: Linux monotonic ticks per second. `linux-now-ticks` returns nanoseconds.
(cfg
  (not windows)
  (define (linux-ticks-per-second) : i64
    1000000000))

;: Linux `clock_gettime(CLOCK_MONOTONIC)` in coarse milliseconds.
(cfg
  (not windows)
  (define (linux-now-ms) : i64
    (let
      [timespec : (Array i64 2) (array 0 0)]
      [status : i64
        (unsafe
          (syscall
            228
            1
            (cast (ptr->int (ptr-cast (ptr-addr-of timespec) : (Ptr u8))) : i64)))]
      (if (< status 0)
        0
        (+ (* (array-ref timespec 0) 1000) (/ (array-ref timespec 1) 1000000))))))

;: Windows raw `QueryPerformanceCounter` timestamp.
(cfg
  windows
  (define (windows-now-ticks) : i64
    (let
      [counter : i64 0]
      [status : i32
        (windows-query-performance-counter
          (unsafe
            (ptr-addr-of counter)))]
      (if (= status (cast 0 : i32))
        0
        counter))))

;: Windows `QueryPerformanceCounter` ticks per second.
(cfg
  windows
  (define (windows-ticks-per-second) : i64
    (let
      [frequency : i64 0]
      [status : i32
        (windows-query-performance-frequency
          (unsafe
            (ptr-addr-of frequency)))]
      (if (= status (cast 0 : i32))
        0
        frequency))))

;: Windows `QueryPerformanceCounter/Frequency` timestamp.
(cfg
  windows
  (define (windows-now-ms) : i64
    (let
      [counter : i64 0]
      [freq : i64 0]
      [counter-ok : i32
        (windows-query-performance-counter
          (unsafe
            (ptr-addr-of counter)))]
      [freq-ok : i32
        (windows-query-performance-frequency
          (unsafe
            (ptr-addr-of freq)))]
      (if (or (= counter-ok (cast 0 : i32)) (= freq-ok (cast 0 : i32)))
        0
        (if (= freq 0)
          0
          (/ (* counter 1000) freq))))))

;: Return a coarse monotonic timestamp in milliseconds.
(define (now-ms) : i64
  (cfg windows (windows-now-ms) (linux-now-ms)))

;: Return a high-resolution monotonic timestamp in platform-native ticks.
;: Windows returns QueryPerformanceCounter ticks; Linux returns nanoseconds.
(define (now-ticks) : i64
  (cfg windows (windows-now-ticks) (linux-now-ticks)))

;: Return the number of `now-ticks` units in one second.
(define (ticks-per-second) : i64
  (cfg windows (windows-ticks-per-second) (linux-ticks-per-second)))

;: Return total allocated bytes since process start.
(define (alloc-total) : i64
  (alloc-total-hook))

;: Return currently live bytes in runtime allocation arenas.
(define (alloc-live) : i64
  (alloc-live-hook))

;: Return the peak live byte count since process start or last peak reset.
(define (alloc-peak) : i64
  (alloc-peak-hook))

;: Reset the peak live byte counter to the current live byte count.
(define (alloc-reset-peak) : unit
  (alloc-reset-peak-hook))

;: Inline test failure helper.
(define (test-fail) : unit
  (/ 1 0)
  unit)

;: Inline test boolean assertion.
(define (test-assert [ok : bool]) : unit
  (if ok
    unit
    (test-fail)))

;: Allocate private dynamic storage so allocation counters have observable work.
(define (test-allocation) : (__tl_dyn-array i64)
  (let
    [items : (__tl_dyn-array i64) (__tl_make-array i64 4)]
    (set! (array-ref items 0) 12)
    items))

(test
  profile-api
  (test-assert (>= (now-ms) 0))
  (test-assert (> (ticks-per-second) 0))
  (test-assert (> (now-ticks) 0))
  (alloc-reset-peak)
  (let
    [before-total : i64 (alloc-total)]
    [before-live : i64 (alloc-live)]
    [items : (__tl_dyn-array i64) (test-allocation)]
    [after-total : i64 (alloc-total)]
    [after-live : i64 (alloc-live)]
    [peak : i64 (alloc-peak)]
    (test-assert (= (array-length items) 4))
    (test-assert (= (array-ref items 0) 12))
    (test-assert (>= after-total before-total))
    (test-assert (>= after-live before-live))
    (test-assert (>= peak after-live))))