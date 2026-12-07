;# Cryptographically secure operating-system random bytes.
;#
;# `fill-random!` fills an exact caller-owned mutable `bytes` view. Linux uses
;# the x86-64 `getrandom` syscall with flags zero in 256-byte requests. Windows
;# resolves `BCryptGenRandom` from the system `bcrypt.dll` through kernel32 at
;# runtime, so binaries retain the audited kernel32/ntdll import boundary.
;#
;# Every host result is checked. Failures wipe the complete valid output view
;# before returning a structured error, and no deterministic generator, clock,
;# identifier, device file, or other fallback is used. A zero-length view
;# succeeds without invoking the host. `stdlib.random`, including
;# `random.from-system`, remains noncryptographic and must never supply keys,
;# nonces, challenges, blinding values, or protocol secrets.
;#
;# Usage: `(import stdlib.crypto_random)`
;#
;# ```typelisp
;# (import stdlib.byte_buf)
;# (import stdlib.crypto_random)
;# (define (main) : i64
;#   (let
;#     [buf : byte_buf.ByteBuf
;#       (byte_buf.from-array (__tl_make-array u8 32))]
;#     (match (crypto_random.fill-random! (byte_buf.as-mut-bytes (&mut buf)))
;#       [(crypto_random.OkFillRandom) 42]
;#       [(crypto_random.ErrFillRandom _) 1])))
;# ```
(import stdlib.byte_buf)
(cfg test (import stdlib.string))
(cfg test (import stdlib.test))

;: Distinct failures returned by cryptographic random-byte fills.
(defenum CryptoRandomError
  (CryptoRandomInvalidLength i64)
  (CryptoRandomInvalidChunkLimit i64)
  (CryptoRandomPointerOverflow i64)
  (CryptoRandomLinuxSystemError i64)
  (CryptoRandomInterruptionExhausted i64)
  (CryptoRandomImpossiblePartial i64 i64)
  (CryptoRandomWindowsLibraryUnavailable u32)
  (CryptoRandomWindowsSymbolUnavailable u32)
  (CryptoRandomWindowsStatus i32)
  (CryptoRandomWindowsUnloadError u32))

;: Result of filling a complete mutable byte range from a cryptographic source.
(defenum ResultFillRandom
  (:must-use)
  (OkFillRandom)
  (ErrFillRandom CryptoRandomError))

;: One response from the checked low-level fill adapter.
;:
;: This surface lets deterministic tests exercise the completion loop without
;: turning deterministic randomness into a mode of the production OS API.
(defenum CryptoRandomHostStep
  (:must-use)
  (CryptoRandomHostFilled i64)
  (CryptoRandomHostInterrupted)
  (CryptoRandomHostFailure CryptoRandomError))

;: Maximum consecutive/total interruptions accepted for one fill operation.
(define (interruption-limit) : i64
  128)

;: Overwrite every byte in a valid caller-designated view with zero.
(define (wipe! [out : (&mut out bytes)]) : unit
  (let
    [n : i64 (byte_buf.bytes-mut-length out)]
    [index : i64 0]
    (while (< index n)
      (byte_buf.bytes-set! out index (cast 0 : u8))
      (set! index (+ index 1)))
    unit))

;: Wipe a valid output view and return `error`.
(define (fill-failure! [out : (&mut out bytes)] [error : CryptoRandomError]) : ResultFillRandom
  (wipe! out)
  (ErrFillRandom error))

;: Check that pointer offsets for the complete nonempty view cannot wrap.
(define (pointer-range-valid? [out : (&mut out bytes)]) : bool
  (let
    [length : i64 (byte_buf.bytes-mut-length out)]
    (if (<= length 0)
      (= length 0)
      (let
        [base : u64
          (unsafe
            (ptr->int (ptr-cast (byte_buf.bytes-mut-data out) : (Ptr u8))))]
        [last-offset : u64 (cast (- length 1) : u64)]
        (and (!= base (cast 0 : u64)) (<= last-offset (- (cast -1 : u64) base)))))))

;: Fill a range through an injected checked host adapter.
;:
;: `max-request` bounds every adapter call. The adapter receives the next
;: unfilled chunk as a checked mutable view and must report how many of its
;: leading bytes it filled; the driver validates that count,
;: advances only after valid progress, bounds interruptions, and wipes on every
;: failure. This is the low-level deterministic test/provider seam; production
;: callers normally use `fill-random!`.
(define (fill-random-with!
  [out : (&mut out bytes)]
  [max-request : i64]
  [fill-chunk : (-> (&mut chunk bytes) CryptoRandomHostStep)]) : ResultFillRandom
  (let
    [length : i64 (byte_buf.bytes-mut-length out)]
    (cond
      [(< length 0) (fill-failure! out (CryptoRandomInvalidLength length))]
      [(<= max-request 0)
        (fill-failure! out (CryptoRandomInvalidChunkLimit max-request))]
      [(= length 0) (OkFillRandom)]
      [else
        (if (not (pointer-range-valid? out))
          (fill-failure! out (CryptoRandomPointerOverflow length))
          (let
            [offset : i64 0]
            [interruptions : i64 0]
            [done : bool false]
            [result : ResultFillRandom (OkFillRandom)]
            (while (not done)
              (let
                [remaining : i64 (- length offset)]
                [requested : i64
                  (if (> remaining max-request)
                    max-request
                    remaining)]
                (match (fill-chunk
                  (byte_buf.bytes-mut-slice-view out offset requested))
                  [(CryptoRandomHostFilled count)
                    (if (or (<= count 0) (> count requested))
                      (begin
                        (set!
                          result
                          (fill-failure!
                            out
                            (CryptoRandomImpossiblePartial count requested)))
                        (set! done true))
                      (begin
                        (set! offset (+ offset count))
                        (if (= offset length)
                          (set! done true)
                          unit)))]
                  [(CryptoRandomHostInterrupted)
                    (set! interruptions (+ interruptions 1))
                    (when
                      (>= interruptions (interruption-limit))
                      (set!
                        result
                        (fill-failure!
                          out
                          (CryptoRandomInterruptionExhausted interruptions)))
                      (set! done true))]
                  [(CryptoRandomHostFailure error)
                    (set! result (fill-failure! out error))
                    (set! done true)])))
            result))])))

;: Linux x86-64 `getrandom` adapter preserving raw negative `-errno` status.
(cfg
  (not windows)
  (define (linux-random-step [chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (let
      [status : i64
        (unsafe
          (syscall
            318
            (cast
              (ptr->int (ptr-cast (byte_buf.bytes-mut-data chunk) : (Ptr u8)))
              : i64)
            (byte_buf.bytes-mut-length chunk)
            0))]
      (cond
        [(= status -4) (CryptoRandomHostInterrupted)]
        [(< status 0)
          (CryptoRandomHostFailure (CryptoRandomLinuxSystemError status))]
        [else (CryptoRandomHostFilled status)]))))

(cfg
  windows
  (unsafe
    (extern (windows-get-system-directory
      [path : (MutPtr u16)]
      [capacity : u32]) : u32 (:symbol "GetSystemDirectoryW"))))

(cfg
  windows
  (unsafe
    (extern (windows-load-system-library
      [path : (Ptr u16)]
      [file : i64]
      [flags : u32]) : i64 (:symbol "LoadLibraryExW"))))

(cfg
  windows
  (unsafe
    (extern (windows-get-module-path
      [module : i64]
      [path : (MutPtr u16)]
      [capacity : u32]) : u32 (:symbol "GetModuleFileNameW"))))

(cfg
  windows
  (unsafe
    (extern (windows-compare-paths
      [left : (Ptr u16)]
      [left-length : i32]
      [right : (Ptr u16)]
      [right-length : i32]
      [ignore-case : i32]) : i32 (:symbol "CompareStringOrdinal"))))

;: Resolve the typed BCryptGenRandom entry once while its DLL is retained.
;: A nullable C pointer preserves lookup failure and the unsafe call effect.
(cfg
  windows
  (unsafe
    (extern (windows-get-proc-address-function [module : i64] [name : (Ptr u8)]) : (CFunc
      unsafe-nullable
      (-> i64 (MutPtr u8) u32 u32 i32)) (:symbol "GetProcAddress"))))

;: Windows kernel32 module-reference release.
(cfg
  windows
  (unsafe
    (extern (windows-free-library [module : i64]) : i32 (:symbol "FreeLibrary"))))

;: Windows kernel32 last-error reader for loader failures.
(cfg windows (extern (windows-get-last-error) : u32 (:symbol "GetLastError")))

;: Return a stack-owned NUL-terminated `bcrypt.dll` spelling.
(cfg
  windows
  (define (windows-bcrypt-library-name) : (Array u16 11)
    (array
      (cast 'b' : u16)
      (cast 'c' : u16)
      (cast 'r' : u16)
      (cast 'y' : u16)
      (cast 'p' : u16)
      (cast 't' : u16)
      (cast '.' : u16)
      (cast 'd' : u16)
      (cast 'l' : u16)
      (cast 'l' : u16)
      (cast '\0' : u16))))

;: Return a stack-owned NUL-terminated `BCryptGenRandom` spelling.
(cfg
  windows
  (define (windows-bcrypt-symbol-name) : (Array u8 16)
    (array
      (cast 'B' : u8)
      (cast 'C' : u8)
      (cast 'r' : u8)
      (cast 'y' : u8)
      (cast 'p' : u8)
      (cast 't' : u8)
      (cast 'G' : u8)
      (cast 'e' : u8)
      (cast 'n' : u8)
      (cast 'R' : u8)
      (cast 'a' : u8)
      (cast 'n' : u8)
      (cast 'd' : u8)
      (cast 'o' : u8)
      (cast 'm' : u8)
      (cast '\0' : u8))))

;: Largest request representable by the Windows `BCryptGenRandom` length parameter.
(cfg
  windows
  (define (windows-request-limit) : i64
    4294967295))

;: Check a complete returned path against the absolute path used for loading.
;: ERROR_INSUFFICIENT_BUFFER denotes incomplete data, ERROR_INVALID_DLL a mismatch.
(cfg
  windows
  (unsafe
    (define (windows-check-bcrypt-path
      [expected : (Ptr u16)]
      [expected-length : i64]
      [actual : (Ptr u16)]
      [actual-length : i64]) : ResultFillRandom
      (unsafe
        (cond
          [(or (<= actual-length 0) (>= actual-length 1024))
            (ErrFillRandom
              (CryptoRandomWindowsLibraryUnavailable (cast 122 : u32)))]
          [(!= (ptr-read (ptr-offset actual actual-length)) (cast 0 : u16))
            (ErrFillRandom
              (CryptoRandomWindowsLibraryUnavailable (cast 122 : u32)))]
          [(!= expected-length actual-length)
            (ErrFillRandom
              (CryptoRandomWindowsLibraryUnavailable (cast 1154 : u32)))]
          [else
            (let
              [comparison : i32
                (windows-compare-paths
                  expected
                  (cast expected-length : i32)
                  actual
                  (cast actual-length : i32)
                  (cast 1 : i32))]
              (cond
                [(= comparison (cast 2 : i32)) (OkFillRandom)]
                [(= comparison (cast 0 : i32))
                  (ErrFillRandom
                    (CryptoRandomWindowsLibraryUnavailable
                      (windows-get-last-error)))]
                [else
                  (ErrFillRandom
                    (CryptoRandomWindowsLibraryUnavailable (cast 1154 : u32)))]))])))))

;: Use the typed export only after the referenced module passes the path check.
(cfg
  windows
  (unsafe
    (define (windows-bcrypt-fill
      [module : i64]
      [expected : (Ptr u16)]
      [expected-length : i64]
      [chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
      (unsafe
        (let
          [actual : (Array u16 1024) (make-array u16 1024)]
          [length : i64
            (cast
              (windows-get-module-path
                module
                (__tl_array-data actual)
                (cast 1024 : u32))
              : i64)]
          (when
            (= length 0)
            (return
              (CryptoRandomHostFailure
                (CryptoRandomWindowsLibraryUnavailable (windows-get-last-error)))))
          (match (windows-check-bcrypt-path
            expected
            expected-length
            (ptr-cast (__tl_array-data actual) : (Ptr u16))
            length)
            [(OkFillRandom) unit]
            [(ErrFillRandom error) (return (CryptoRandomHostFailure error))])
          (let
            [name : (Array u8 16) (windows-bcrypt-symbol-name)]
            [entry : (CFunc unsafe-nullable (-> i64 (MutPtr u8) u32 u32 i32))
              (windows-get-proc-address-function
                module
                (ptr-cast (__tl_array-data name) : (Ptr u8)))]
            (when
              (ptr-null? entry)
              (return
                (CryptoRandomHostFailure
                  (CryptoRandomWindowsSymbolUnavailable
                    (windows-get-last-error)))))
            (let
              [generate : (CFunc
                unsafe-non-null
                (-> i64 (MutPtr u8) u32 u32 i32))
                (c-fn-check entry)]
              [size : i64 (byte_buf.bytes-mut-length chunk)]
              [requested : i64
                (if (> size (windows-request-limit))
                  (windows-request-limit)
                  size)]
              [status : i32
                (generate
                  0
                  (byte_buf.bytes-mut-data chunk)
                  (cast requested : u32)
                  (cast 2 : u32))]
              (if (= status (cast 0 : i32))
                (CryptoRandomHostFilled requested)
                (CryptoRandomHostFailure (CryptoRandomWindowsStatus status))))))))))

;: Construct the absolute UTF-16 path and acquire one System32-only module reference.
(cfg
  windows
  (define (windows-random-step [chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (unsafe
      (let
        [path : (Array u16 1024) (make-array u16 1024)]
        [length : i64
          (cast
            (windows-get-system-directory
              (__tl_array-data path)
              (cast 1024 : u32))
            : i64)]
        (when
          (= length 0)
          (return
            (CryptoRandomHostFailure
              (CryptoRandomWindowsLibraryUnavailable (windows-get-last-error)))))
        (when
          (>= length 1024)
          (return
            (CryptoRandomHostFailure
              (CryptoRandomWindowsLibraryUnavailable (cast 122 : u32)))))
        (when
          (!= (array-ref path length) (cast 0 : u16))
          (return
            (CryptoRandomHostFailure
              (CryptoRandomWindowsLibraryUnavailable (cast 122 : u32)))))
        (let
          [last : u16 (array-ref path (- length 1))]
          [start : i64
            (if (or (= last (cast '\\' : u16)) (= last (cast '/' : u16)))
              length
              (+ length 1))]
          [end : i64 (+ start 10)]
          (when
            (>= end 1024)
            (return
              (CryptoRandomHostFailure
                (CryptoRandomWindowsLibraryUnavailable (cast 122 : u32)))))
          (when
            (> start length)
            (set! (array-ref path length) (cast '\\' : u16)))
          (let
            [name : (Array u16 11) (windows-bcrypt-library-name)]
            [index : i64 0]
            (while (< index 11)
              (set! (array-ref path (+ start index)) (array-ref name index))
              (set! index (+ index 1))))
          (let
            [expected : (Ptr u16) (ptr-cast (__tl_array-data path) : (Ptr u16))]
            ;; LOAD_LIBRARY_SEARCH_SYSTEM32
            [module : i64
              (windows-load-system-library expected 0 (cast 2048 : u32))]
            (when
              (= module 0)
              (return
                (CryptoRandomHostFailure
                  (CryptoRandomWindowsLibraryUnavailable
                    (windows-get-last-error)))))
            (let
              [result : CryptoRandomHostStep
                (windows-bcrypt-fill module expected end chunk)]
              [released : i32 (windows-free-library module)]
              (if (= released (cast 0 : i32))
                (let
                  [error : u32 (windows-get-last-error)]
                  (match result
                    [(CryptoRandomHostFilled _)
                      (CryptoRandomHostFailure
                        (CryptoRandomWindowsUnloadError error))]
                    [_ result]))
                result))))))))

;: Fill every byte in `out` from the platform cryptographic random source.
;:
;: Linux issues requests of at most 256 bytes, the documented small-buffer
;: completion boundary. Windows issues requests of at most `ULONG_MAX`, avoiding
;: truncation at the `BCryptGenRandom` ABI. Zero bytes succeeds without a host
;: call. Success means the complete view was filled; every failure wipes it.
(define (fill-random! [out : (&mut out bytes)]) : ResultFillRandom
  (cfg
    windows
    (fill-random-with! out (windows-request-limit) windows-random-step)
    (fill-random-with! out 256 linux-random-step)))

;: Inline-test adapter invocation count.
(cfg
  test
  (define test-host-call-count : i64
    0))

;: Reset the inline-test adapter state.
(cfg
  test
  (define (test-host-reset!) : unit
    (set! test-host-call-count 0)
    unit))

;: Write `count` deterministic bytes for inline adapter coverage.
(cfg
  test
  (define (test-host-write!
    [chunk : (&mut chunk bytes)]
    [count : i64]
    [base : i64]) : unit
    (let
      [index : i64 0]
      (while (< index count)
        (byte_buf.bytes-set! chunk index (cast (+ base index) : u8))
        (set! index (+ index 1)))
      unit)))

;: Inline-test adapter that completes one request in two partial writes.
(cfg
  test
  (define (test-host-partial [chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (let
      [requested : i64 (byte_buf.bytes-mut-length chunk)]
      [count : i64
        (if (= test-host-call-count 0)
          (if (> requested 2)
            2
            requested)
          requested)]
      (test-host-write! chunk count (+ 40 (* test-host-call-count 10)))
      (set! test-host-call-count (+ test-host-call-count 1))
      (CryptoRandomHostFilled count))))

;: Inline-test adapter that is interrupted twice and then succeeds.
(cfg
  test
  (define (test-host-interrupt-then-fill [chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (set! test-host-call-count (+ test-host-call-count 1))
    (if (<= test-host-call-count 2)
      (CryptoRandomHostInterrupted)
      (let
        [requested : i64 (byte_buf.bytes-mut-length chunk)]
        (test-host-write! chunk requested 70)
        (CryptoRandomHostFilled requested)))))

;: Inline-test adapter that never progresses.
(cfg
  test
  (define (test-host-always-interrupted [_chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (set! test-host-call-count (+ test-host-call-count 1))
    (CryptoRandomHostInterrupted)))

;: Inline-test adapter that reports an impossible zero-byte partial result.
(cfg
  test
  (define (test-host-zero-partial [_chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (CryptoRandomHostFilled 0)))

;: Inline-test adapter for a missing Windows library result.
(cfg
  test
  (define (test-host-missing-library [_chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (CryptoRandomHostFailure
      (CryptoRandomWindowsLibraryUnavailable (cast 126 : u32)))))

;: Inline-test adapter for a missing Windows symbol result.
(cfg
  test
  (define (test-host-missing-symbol [_chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (CryptoRandomHostFailure
      (CryptoRandomWindowsSymbolUnavailable (cast 127 : u32)))))

;: Inline-test adapter for an exact `NTSTATUS` failure result.
(cfg
  test
  (define (test-host-windows-status [_chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (CryptoRandomHostFailure
      (CryptoRandomWindowsStatus (cast -1073741811 : i32)))))

;: Inline-test adapter for an exact raw Linux `-errno` failure result.
(cfg
  test
  (define (test-host-linux-error [_chunk : (&mut chunk bytes)]) : CryptoRandomHostStep
    (CryptoRandomHostFailure (CryptoRandomLinuxSystemError -5))))

;: Fill a test buffer with a sentinel before failure-wipe assertions.
(cfg
  test
  (define (test-fill-sentinel! [buf : (&mut buf byte_buf.ByteBuf)]) : unit
    (let
      [view : (&mut buf bytes) (byte_buf.as-mut-bytes buf)]
      [index : i64 0]
      (while (< index (byte_buf.bytes-mut-length view))
        (byte_buf.bytes-set! view index (cast 165 : u8))
        (set! index (+ index 1))))))

;: Assert that every test-buffer byte equals `expected`.
(cfg
  test
  (define (test-assert-all-bytes
    [buf : (& buf byte_buf.ByteBuf)]
    [expected : i64]
    [message : String]) : unit
    (let
      [index : i64 0]
      (while (< index (byte_buf.len buf))
        (test.assert-i64-eq
          (cast (byte_buf.ref buf index) : i64)
          expected
          (string.copy (& message)))
        (set! index (+ index 1))))))

;: Assert success from the checked fill driver.
(cfg
  test
  (define (test-assert-fill-ok [result : ResultFillRandom]) : unit
    (match result
      [(OkFillRandom) unit]
      [(ErrFillRandom _)
        (test.assert-true false "crypto random fill should succeed")])))

;: Assert the structured interruption-exhaustion result.
(cfg
  test
  (define (test-assert-interruption-error [result : ResultFillRandom]) : unit
    (match result
      [(ErrFillRandom (CryptoRandomInterruptionExhausted count))
        (test.assert-i64-eq count (interruption-limit) "interruption count")]
      [_ (test.assert-true false "expected interruption exhaustion")])))

;: Assert the structured impossible-partial result.
(cfg
  test
  (define (test-assert-impossible-partial [result : ResultFillRandom]) : unit
    (match result
      [(ErrFillRandom (CryptoRandomImpossiblePartial count requested))
        (test.assert-i64-eq count 0 "impossible partial count")
        (test.assert-i64-eq requested 4 "impossible partial request")]
      [_ (test.assert-true false "expected impossible partial result")])))

;: Assert invalid adapter limits and exact Linux status payloads.
(cfg
  test
  (define (test-assert-basic-error [result : ResultFillRandom] [kind : i64]) : unit
    (match result
      [(ErrFillRandom (CryptoRandomInvalidChunkLimit limit))
        (test.assert-i64-eq kind 1 "invalid chunk kind")
        (test.assert-i64-eq limit 0 "invalid chunk limit")]
      [(ErrFillRandom (CryptoRandomLinuxSystemError status))
        (test.assert-i64-eq kind 2 "Linux error kind")
        (test.assert-i64-eq status -5 "exact Linux status")]
      [_ (test.assert-true false "expected basic crypto-random error")])))

;: Assert injected Windows loader/status failures retain exact payloads.
(cfg
  test
  (define (test-assert-windows-error [result : ResultFillRandom] [kind : i64]) : unit
    (match result
      [(ErrFillRandom (CryptoRandomWindowsLibraryUnavailable code))
        (test.assert-i64-eq kind 1 "library error kind")
        (test.assert-i64-eq (cast code : i64) 126 "library error code")]
      [(ErrFillRandom (CryptoRandomWindowsSymbolUnavailable code))
        (test.assert-i64-eq kind 2 "symbol error kind")
        (test.assert-i64-eq (cast code : i64) 127 "symbol error code")]
      [(ErrFillRandom (CryptoRandomWindowsStatus status))
        (test.assert-i64-eq kind 3 "status error kind")
        (test.assert-i64-eq (cast status : i64) -1073741811 "exact NTSTATUS")]
      [_
        (test.assert-true false "expected injected Windows crypto-random error")])))

(cfg
  test
  (test
    crypto-random-driver
    (begin
      (let
        [empty : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 0))]
        (test-host-reset!)
        (test-assert-fill-ok
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut empty))
            4
            test-host-partial))
        (test.assert-i64-eq test-host-call-count 0 "zero length no host call"))
      (let
        [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 6))]
        (test-host-reset!)
        (test-assert-fill-ok
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-partial))
        (test.assert-i64-eq test-host-call-count 2 "partial fill call count")
        (test.assert-i64-eq
          (cast (byte_buf.ref buf 0) : i64)
          40
          "partial first byte")
        (test.assert-i64-eq
          (cast (byte_buf.ref buf 5) : i64)
          53
          "partial final byte"))
      (let
        [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
        (test-host-reset!)
        (test-assert-fill-ok
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-interrupt-then-fill))
        (test.assert-i64-eq test-host-call-count 3 "interruption retry count")
        (test.assert-i64-eq
          (cast (byte_buf.ref buf 3) : i64)
          73
          "interruption retry output"))
      (let
        [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
        (test-fill-sentinel! (&mut buf))
        (test-host-reset!)
        (test-assert-interruption-error
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-always-interrupted))
        (test-assert-all-bytes (& buf) 0 "interruption failure wipes"))
      (let
        [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
        (test-fill-sentinel! (&mut buf))
        (test-assert-impossible-partial
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-zero-partial))
        (test-assert-all-bytes (& buf) 0 "impossible partial wipes"))
      (let
        [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
        (test-fill-sentinel! (&mut buf))
        (test-host-reset!)
        (test-assert-basic-error
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            0
            test-host-partial)
          1)
        (test.assert-i64-eq test-host-call-count 0 "invalid chunk no host call")
        (test-assert-all-bytes (& buf) 0 "invalid chunk wipes")
        (test-fill-sentinel! (&mut buf))
        (test-assert-basic-error
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-linux-error)
          2)
        (test-assert-all-bytes (& buf) 0 "Linux failure wipes"))
      (let
        [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
        (test-fill-sentinel! (&mut buf))
        (test-assert-windows-error
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-missing-library)
          1)
        (test-assert-all-bytes (& buf) 0 "missing library wipes")
        (test-fill-sentinel! (&mut buf))
        (test-assert-windows-error
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-missing-symbol)
          2)
        (test-assert-all-bytes (& buf) 0 "missing symbol wipes")
        (test-fill-sentinel! (&mut buf))
        (test-assert-windows-error
          (fill-random-with!
            (byte_buf.as-mut-bytes (&mut buf))
            4
            test-host-windows-status)
          3)
        (test-assert-all-bytes (& buf) 0 "status failure wipes")))))