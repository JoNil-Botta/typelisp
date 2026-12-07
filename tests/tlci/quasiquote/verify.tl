;; Run from the repository root. Pass the path to a compiler built with
;; compiler-build-identity, compile-profile, dependency-tlci-verification and
;; embedded-stdlib-tlci, then the path to a copy of the producer and consumer
;; fixtures. Every case must dispatch natively. Each route's consumer assembly
;; is saved as `<case>.native.s` / `<case>.source.s` beside the fixtures for
;; the gate's function-body comparison.
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.process)
(import stdlib.str_cat)
(import stdlib.string)

(defstruct QuasiquoteCase
  (name String)
  (native-result String))

(define (profile-count-one? [profile : (& profile str)] [counter : (& str)]) : bool
  (string.contains
    profile
    (str_cat.str-cat
      "compile-profile|typecheck.macro.dependency_tlci_"
      counter
      "|1|")))

(define (verify-route
  [compiler : (& str)]
  [fixtures : (& str)]
  [fixture : (& fixture QuasiquoteCase)]
  [forced-source? : bool]) : unit
  (let
    [manifest : String (str_cat.str-cat fixtures "/consumer/typelisp.pkg")]
    [build-args : process.ProcessStringList
      (process.ProcessStringList
        (__tl_make-array
          "build"
          "--manifest-path"
          manifest
          "--backend-mode"
          "scalar"
          "--opt-level"
          "0"
          "--stdlib-root"
          "stdlib"
          "--cfg"
          (str_cat.str-cat "template-" fixture.name)))]
    [command : process.ProcessCommand
      (process.command-with-env
        (process.command-with-env
          (process.command (string.copy compiler) build-args)
          "TYPELISP_DEPENDENCY_TLCI_VERIFY"
          "1")
        "TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE"
        (if forced-source?
          "1"
          "0"))]
    (match (process.output command)
      [(OkProcessOutput output)
        (let
          [profile : String (process.output-stderr output)]
          [dispatched? : bool
            (profile-count-one? (& profile) "native_dispatches")]
          [fallback? : bool
            (profile-count-one? (& profile) "interpreted_fallbacks")]
          [has-native-result? : bool
            (if (string.eq fixture.native-result "")
              false
              (profile-count-one? (& profile) fixture.native-result))]
          (unless
            (and
              (= (process.output-status output) 0)
              (string.contains
                (& profile)
                "phase=prepared|requests=1|entries=1|")
              (if forced-source?
                (and
                  (string.contains (& profile) "|tli-force-source=1")
                  (not dispatched?)
                  fallback?
                  (not has-native-result?))
                (and
                  dispatched?
                  (if (string.eq fixture.native-result "")
                    fallback?
                    (and has-native-result? (not fallback?))))))
            (io.print-error profile)
            (io.panic
              (str_cat.str-cat "unexpected TLCI route for " fixture.name "\n"))))]
      [(ErrProcessOutput _) (io.panic "could not launch compiler\n")])
    (let
      [binary : String
        (str_cat.str-cat
          fixtures
          "/consumer/target/dev/quasiquote_consumer"
          (cfg windows ".exe" ""))]
      (unless
        (process.result-output-eq?
          (process.output (process.command binary (process.args-empty)))
          42
          ""
          "")
        (io.panic
          (str_cat.str-cat "unexpected runtime result for " fixture.name "\n")))
      (let
        [assembly : byte_buf.ByteBuf
          (io.read-file
            (str_cat.str-cat
              fixtures
              "/consumer/target/dev/quasiquote_consumer.s"))]
        [route : String
          (if forced-source?
            ".source.s"
            ".native.s")]
        [saved : String (str_cat.str-cat fixtures "/" fixture.name route)]
        (io.write-file (& saved) (byte_buf.as-bytes (& assembly)))))))

(define (main) : i64
  (unless
    (= (io.arg-count) 3)
    (io.panic "usage: verify <profile compiler> <staged fixture root>\n"))
  (let
    [compiler : String (io.arg 1)]
    [fixtures : String (io.arg 2)]
    [cases : (__tl_dyn-array QuasiquoteCase)
      (__tl_make-array
        (QuasiquoteCase "resource" "native_expr_results")
        (QuasiquoteCase "resource-module" "native_module_results")
        (QuasiquoteCase "resource-splice" "native_expr_results")
        (QuasiquoteCase "resource-body" "native_expr_results")
        (QuasiquoteCase "in-arena" "native_decls_results")
        (QuasiquoteCase "with-arena" "native_expr_results")
        (QuasiquoteCase "with-scratch" "native_expr_results")
        (QuasiquoteCase "with-escape" "native_expr_results")
        (QuasiquoteCase "while" "native_expr_results")
        (QuasiquoteCase "comptime" "native_expr_results")
        (QuasiquoteCase "lambda" "native_expr_results")
        (QuasiquoteCase "foreach" "native_expr_results")
        (QuasiquoteCase "foreach-two" "native_expr_results")
        (QuasiquoteCase "foreach-active" "native_expr_results")
        (QuasiquoteCase "lane-value" "native_expr_results")
        (QuasiquoteCase "reduce" "native_expr_results")
        (QuasiquoteCase "scan" "native_expr_results")
        (QuasiquoteCase "compact" "native_expr_results")
        (QuasiquoteCase "foreach-capture" "native_expr_results")
        (QuasiquoteCase "with-arena-capture" "native_expr_results")
        (QuasiquoteCase "broadcast" "native_expr_results"))]
    (for [fixture (& cases)]
      (verify-route (& compiler) (& fixtures) fixture false)
      (verify-route (& compiler) (& fixtures) fixture true))
    0))