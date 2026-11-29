;; Refs #7817. Exercise the normal inline compilation/run path repeatedly in
;; one process. Warming first excludes fixed intern/reader/IR-name tables; the
;; eight measured entries must not retain per-entry compiler owners.
(import compiler_backend_state as be_state)
(import test_cli_core as tltest)
(import test_cli_core_tests as tltest_tests)
(import compiler_driver_core as driver)
(import compiler_load)
(import stdlib.io)
(import stdlib.string)
(import stdlib.profile)

(define (main) : i64
  (let
    [index : i64 0]
    [warm-live : i64 0]
    [target : String (cfg windows "windows-x86_64" "linux-x86_64")]
    ;; A batch captures host config once and borrows it for every entry.
    [invocation : tltest.TestInvocation (tltest.tltest-invocation)]
    [backend-target : be_state.CompilerBackendTarget
      (cfg
        windows
        be_state.CompilerBackendTarget.Windows
        be_state.CompilerBackendTarget.Linux)]
    (compiler_load.compiler-load-session-cache-enable!)
    (compiler_load.compiler-load-session-program-cache-disable!)
    (driver.compiler-driver-reset-file-state!)
    (while (< index 12)
      (unless
        (=
          (tltest.tltest-run-batch-run-path
            "tests/inline/test_batch_retention_leaf.tl"
            (string.copy (& target))
            (tltest_tests.tltest-roots-for-self-test)
            1
            (Scalar)
            backend-target
            (& invocation))
          1)
        (io.panic "test CLI entry memory: inline entry did not pass one test"))
      (+= index 1)
      (when (= index 4) (set! warm-live (profile.alloc-live))))
    (unless
      (> warm-live 0)
      (io.panic "test CLI entry memory: allocation counters are inactive"))
    (unless
      (<= (- (profile.alloc-live) warm-live) 1048576)
      (io.panic "test CLI entry memory: retained bytes grow between entries"))
    42))