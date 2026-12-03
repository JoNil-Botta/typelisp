;; Appended to the private record declarations by the executable test route.
;; This source is included only by the coordinator.
(cfg
  test-harness-fragment
  (cfg
    linux
    (unsafe
      (define (open-child-view) : i64
        (unsafe
          (let
            [address : i64
              (if (and
                (= (syscall 72 3 1034) 7)
                (= (syscall 8 3 0 2) channel-bytes))
                (map-section 3)
                -1)]
            [closed : i64 (syscall 3 3)]
            (when (<= address 0) (return 0))
            (if (and (= closed 0) (= (syscall 28 address channel-bytes 10) 0))
              address
              (begin
                (unmap address)
                0))))))))

(cfg
  test-harness-fragment
  (cfg
    windows
    (unsafe
      (extern (virtual-query [address : i64] [info : (MutPtr i64)] [size : i64]) : i64 (:symbol "VirtualQuery")))))

(cfg
  test-harness-fragment
  (cfg
    windows
    (unsafe
      (define (open-child-view) : i64
        (unsafe
          (let
            [info : (Array i64 6) (make-array i64 6)]
            (if (and
              (= (virtual-query bootstrap-address (__tl_array-data info) 48) 48)
              (= (array-ref info 0) bootstrap-address)
              (= (array-ref info 1) bootstrap-address)
              (= (array-ref info 3) channel-bytes)
              (= (array-ref info 4) 0x400001000)
              (= (bit-and (array-ref info 5) 0xffffffff) 0x40000))
              bootstrap-address
              0)))))))

(cfg
  test-harness-fragment
  (define child-view : i64
    0))

;; These scalars have static storage. An aggregate initializer would run
;; after the hook and overwrite the selection.
(cfg
  test-harness-fragment
  (define child-launch : i64
    0))
(cfg
  test-harness-fragment
  (define child-file : i64
    0))
(cfg
  test-harness-fragment
  (define child-ordinal : i64
    -2))
(cfg
  test-harness-fragment
  (define child-legacy-count : i64
    0))
(cfg
  test-harness-fragment
  (define child-fail-fast : bool
    false))

(cfg
  test-harness-fragment
  (define (bootstrap-selection!)
    (:export-symbol "__tl_test_harness_bootstrap") : unit
    (unsafe
      (let
        [address : i64 (open-child-view)]
        (when
          (> address 0)
          (let
            [selection : Selection (consume! address)]
            (if (valid-selection? (& selection))
              (begin
                (set! child-view address)
                (set! child-launch selection.launch)
                (set! child-file selection.file)
                (set! child-ordinal selection.ordinal)
                (set! child-legacy-count selection.legacy-count)
                (set! child-fail-fast selection.fail-fast))
              (begin
                (unmap address)
                unit))))))))

(cfg
  test-harness-fragment
  (define (selected-file) : i64
    (if (> child-launch 0)
      child-file
      -1)))

(cfg
  test-harness-fragment
  (define (selected-ordinal) : i64
    (if (> child-launch 0)
      child-ordinal
      -2)))

(cfg
  test-harness-fragment
  (define child-message-length : i64
    0))
(cfg
  test-harness-fragment
  (define child-message-overflow : bool
    false))
(cfg
  test-harness-fragment
  (define child-message-start : i64
    0))
(cfg
  test-harness-fragment
  (define child-legacy-failed : bool
    false))

(cfg
  test-harness-fragment
  (define (child-selection) : Selection
    (Selection
      child-launch
      child-file
      child-ordinal
      child-legacy-count
      child-fail-fast)))

(cfg
  test-harness-fragment
  (define (case-message-address) : i64
    (+
      (+ child-view (legacy-case-offset child-legacy-count))
      child-message-start)))

(cfg
  test-harness-fragment
  (define (case-message-capacity) : i64
    (let
      [remaining : i64 (- legacy-message-cap child-message-start)]
      (if (and (= child-ordinal -1) (< remaining case-message-cap))
        remaining
        case-message-cap))))

(cfg
  test-harness-fragment
  (define (retain-case-message! [length : i64] [exceeded? : bool]) : unit
    (set! child-message-length length)
    (set! child-message-overflow exceeded?)))

(cfg
  test-harness-fragment
  (define (legacy-halted?) : bool
    (and child-fail-fast child-legacy-failed)))

(cfg
  test-harness-fragment
  (define (begin-legacy-case! [ordinal : i64]) : unit
    (set! child-message-length 0)
    (set! child-message-overflow false)
    (unsafe
      (write-report!
        child-view
        (child-selection)
        -1
        child-message-start
        false
        ordinal
        3))
    unit))

(cfg
  test-harness-fragment
  (define (finish-legacy-case!
    [ordinal : i64]
    [status : i64]
    [expects-failure? : bool]) : unit
    (when
      (and (>= ordinal 0) (< ordinal child-legacy-count))
      (unsafe
        (ptr-write!
          (int->ptr
            (+ child-view (legacy-case-offset ordinal))
            : (MutPtr LegacyCase))
          (LegacyCase
            (+ status 1)
            child-message-start
            child-message-length
            (if child-message-overflow
              1
              0))))
      (when
        (or child-message-overflow (!= (= status 1) expects-failure?))
        (set! child-legacy-failed true))
      (+= child-message-start child-message-length)
      (set! child-message-length 0)
      (write-legacy-progress!))
    unit))

(cfg
  test-harness-fragment
  (define (write-legacy-progress!) : unit
    (unsafe
      (write-report!
        child-view
        (child-selection)
        -1
        child-message-start
        false
        -1
        3))))

(cfg
  test-harness-fragment
  (define (legacy-status) : i64
    (if child-legacy-failed
      1
      0)))

(cfg
  test-harness-fragment
  (define (commit-status! [status : i64]) : i64
    (let
      [address : i64 child-view]
      [valid? : bool (and (> address 0) (or (= status 0) (= status 1)))]
      (when
        valid?
        (unsafe
          (write-report!
            address
            (child-selection)
            status
            (+ child-message-start child-message-length)
            child-message-overflow
            -1
            2))
        (set! child-view 0))
      (if (and
        valid?
        (unsafe
          (unmap address)))
        status
        2))))