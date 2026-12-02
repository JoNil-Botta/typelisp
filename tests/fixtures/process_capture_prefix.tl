(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.process_runtime as capture)
(cfg
  process-linux-test-hooks
  (import tests.integration.process_runtime_linux_hooks as hooks))

;; Exceed both the Win32 DWORD range and the fixture's memory budget.
(define sparse-size : i64
  4294967299)

(define (require [ok : bool] [message : String]) : unit
  (unless ok (io.panic (& message))))

(cfg
  windows
  (unsafe
    (extern (set-sparse
      [file : i64]
      [code : i32]
      [input : i64]
      [input-size : i32]
      [output : i64]
      [output-size : i32]
      [transferred : (MutPtr i32)]
      [overlapped : i64]) : i32 (:symbol "DeviceIoControl"))))

(define (create-capture [name : String] [_access : i64]) : i64
  (unsafe
    (let
      [c-name : (__tl_dyn-array u8) (io.c-string (& name))]
      [file : i64
        (cfg
          windows
          (capture.win-create-file
            (io.array-const-ptr c-name)
            _access
            0
            0
            1
            0x4000100
            0)
          (capture.linux-raw-memfd (capture.array-u8-addr (& c-name)) 0))]
      (require (>= file 0) "create capture")
      file)))

(define (write-binary [file : i64] [first : u8]) : unit
  (unsafe
    (let
      [data : (Array u8 3) (array first (cast 0 : u8) (cast 255 : u8))]
      [source : (Ptr u8) (ptr-cast (ptr-addr-of data) : (Ptr u8))]
      [_written : i32 0]
      [count : i64
        (cfg
          windows
          (if (=
            (io.io-win-write-file file source 3 (ptr-addr-of _written) 0)
            0)
            -1
            (cast _written : i64))
          (syscall 1 file (cast (ptr->int source) : i64) 3))]
      (require (= count 3) "write capture"))))

(define (make-sparse [file : i64]) : unit
  (unsafe
    (cfg
      windows
      (let
        [transferred : i32 0]
        [position : i64 0]
        (require
          (!= (set-sparse file 0x900c4 0 0 0 0 (ptr-addr-of transferred) 0) 0)
          "mark sparse")
        (require
          (!=
            (capture.win-set-file-pointer-ex
              file
              (- sparse-size 3)
              (ptr-addr-of position)
              0)
            0)
          "sparse seek")
        (require (= position (- sparse-size 3)) "sparse seek position")
        (write-binary file (cast 1 : u8)))
      (require (= (syscall 77 file sparse-size) 0) "sparse truncate"))))

(define (close-capture [file : i64]) : unit
  (unsafe
    (cfg
      windows
      (require (!= (capture.win-close-handle file) 0) "caller closes handle")
      (require (= (capture.linux-raw-close file) 0) "caller closes descriptor"))))

(define (expect-prefix
  [file : i64]
  [cap : i64]
  [observed : i64]
  [retained : i64]) : capture.ProcessCapturePrefix
  (match (unsafe
    (capture.read-capture-prefix file cap))
    [(CapturePrefixOk prefix)
      (require (= prefix.observed observed) "observed bytes")
      (require (= prefix.retained retained) "retained bytes")
      (require (= prefix.exceeded (> observed cap)) "exceeded flag")
      (require (= (byte_buf.length (& prefix.bytes)) retained) "prefix length")
      (require
        (= (byte_buf.capacity (& prefix.bytes)) retained)
        "prefix allocation")
      prefix]
    [(CapturePrefixFailed _) (io.panic "expected capture prefix")]))

(define (expect-error [file : i64] [cap : i64]) : capture.ProcessCaptureError
  (match (unsafe
    (capture.read-capture-prefix file cap))
    [(CapturePrefixFailed error) error]
    [(CapturePrefixOk _) (io.panic "expected capture failure")]))

(define (check-native) : unit
  (let
    [stdout : i64 (create-capture "stdout.capture" 0xc0000000)]
    [stderr : i64 (create-capture "stderr.capture" 0xc0000000)]
    (expect-prefix stdout 0 0 0)
    (write-binary stdout (cast 65 : u8))
    (unsafe
      ;; Move the shared cursor away from EOF, then write through it after
      ;; observing the size. A seek-to-end implementation would append instead.
      (require (= (capture.capture-seek stdout 0) 0) "rewind for size check")
      (require (= (capture.capture-size stdout) 3) "live capture size")
      (write-binary stdout (cast 65 : u8))
      (require (= (capture.capture-size stdout) 3) "size leaves cursor intact")
      (require (< (capture.capture-size -1) 0) "invalid capture size"))
    (write-binary stderr (cast 66 : u8))
    (expect-prefix stdout 0 3 0)
    (let
      [exact : capture.ProcessCapturePrefix (expect-prefix stdout 3 3 3)]
      [clipped : capture.ProcessCapturePrefix (expect-prefix stderr 2 3 2)]
      (make-sparse stdout)
      (unsafe
        (match (capture.capture-sizes stdout stderr)
          [(CaptureSizesOk sizes)
            (require
              (= sizes.stdout-bytes sparse-size)
              "full-width stdout size")
            (require (= sizes.stderr-bytes 3) "independent stderr size")]
          [_ (io.panic "expected both capture sizes")])
        (match (capture.capture-sizes stdout -1)
          [(CaptureSizeFailed (CaptureStderr) code)
            (require (< code 0) "native stderr size failure")]
          [_ (io.panic "expected stderr size failure")]))
      (let
        [sparse : capture.ProcessCapturePrefix
          (expect-prefix stdout 1048577 sparse-size 1048577)]
        (require
          (= (byte_buf.ref (& sparse.bytes) 0) (cast 65 : u8))
          "sparse prefix")
        (require
          (= (byte_buf.ref (& sparse.bytes) 1048576) 0)
          "sparse second chunk"))
      (match (unsafe
        (capture.read-capture-prefixes stdout stderr 1 3))
        [(CapturePrefixesOk prefixes)
          (require
            (and
              (= prefixes.stdout.observed sparse-size)
              (= prefixes.stdout.retained 1)
              prefixes.stdout.exceeded
              (= (byte_buf.ref (& prefixes.stdout.bytes) 0) 65))
            "bounded stdout prefix")
          (require
            (and
              (= prefixes.stderr.observed 3)
              (= prefixes.stderr.retained 3)
              (not prefixes.stderr.exceeded)
              (= (byte_buf.ref (& prefixes.stderr.bytes) 0) 66))
            "exact stderr prefix")]
        [_ (io.panic "expected both capture prefixes")])
      (match (unsafe
        (capture.read-capture-prefixes stdout -1 1 3))
        [(CaptureStreamReadFailed (CaptureStderr) (CaptureSeekFailed code))
          (require (< code 0) "native stderr seek failure")]
        [_ (io.panic "expected typed stderr readback failure")])
      (close-capture stdout)
      (close-capture stderr)
      (require
        (= (byte_buf.ref (& exact.bytes) 0) 65)
        "stdout prefix after close")
      (require (= (byte_buf.ref (& exact.bytes) 1) 0) "NUL byte")
      (require (= (byte_buf.ref (& exact.bytes) 2) 255) "non-UTF-8 byte")
      (require (= (byte_buf.ref (& clipped.bytes) 0) 66) "independent stderr")
      (require (= (byte_buf.ref (& clipped.bytes) 1) 0) "clipped NUL"))
    (match (expect-error -1 0)
      [(CaptureSeekFailed code) (require (< code 0) "native seek status")]
      [_ (io.panic "expected native seek failure")])
    (cfg
      windows
      (let
        [file : i64 (create-capture "write-only.capture" 0x40000000)]
        (write-binary file (cast 67 : u8))
        (match (expect-error file 3)
          [(CaptureReadFailed code)
            (require (= code -5) "native Windows access denied")]
          [_ (io.panic "expected native Windows read failure")])
        (close-capture file))
      unit)))

(cfg
  process-linux-test-hooks
  (define (check-faults) : unit
    (let
      [file : i64 (create-capture "fault.capture" 0xc0000000)]
      [seek-id : i64 capture.process-linux-syscall-capture-seek]
      [read-id : i64 capture.process-linux-syscall-capture-read]
      (write-binary file (cast 65 : u8))
      (hooks.reset!)
      (match (expect-error file -1)
        [(CaptureInvalidCap cap) (require (= cap -1) "negative cap")]
        [_ (io.panic "expected invalid cap")])
      (match (expect-error file 9223372036854775807)
        [(CaptureInvalidCap cap)
          (require (= cap 9223372036854775807) "overflowing cap")]
        [_ (io.panic "expected overflowing cap failure")])
      (require (= (hooks.call-count seek-id) 0) "invalid cap precedes seek")
      (expect-prefix file 0 3 0)
      (require (= (hooks.call-count read-id) 0) "zero cap skips read")
      (hooks.reset!)
      (hooks.fail-on! seek-id 1 -9223372036854775807)
      (hooks.fail-second-on! seek-id 4 -9223372036854775807)
      (expect-prefix file 2 9223372036854775807 2)
      (hooks.reset!)
      (hooks.fail-on! seek-id 1 9223372036854775807)
      (match (expect-error file 2)
        [(CaptureSeekFailed code)
          (require (= code -9223372036854775807) "invalid observed length")]
        [_ (io.panic "expected invalid length failure")])
      (require (= (hooks.call-count read-id) 0) "invalid length precedes read")
      (hooks.reset!)
      (hooks.fail-on! seek-id 2 -1)
      (match (expect-error file 2)
        [(CapturePositionChanged expected actual)
          (require (and (= expected 0) (= actual 1)) "rewind position")]
        [_ (io.panic "expected rewind failure")])
      (require (= (hooks.call-count read-id) 0) "invalid rewind precedes read")
      (hooks.reset!)
      (hooks.fail-on! seek-id 3 -1)
      (match (expect-error file 2)
        [(CapturePositionChanged expected actual)
          (require (and (= expected 2) (= actual 1)) "final cursor")]
        [_ (io.panic "expected cursor change")])
      (hooks.reset!)
      (hooks.fail-on! seek-id 4 -4)
      (match (expect-error file 2)
        [(CaptureSizeChanged expected actual)
          (require (and (= expected 3) (= actual 4)) "final size")]
        [_ (io.panic "expected size change")])
      (hooks.reset!)
      (hooks.fail-on! seek-id 1 4)
      (hooks.fail-second-on! read-id 1 4)
      (expect-prefix file 2 3 2)
      (hooks.reset!)
      (hooks.set-read-max! 1)
      (match (expect-error file 2)
        [(CaptureShortRead requested actual)
          (require (and (= requested 2) (= actual 1)) "short read count")]
        [_ (io.panic "expected positive short read failure")])
      (hooks.reset!)
      (hooks.fail-on! read-id 1 0)
      (match (expect-error file 2)
        [(CaptureShortRead requested actual)
          (require (and (= requested 2) (= actual 0)) "early EOF count")]
        [_ (io.panic "expected early EOF failure")])
      (hooks.reset!)
      (hooks.fail-on! read-id 1 -3)
      (match (expect-error file 2)
        [(CaptureInvalidReadCount requested actual)
          (require (and (= requested 2) (= actual 3)) "impossible read count")]
        [_ (io.panic "expected invalid read count")])
      (hooks.reset!)
      (hooks.fail-on! read-id 1 5)
      (match (expect-error file 2)
        [(CaptureReadFailed code) (require (= code -5) "read error status")]
        [_ (io.panic "expected read error")])
      (expect-prefix file 2 3 2)
      (close-capture file))))

(define (main) : i64
  (check-native)
  (cfg process-linux-test-hooks (check-faults))
  0)