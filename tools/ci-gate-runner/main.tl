(import stdlib.io)
(import stdlib.string)
(import process as proc)
(import safety)
(import spmd)

(define (toolchain [first : i64]) : proc.Toolchain
  (proc.Toolchain
    (io.arg first)
    (io.arg (+ first 1))
    (io.arg (+ first 2))
    (io.arg (+ first 3))
    (io.arg (+ first 4))))

(define (main) : i64
  (cond
    [(and (= (io.arg-count) 10) (string.eq (io.arg 1) "safety"))
      (safety.verify (io.arg 2) (io.arg 3) (io.arg 4) (& (toolchain 5)))]
    [(and (= (io.arg-count) 19) (string.eq (io.arg 1) "spmd"))
      (proc.set-watchdog! (io.arg 15))
      (spmd.verify
        (io.arg 2)
        (io.arg 3)
        (spmd.Config
          (io.arg 4)
          (io.arg 5)
          (toolchain 9)
          (io.arg 14)
          (proc.number (io.arg 6) 8)
          (proc.number (io.arg 7) 2147483)
          (proc.number (io.arg 8) 2147483))
        (io.arg 16)
        (io.arg 17)
        (io.arg 18))]
    [(and (= (io.arg-count) 7) (string.eq (io.arg 1) "entry-probe"))
      (proc.set-watchdog! (io.arg 6))
      (if (proc.assemble-link
        (io.arg 2)
        (& (proc.Toolchain (io.arg 3) (io.arg 4) "" "" ""))
        (string.eq (io.arg 5) "spmd")
        (if (string.eq (io.arg 6) "")
          0
          30))
        0
        1)]
    [else
      (io.print-error
        "usage: ci-gate-runner spmd CELLS ROWS COMPILER SYSROOT WORKERS BATCH_SECONDS STEP_SECONDS AS LD ARCHIVE STACK SDE WATCHDOG COFF_PLANS AWK COFF_VALIDATOR\n")
      (io.print-error
        "       ci-gate-runner safety ROWS COUNT COFF_ARTIFACTS AS LD ARCHIVE STACK\n")
      2]))