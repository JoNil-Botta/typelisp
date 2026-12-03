(import build_cli_core as build)
(import cli_event_core as events)
(import stdlib.test)

;; Standalone process so a pending SIGTERM or SIGPIPE cannot affect other
;; tests. The harness starts it with default dispositions for all three.
(define (main) : i64
  (unsafe
    (let
      [terminate : i64 0x4000]
      [mask : i64 0]
      [pipe-fds : (Array i32 2) (make-array i32 2)]
      (test.assert-i64-eq
        (syscall 14 2 (ptr->int (ptr-addr-of terminate)) 0 8)
        0
        "preblock SIGTERM")
      (let
        [added (build.build-package-publication-cancel-enter)]
        (test.assert-i64-eq added 2 "publication only adds SIGINT")
        (test.assert-i64-eq
          (syscall 62 (syscall 39) 15)
          0
          "queue a caller-owned SIGTERM")
        (test.assert-true
          (not (build.build-package-publication-cancelled? added))
          "caller-owned SIGTERM does not cancel publication")
        (test.assert-i64-eq
          (syscall 293 (ptr->int (__tl_array-data pipe-fds)) 0)
          0
          "create event pipe")
        (test.assert-i64-eq
          (syscall 3 (cast (array-ref pipe-fds 0) : i64))
          0
          "close the event reader")
        (test.assert-true
          (!= (events.write-guarded (cast (array-ref pipe-fds 1) : i64) "x") 0)
          "event writer reports a broken pipe")
        (test.assert-i64-eq
          (build.build-package-publication-cancel-leave added)
          0
          "leave publication with pending SIGPIPE")
        (test.assert-i64-eq
          (syscall 14 0 0 (ptr->int (ptr-addr-of mask)) 8)
          0
          "read the restored mask")
        (test.assert-i64-eq
          mask
          0x5000
          "preserve caller and writer signal masks"))
      (let
        [ignored : (Array i64 4) (array 1 0 0 0)]
        (test.assert-i64-eq
          (syscall 13 2 (ptr->int (__tl_array-data ignored)) 0 8)
          0
          "ignore SIGINT")
        (let
          [added (build.build-package-publication-cancel-enter)]
          (test.assert-i64-eq added 0 "ignored SIGINT permits publication")
          (test.assert-i64-eq
            (build.build-package-publication-cancel-leave added)
            0
            "leave publication with no added signals")))
      0)))