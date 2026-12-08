;; Refs #7817. Exercise the normal inline compilation/run path repeatedly in
;; one process. Warming first excludes fixed intern/reader/IR-name tables.
;; After warm-up no entry may leave compiler-owned bytes live, not even until
;; the next entry: the larger entry's parse, typecheck and register-allocation
;; caches must be retired by its own finish. The only caller allocation per
;; entry is the moved source path, whose exact cost is measured below.
(import compiler_backend_state as be_state)
(import test_cli_core as tltest)
(import test_cli_core_tests as tltest_tests)
(import compiler_driver_core as driver)
(import compiler_load)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.profile)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)

(define memory-smoke-leaf : i64
  0)
(define memory-smoke-larger : i64
  1)

(define (memory-smoke-path [kind : i64]) : String
  (if (= kind memory-smoke-leaf)
    (string.copy "tests/inline/test_batch_retention_leaf.tl")
    (string.copy "tests/inline/process_borrowed_imported_layout.tl")))

(define (memory-smoke-tests [kind : i64]) : i64
  (if (= kind memory-smoke-leaf)
    1
    2))

;; Bytes one source-path copy adds to the caller's arena.
(define (memory-smoke-path-cost [kind : i64]) : i64
  (let
    [before : i64 (profile.alloc-live)]
    [_path : String (memory-smoke-path kind)]
    (- (profile.alloc-live) before)))

(define (main) : i64
  (let
    [index : i64 0]
    [warm-live : i64 0]
    [caller-bytes : i64 0]
    [leaf-cost : i64 (memory-smoke-path-cost memory-smoke-leaf)]
    [larger-cost : i64 (memory-smoke-path-cost memory-smoke-larger)]
    [target : String
      (string.copy (cfg windows "windows-x86_64" "linux-x86_64"))]
    [roots : cli_svec.Vec (tltest_tests.tltest-roots-for-self-test)]
    ;; A batch captures host config and execution state once.
    [invocation : tltest.TestInvocation (tltest.tltest-invocation)]
    [backend-target : be_state.CompilerBackendTarget
      (cfg
        windows
        be_state.CompilerBackendTarget.Windows
        be_state.CompilerBackendTarget.Linux)]
    (compiler_load.compiler-load-session-cache-enable!)
    (compiler_load.compiler-load-session-program-cache-disable!)
    (driver.compiler-driver-reset-file-state!)
    ;; Entries alternate leaf and larger, starting and warming up on a leaf.
    (while (< index 12)
      (let
        [kind : i64 (% index 2)]
        (+=
          caller-bytes
          (if (= kind memory-smoke-leaf)
            leaf-cost
            larger-cost))
        (unless
          (=
            (tltest.tltest-run-batch-run-path-ref
              (memory-smoke-path kind)
              (& target)
              (& roots)
              1
              (Scalar)
              backend-target
              false
              (&mut invocation))
            (memory-smoke-tests kind))
          (io.panic
            "test CLI entry memory: inline entry did not pass its tests")))
      (+= index 1)
      (if (= index 5)
        (begin
          (set! warm-live (profile.alloc-live))
          (set! caller-bytes 0))
        (when
          (> index 5)
          (let
            [retained : i64 (- (- (profile.alloc-live) warm-live) caller-bytes)]
            (unless
              (= retained 0)
              (io.panic
                (str_cat.str-cat
                  "test CLI entry memory: entry "
                  (string.int->string index)
                  " left "
                  (string.int->string retained)
                  " compiler-owned bytes live beyond warm-up")))))))
    (unless
      (and (> warm-live 0) (> leaf-cost 0) (> larger-cost 0))
      (io.panic "test CLI entry memory: allocation counters are inactive"))
    42))