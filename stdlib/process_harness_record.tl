;# stdlib/process_harness_record.tl - Shared wire layout for the isolated test harness.
;#
;# Defines the fixed-size shared-memory record layout, validation predicates,
;# and low-level section mapping helpers shared by the test coordinator and
;# generated child test executables.
;: Total byte size of the shared-memory harness result channel.
(define channel-bytes : i64
  262144)

;: Maximum number of test cases supported in one legacy batch harness run.
(define max-legacy-cases : i64
  4096)

;: Maximum diagnostic message bytes stored for a single isolated test case.
(define case-message-cap : i64
  4024)

;: Maximum aggregate diagnostic message bytes stored for a legacy batch run.
(define legacy-message-cap : i64
  65536)

;: Launch selection parameters exchanged between the coordinator and child harness.
(defstruct Selection
  (launch i64)
  (file i64)
  (ordinal i64)
  (legacy-count i64)
  (fail-fast bool))

;: Return whether `s` describes a valid single-case or legacy-batch harness launch.
(define (valid-selection? [s : (& Selection)]) : bool
  (and
    (> s.launch 0)
    (>= s.file 0)
    (if (= s.ordinal -1)
      (and (>= s.legacy-count 0) (<= s.legacy-count max-legacy-cases))
      (and (>= s.ordinal 0) (= s.legacy-count 0) (not s.fail-fast)))))

;: Header stored at the start of the shared-memory harness result channel.
(defstruct Record
  (phase i64)
  (version i64)
  (bytes i64)
  (selection Selection)
  (status i64)
  (message-length i64)
  (message-overflow i64)
  (active-ordinal i64))

;: Per-case summary entry stored after `Record` during legacy batch runs.
(defstruct LegacyCase
  (status i64)
  (message-start i64)
  (message-length i64)
  (message-overflow i64))

;: Return whether `record` matches the expected protocol version, size, and selection `s`.
(define (matching-record? [record : (& Record)] [s : (& Selection)]) : bool
  (and
    (= record.version 1)
    (= record.bytes channel-bytes)
    (valid-selection? s)
    (= record.selection.launch s.launch)
    (= record.selection.file s.file)
    (= record.selection.ordinal s.ordinal)
    (= record.selection.legacy-count s.legacy-count)
    (= record.selection.fail-fast s.fail-fast)))

;: Return whether `record` represents a complete child report matching `s` and `status`.
(define (completed? [record : (& Record)] [s : (& Selection)] [status : i64]) : bool
  (and
    (= record.phase 2)
    (matching-record? record s)
    (or (= status 0) (= status 1))
    (= record.status status)
    (= record.active-ordinal -1)
    (>= record.message-length 0)
    (<=
      record.message-length
      (if (= s.ordinal -1)
        legacy-message-cap
        case-message-cap))
    (or (= record.message-overflow 0) (= record.message-overflow 1))))

;: Write the initial launch selection header at `address` before resuming the child.
(unsafe
  (define (select! [address : i64] [s : Selection]) : unit
    (unsafe
      (ptr-write!
        (int->ptr address : (MutPtr Record))
        (Record 1 1 channel-bytes s -1 0 0 -1)))))

;: Consume and clear the launch selector from `address` before running initializers.
;: Partial legacy reporting starts at case dispatch using the returned private copy.
(unsafe
  (define (consume! [address : i64]) : Selection
    (unsafe
      (let
        [p : (MutPtr Record) (int->ptr address : (MutPtr Record))]
        [header : Record (ptr-read p)]
        [blank : Selection (Selection 0 0 0 0 false)]
        (ptr-write! p (Record 0 0 0 blank 0 0 0 -1))
        (if (and
          (= header.phase 1)
          (matching-record? (& header) (& header.selection))
          (= header.status -1)
          (= header.message-length 0)
          (= header.message-overflow 0)
          (= header.active-ordinal -1))
          header.selection
          (Selection 0 0 0 0 false))))))

;: Publish a child completion or in-progress report header at `address` with release ordering.
(unsafe
  (define (write-report!
    [address : i64]
    [s : Selection]
    [status : i64]
    [message-length : i64]
    [message-overflow : bool]
    [active-ordinal : i64]
    [phase : i64]) : unit
    (unsafe
      (let
        [p : (MutPtr Record) (int->ptr address : (MutPtr Record))]
        (ptr-write!
          p
          (Record
            0
            1
            channel-bytes
            s
            status
            message-length
            (if message-overflow
              1
              0)
            active-ordinal))
        (atomic-store! (ptr-cast p : (MutPtr i64)) phase)))))

;: Return the byte offset from the channel base to the `ordinal`-th `LegacyCase` slot.
(define (legacy-case-offset [ordinal : i64]) : i64
  (+
    (comptime (size-of (type Record)))
    (* ordinal (comptime (size-of (type LegacyCase))))))

;: Map a Linux harness channel file descriptor into the current process.
(cfg
  linux
  (unsafe
    (define (map-section [fd : i64]) : i64
      (unsafe
        (syscall 9 0 channel-bytes 3 1 fd 0)))))

;: Unmap a Linux harness channel view at `address`.
(cfg
  linux
  (unsafe
    (define (unmap [address : i64]) : bool
      (unsafe
        (= (syscall 11 address channel-bytes) 0)))))

;: Unmap a mapped view of a Windows file mapping section.
(cfg
  windows
  (unsafe
    (extern (unmap-view [address : i64]) : i32 (:symbol "UnmapViewOfFile"))))

;: Fixed virtual address where Windows child harnesses receive their mapped channel.
(cfg
  windows
  (define bootstrap-address : i64
    0x420000000000))

;: Unmap a Windows harness channel view at `address`.
(cfg
  windows
  (unsafe
    (define (unmap [address : i64]) : bool
      (unsafe
        (!= (unmap-view address) 0)))))