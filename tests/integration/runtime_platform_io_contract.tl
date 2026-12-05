(import stdlib.ffi)
(import stdlib.profile)
(import stdlib.runtime)

;; Linux reports the pipe capacity in bytes. An empty nonblocking pipe can
;; accept a prefix of a larger write and rejects a second write when full.
(cfg
  linux
  (define (partial-write?) : bool
    (let
      [fds : (Array i32 2) (array (cast 0 : i32) (cast 0 : i32))]
      (unsafe
        (when
          (!=
            (syscall
              293
              (runtime.ptr-arg (ptr-cast (ptr-addr-of fds) : (Ptr u8)))
              2048)
            0)
          (return false))
        (let
          [reader : i64 (cast (array-ref fds 0) : i64)]
          [writer : i64 (cast (array-ref fds 1) : i64)]
          [capacity : i64 (syscall 72 writer 1032)]
          [fits? : bool (and (> capacity 0) (<= capacity 16777216))]
          [checked : bool
            (if fits?
              (let
                [size : i64 (+ capacity 1)]
                [bytes : (__tl_dyn-array u8) (__tl_make-array u8 size)]
                [data : (Ptr u8) (ptr-cast (__tl_array-data bytes) : (Ptr u8))]
                [written : i64 (runtime.os-write writer data size)]
                (and
                  (= written capacity)
                  (= (runtime.os-write writer data 1) -11)))
              false)]
          (syscall 3 reader)
          (syscall 3 writer)
          checked)))))

;; The kernel consumes a live NUL-terminated arena copy as a pathname.
(cfg
  linux
  (define (platform-ok?) : bool
    (let
      [path : (Ptr u8) (ffi.cstr "/dev/null")]
      [file : i64
        (unsafe
          (syscall 2 (runtime.ptr-arg path) 0 0))]
      (when (< file 0) (return false))
      (unless (partial-write?) (return false))
      (unless
        (=
          (unsafe
            (syscall 3 file))
          0)
        (return false))
      (unless (= (profile.linux-ticks-per-second) 1000000000) (return false))
      (let
        [first : i64 (profile.linux-now-ticks)]
        [ms : i64 (profile.linux-now-ms)]
        [last : i64 (profile.linux-now-ticks)]
        (and (> first 0) (>= ms (/ first 1000000)) (<= ms (/ last 1000000)))))))

(cfg
  windows
  (define (platform-ok?) : bool
    (let
      [stdout : i64 (runtime.runtime-windows-get-std-handle (cast -11 : i32))]
      [freq : i64 0]
      [ok : i32
        (profile.windows-query-performance-frequency
          (unsafe
            (ptr-addr-of freq)))]
      (and
        (= (runtime.runtime-windows-fd-handle 1) stdout)
        (= (runtime.runtime-windows-fd-handle 17) 17)
        (!= ok (cast 0 : i32))
        (= (profile.windows-ticks-per-second) freq)
        (> freq 0)))))

(define (main) : i64
  (unless (platform-ok?) (return 1))
  (unsafe
    (let
      [bytes : (Ptr u8) (ffi.cstr "ab")]
      (unless (= (runtime.os-write 1 bytes 0) 0) (return 2))
      (unless (= (runtime.os-write 1 bytes 2) 2) (return 3))))
  (runtime.os-exit 42))