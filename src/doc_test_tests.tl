;; doc_test_tests.tl - White-box tests for documentation tests: example
;; extraction, malformed and runnable examples, run reports and the session cache.
(import stdlib.iterator)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.vector)
(import (vector.vector String) as doc_svec)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_load)
(import compiler_load_tests as load_tests)
(import build_run_core)
(import build_run_core_tests as build_run_tests)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_builtin_ids as cbi)
(import (vector.vector doc_test.DocTestLine core) as doc_line_vec)
(import (vector.vector doc_test.DocTestExample core) as doc_example_vec)
(import (vector.vector doc_test.DocTestError core) as doc_error_vec)
(import (vector.vector doc_test.DocTestRunFailure core) as doc_run_failure_vec)
(import doc_test)
(import compiler_check_core as check_core)
(import compiler_cfg_core as cfg_core)
(import sym_i64_env)

(define (doc-test-report-failures [report : (& doc_test.DocTestRunReport)]) : (&
    doc_run_failure_vec.Vec)
  (match report
    [(Report _ failures _) failures]))

(define (doc-test-run-failure-path [failure : (& doc_test.DocTestRunFailure)]) : (&
    str)
  (match failure
    [(Failure path _ _ _) path]))

(define (doc-test-run-failure-line [failure : (& doc_test.DocTestRunFailure)]) : i64
  (match failure
    [(Failure _ line _ _) line]))

(define (doc-test-run-failure-index [failure : (& doc_test.DocTestRunFailure)]) : i64
  (match failure
    [(Failure _ _ index _) index]))

(define (doc-test-run-failure-message [failure : doc_test.DocTestRunFailure]) : String
  (match failure
    [(Failure _ _ _ message) message]))

;; Copies of one collected row, so a test can hold it past its collection.
(define (doc-test-example-at
  [examples : (& examples doc_example_vec.Vec)]
  [index : i64]) : doc_test.DocTestExample
  (let
    [view : (& examples (Slice doc_test.DocTestExample))
      (doc_example_vec.view examples)]
    (match (& (array-ref view index))
      [(Example ordinal line expectation code)
        (doc_test.DocTestExample.Example
          ordinal
          line
          (match expectation
            [(Pass) (Pass)]
            [(Error) (Error)]
            [(Run status stdout stderr)
              (Run status (string.copy stdout) (string.copy stderr))])
          (string.copy code))])))

(define (doc-test-error-at
  [errors : (& errors doc_error_vec.Vec)]
  [index : i64]) : doc_test.DocTestError
  (let
    [view : (& errors (Slice doc_test.DocTestError))
      (doc_error_vec.view errors)]
    (match (& (array-ref view index))
      [(Error line message)
        (doc_test.DocTestError.Error line (string.copy message))])))

(define (doc-test-failure-at
  [failures : (& failures doc_run_failure_vec.Vec)]
  [index : i64]) : doc_test.DocTestRunFailure
  (let
    [view : (& failures (Slice doc_test.DocTestRunFailure))
      (doc_run_failure_vec.view failures)]
    (match (& (array-ref view index))
      [(Failure path line ordinal message)
        (doc_test.DocTestRunFailure.Failure
          (string.copy path)
          line
          ordinal
          (string.copy message))])))

(define (doc-test-example-code [example : doc_test.DocTestExample]) : String
  (match example
    [(Example _ _ _ code) code]))

;; Grow the generated error collection past its initial capacity while preserving
;; source order. The extraction path uses this same helper.
(define (doc-test-error-vector-growth-smoke-ok?) : bool
  (let
    [errors : doc_error_vec.Vec (doc_error_vec.new)]
    (for [index (iterator.range 1 (+ 5 1))]
      (doc_error_vec.push-ref!
        (&mut errors)
        (doc_test.DocTestError.Error index (string.int->string index))))
    (and
      (= (doc_error_vec.len errors) 5)
      (= (doc_error_vec.capacity (& errors)) 8)
      (match (doc-test-error-at errors 4)
        [(Error line _) (= line 5)]))))

;; Grow the generated line collection past its initial capacity while preserving
;; physical source-line order. Extraction uses this same helper.
(define (doc-test-line-vector-growth-smoke-ok?) : bool
  (let
    [lines : doc_line_vec.Vec (doc_line_vec.new)]
    (for [index (iterator.range 1 (+ 5 1))]
      (doc_line_vec.push-ref!
        (&mut lines)
        (doc_test.DocTestLine.Line index (string.int->string index))))
    (and
      (= (doc_line_vec.len (& lines)) 5)
      (= (doc_line_vec.capacity (& lines)) 8)
      (let
        [view : (& lines (Slice doc_test.DocTestLine))
          (doc_line_vec.view (& lines))]
        (and
          (match (& (array-ref view 0))
            [(Line line _) (= line 1)])
          (match (& (array-ref view 4))
            [(Line line _) (= line 5)]))))))

;; Both doc-test collections contain move-only strings. Exercise canonical core
;; growth across the initial capacity without requiring clone/pop support, and
;; confirm that source order survives the move-based copy.
(define (doc-test-example-vector-growth-smoke-ok?) : bool
  (let
    [examples : doc_example_vec.Vec (doc_example_vec.new)]
    (for [index (iterator.range 1 (+ 5 1))]
      (doc_example_vec.push-ref!
        (&mut examples)
        (doc_test.DocTestExample.Example
          index
          (+ index 10)
          (Pass)
          (string.int->string index))))
    (and
      (= (doc_example_vec.len examples) 5)
      (= (doc_example_vec.capacity (& examples)) 8)
      (match (doc-test-example-at examples 0)
        [(Example idx _ _ _) (= idx 1)])
      (string.eq (doc-test-example-code (doc-test-example-at examples 4)) "5"))))

(define (doc-test-run-failure-vector-growth-smoke-ok?) : bool
  (let
    [failures : doc_run_failure_vec.Vec
      (doc_test.doc-test-run-failure-list-empty)]
    (for [index (iterator.range 1 (+ 5 1))]
      (doc_run_failure_vec.push-ref!
        (&mut failures)
        (doc_test.DocTestRunFailure.Failure
          (string.int->string index)
          (+ index 10)
          index
          (string.int->string index))))
    (and
      (= (doc_run_failure_vec.len failures) 5)
      (= (doc_run_failure_vec.capacity (& failures)) 8)
      (let
        [first : doc_test.DocTestRunFailure (doc-test-failure-at failures 0)]
        (string.eq (doc-test-run-failure-path (& first)) "1"))
      (= (doc-test-run-failure-index (& (doc-test-failure-at failures 4))) 5))))

(define (doc-test-public-diagnostic-render-smoke-ok?) : bool
  (let
    [parse-diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (&
          (cdiag.compiler-diagnostic-simple
            "docs/parse.tl"
            1
            2
            "missing closing paren"))
        (cdiag.compiler-diagnostic-code-parse))]
    [typecheck-diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (&
          (cdiag.compiler-diagnostic-simple
            "docs/type.tl"
            3
            4
            "return mismatch"))
        (cdiag.compiler-diagnostic-code-typecheck))]
    [uncoded : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple
        "docs/plain.tl"
        5
        6
        "typecheck: prefix text only")]
    [parse-rendered : String
      (doc_test.doc-test-public-diagnostic-render parse-diag)]
    [typecheck-rendered : String
      (doc_test.doc-test-public-diagnostic-render typecheck-diag)]
    [uncoded-rendered : String
      (doc_test.doc-test-public-diagnostic-render uncoded)]
    (and
      (string.contains parse-rendered "error[E0100]:")
      (string.contains typecheck-rendered "error[E0200]:")
      (string.contains uncoded-rendered "error: docs/plain.tl:5:6:")
      (not (string.contains uncoded-rendered "E0200")))))

(define (doc-test-runnable-supported?) : bool
  (doc_test.doc-test-runnable-target-supported?
    (build_run_core.source-tool-default-target)))

;; Extract and check every example in `source` (attributed to `path`). Extraction
;; errors are folded in as failures first, then each example is checked. A source
;; with no examples and no errors reports success with a zero count.
(define (doc-test-run-source [path : String] [source : String]) : doc_test.DocTestRunReport
  (doc_test.doc-test-run-source-with-roots path source (doc_svec.new)))

(define (doc-test-typecheck-source [path : String] [source : String]) : doc_test.DocTestRunReport
  (doc-test-typecheck-source-with-roots-and-cfg
    path
    source
    (doc_svec.new)
    (check_core.compiler-check-language-cfgs)))

(define (doc-test-typecheck-source-with-roots-and-cfg
  [path : String]
  [source : String]
  [stdlib-roots : doc_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]) : doc_test.DocTestRunReport
  (doc_test.doc-test-check-source
    (& path)
    (doc_test.doc-test-extract-source source)
    (& stdlib-roots)
    (&
      (doc_test.DocTestExecution.Check
        (cfg_core.compiler-cfg-snapshot-from-env cfgs)))))

(define (doc-test-typecheck-package-paths
  [paths : ast.AstDeclPathList]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]) : doc_test.DocTestRunReport
  (doc_test.doc-test-typecheck-package-paths-with-roots-and-cfg
    paths
    stdlib-roots
    manifest-dir
    (compiler_load.compiler-pkg-deps-empty)
    (check_core.compiler-check-package-config
      (check_core.compiler-check-language-cfgs)
      (check_core.compiler-check-language-cfgs)
      (doc_svec.new))))

(define (doc-test-smoke-source) : String
  ";# Module docs
;# ```typelisp

;# (define (main) : i64 0)

;# ```

;: Item docs
;: ```tl expect-error

;: (define (bad) : i64 true)

;: ```
(define good : i64 1)

;: Unattached docs are ignored
")

(define (doc-test-malformed-source) : String
  ";# ```typelisp maybe
;# (define (main) : i64 0)
;# ```

;# ```tl
;# ```

;# ```typelisp
;# (define (open) : i64 0)
")

(define (doc-test-runnable-source) : String
  (str_cat.str-cat
    ";# Runnable docs\n"
    ";# ```typelisp run\n"
    ";# ;; doctest-exit: 0\n"
    ";# ;; doctest-stdout: literal:hello\\n\n"
    ";# ;; doctest-stderr: literal:error\\tline\\r\n"
    ";# (import stdlib.io)\n"
    ";# (import stdlib.byte_buf)\n"
    ";# (define (main) : i64\n"
    ";#   (begin\n"
    ";#     (let [text : String \"hello\\n\"] (io.stdout-write (byte_buf.str-as-bytes (& text))))\n"
    ";#     (let [text : String \"error\\tline\\r\"] (io.stderr-write (byte_buf.str-as-bytes (& text))))\n"
    ";#     0))\n"
    ";# ```\n"
    ";# ```tl run\n"
    ";# ;; doctest-exit: 42\n"
    ";# (define (main) : i64 42)\n"
    ";# ```\n"))

(define (doc-test-example-ok?
  [example : doc_test.DocTestExample]
  [index : i64]
  [source-line : i64]
  [expect-error : bool]
  [code-fragment : String]) : bool
  (match example
    [(Example actual-index actual-line expectation code)
      (and
        (= actual-index index)
        (= actual-line source-line)
        (= (doc_test.doc-test-expectation-error? (& expectation)) expect-error)
        (string.contains code code-fragment))]))

(define (doc-test-runnable-example-ok?
  [example : doc_test.DocTestExample]
  [index : i64]
  [source-line : i64]
  [expected-exit : i64]
  [expected-stdout : String]
  [expected-stderr : String]
  [code-fragment : String]) : bool
  (match example
    [(Example
        actual-index
        actual-line
        (Run actual-exit actual-stdout actual-stderr)
        code)
      (and
        (= actual-index index)
        (= actual-line source-line)
        (= actual-exit expected-exit)
        (string.eq actual-stdout expected-stdout)
        (string.eq actual-stderr expected-stderr)
        (string.contains code code-fragment))]
    [_ false]))

(define (doc-test-error-list-has?
  [errors : (& errors doc_error_vec.Vec)]
  [line : i64]
  [message-fragment : String]) : bool
  (for [index (iterator.range 0 (doc_error_vec.len errors))]
    (match (doc-test-error-at errors index)
      [(Error err-line message)
        (when
          (and (= err-line line) (string.contains message message-fragment))
          (return true))]))
  false)

(define (doc-test-smoke-examples-ok?
  [examples : (& examples doc_example_vec.Vec)]) : bool
  (if (= (doc_example_vec.len examples) 2)
    (let
      [first : doc_test.DocTestExample (doc-test-example-at examples 0)]
      [second : doc_test.DocTestExample (doc-test-example-at examples 1)]
      (if (doc-test-example-ok? first 1 2 false "(define (main)")
        (doc-test-example-ok? second 2 9 true "(define (bad)")
        false))
    false))

(define (doc-test-malformed-errors-ok? [errors : (& errors doc_error_vec.Vec)]) : bool
  (and
    (= (doc_error_vec.len errors) 3)
    (doc-test-error-list-has? errors 1 "unsupported TypeLisp doctest option")
    (doc-test-error-list-has? errors 5 "empty TypeLisp doctest fence")
    (doc-test-error-list-has? errors 8 "unterminated TypeLisp doctest fence")))

(define (doc-test-ordinary-comments-ok?) : bool
  (match (doc_test.doc-test-extract-source
    "; ```typelisp
; (define (bad) : i64 true)
; ```
;; ```typelisp
;; (define (also-bad) : i64 true)
;; ```
")
    [(Extraction ordinary-examples ordinary-errors)
      (if (= (doc_example_vec.len ordinary-examples) 0)
        (= (doc_error_vec.len ordinary-errors) 0)
        false)]))

;; SPEC.md section 2.2: only top-level doc comments attach. `;#` and `;:`
;; lines inside a form are ordinary comments, and the example after the form
;; keeps its physical source line.
(define (doc-test-in-form-comments-ok?) : bool
  (match (doc_test.doc-test-extract-source
    ";: Documented.
(define (documented) : i64
  ;# ```typelisp
  ;# (define (inner-module) : i64 true)
  ;# ```
  ;: ```typelisp
  ;: (define (inner-item) : i64 true)
  ;: ```
  (define nested : i64 1)
  nested)
;# ```typelisp
;# (define (outer) : i64 1)
;# ```
")
    [(Extraction examples errors)
      (and
        (= (doc_error_vec.len errors) 0)
        (= (doc_example_vec.len examples) 1)
        (doc-test-example-ok?
          (doc-test-example-at examples 0)
          1
          11
          false
          "(define (outer)"))]))

;; Doctest collects an import alias's examples from the occurrence `typelisp
;; doc` publishes: the first documented one. An undocumented earlier occurrence
;; does not count, and other aliases keep their own examples.
(define (doc-test-duplicate-alias-ok?) : bool
  (match (doc_test.doc-test-extract-source
    "(import string as text)
;: Published.
;: ```typelisp
;: (define first : i64 1)
;: ```
(import string as text)
;: Duplicate.
;: ```typelisp
;: (define duplicate : i64 2)
;: ```
(import string as text)
;: Other alias.
;: ```typelisp
;: (define other : i64 3)
;: ```
(import string as words)
")
    [(Extraction examples errors)
      (and
        (= (doc_error_vec.len errors) 0)
        (= (doc_example_vec.len examples) 2)
        (doc-test-example-ok?
          (doc-test-example-at examples 0)
          1
          3
          false
          "(define first")
        (doc-test-example-ok?
          (doc-test-example-at examples 1)
          2
          13
          false
          "(define other"))]))

(define (doc-test-legacy-item-smoke-ok?) : bool
  (match (doc_test.doc-test-extract-source
    ";: Legacy item docs
;: ```typelisp
;: (define legacy : i64 1)
;: ```
(define legacy : i64 1)")
    [(Extraction examples errors)
      (unless (= (doc_error_vec.len errors) 0) (return false))
      (unless (= (doc_example_vec.len examples) 1) (return false))
      (let
        [example : doc_test.DocTestExample (doc-test-example-at examples 0)]
        (string.contains (doc-test-example-code example) "(define legacy"))]))

(define (doc-test-malformed-smoke-ok?) : bool
  (match (doc_test.doc-test-extract-source (doc-test-malformed-source))
    [(Extraction malformed-examples malformed-errors)
      (if (= (doc_example_vec.len malformed-examples) 0)
        (if (= (doc_error_vec.len malformed-errors) 3)
          (doc-test-malformed-errors-ok? malformed-errors)
          false)
        false)]))

(define (doc-test-runnable-smoke-ok?) : bool
  (match (doc_test.doc-test-extract-source (doc-test-runnable-source))
    [(Extraction examples errors)
      (unless (= (doc_error_vec.len errors) 0) (return false))
      (unless (= (doc_example_vec.len examples) 2) (return false))
      (let
        [first : doc_test.DocTestExample (doc-test-example-at examples 0)]
        [second : doc_test.DocTestExample (doc-test-example-at examples 1)]
        (unless
          (doc-test-runnable-example-ok?
            first
            1
            2
            0
            "hello\n"
            "error\tline\r"
            "(define (main)")
          (return false))
        (doc-test-runnable-example-ok? second 2 14 42 "" "" "(define (main)"))]))

(define (doc-test-runnable-malformed-smoke-ok?) : bool
  (match (doc_test.doc-test-extract-source
    ";# ```typelisp run expect-error
;# ;; doctest-exit: 0
;# ```
;# ```typelisp expect-error run
;# ;; doctest-exit: 0
;# ```
;# ```typelisp run
;# ;; doctest-exit: nope
;# ```
;# ```typelisp run
;# ;; doctest-exit: 0
;# ;; doctest-stdout: nope
;# ```
;# ```typelisp run
;# ;; doctest-stdout: -
;# ```
")
    [(Extraction examples errors)
      (unless (= (doc_example_vec.len examples) 0) (return false))
      (unless (= (doc_error_vec.len errors) 5) (return false))
      (unless
        (doc-test-error-list-has? errors 1 "cannot be combined")
        (return false))
      (unless
        (doc-test-error-list-has? errors 4 "cannot be combined")
        (return false))
      (unless
        (doc-test-error-list-has? errors 8 "must be an integer")
        (return false))
      (unless
        (doc-test-error-list-has? errors 12 "output metadata")
        (return false))
      (doc-test-error-list-has? errors 14 "requires doctest-exit")]))

(define (doc-test-smoke) : i64
  (match (doc_test.doc-test-extract-source (doc-test-smoke-source))
    [(Extraction examples errors)
      (unless
        (= (doc_error_vec.len errors) 0)
        (return (io.panic "doc-test: unexpected extraction error")))
      (unless
        (= (doc_example_vec.len examples) 2)
        (return (io.panic "doc-test: example count mismatch")))
      (unless
        (doc-test-smoke-examples-ok? examples)
        (return (io.panic "doc-test: example metadata mismatch")))
      (unless
        (doc-test-ordinary-comments-ok?)
        (return (io.panic "doc-test: ordinary comment smoke mismatch")))
      (unless
        (doc-test-in-form-comments-ok?)
        (return (io.panic "doc-test: in-form doc comment smoke mismatch")))
      (unless
        (doc-test-duplicate-alias-ok?)
        (return (io.panic "doc-test: duplicate import alias smoke mismatch")))
      (unless
        (doc-test-legacy-item-smoke-ok?)
        (return (io.panic "doc-test: legacy item smoke mismatch")))
      (unless
        (doc-test-malformed-smoke-ok?)
        (return (io.panic "doc-test: malformed smoke mismatch")))
      (unless
        (doc-test-runnable-smoke-ok?)
        (return (io.panic "doc-test: runnable smoke mismatch")))
      (unless
        (doc-test-runnable-malformed-smoke-ok?)
        (return (io.panic "doc-test: runnable malformed smoke mismatch")))
      42]))

;; --- runner self-test -----------------------------------------------------------
;; A normal example whose body fails to typecheck (i64 return, bool body).
(define (doc-test-run-unexpected-error-source) : String
  ";# ```typelisp
;# (define (main) : i64 true)
;# ```
")

;; An `expect-error` example that actually checks successfully.
(define (doc-test-run-unexpected-pass-source) : String
  ";# ```typelisp expect-error
;# (define (main) : i64 0)
;# ```
")

;; A file with no doctest fences at all.
(define (doc-test-run-empty-source) : String
  ";; just an ordinary comment, no doctest fence
(define answer : i64 1)
")

(define (doc-test-run-smoke-stdlib-roots) : doc_svec.Vec
  (let
    [roots : doc_svec.Vec (doc_svec.new)]
    (doc_svec.push-ref! (&mut roots) "stdlib")
    roots))

(define (doc-test-run-runnable-wrong-exit-source) : String
  ";# ```typelisp run
;# ;; doctest-exit: 0
;# (define (main) : i64 7)
;# ```
")

(define (doc-test-run-runnable-stdout-mismatch-source) : String
  ";# ```typelisp run
;# ;; doctest-exit: 0
;# ;; doctest-stdout: literal:expected\\n
;# (import stdlib.io)
;# (import stdlib.byte_buf)
;# (define (main) : i64
;#   (begin
;#     (let [text : String \"actual\\n\"] (io.stdout-write (byte_buf.str-as-bytes (& text))))
;#     0))
;# ```
")

(define (doc-test-run-runnable-stderr-mismatch-source) : String
  ";# ```typelisp run
;# ;; doctest-exit: 0
;# ;; doctest-stderr: literal:expected-error\\n
;# (import stdlib.io)
;# (import stdlib.byte_buf)
;# (define (main) : i64
;#   (begin
;#     (let [text : String \"actual-error\\n\"] (io.stderr-write (byte_buf.str-as-bytes (& text))))
;#     0))
;# ```
")

;; The shared smoke source has one passing and one correctly-erroring
;; (`expect-error`) example, so it must run clean: two examples, no failures.
(define (doc-test-run-smoke-pass-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-run-source "docs/ok.tl" (doc-test-smoke-source))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 2)
      (doc_test.doc-test-run-report-ok? report)
      false)))

;; A normal example that fails to check yields exactly one failure carrying the
;; fence line (1), example index (1), and the rendered diagnostic message.
(define (doc-test-run-smoke-unexpected-error-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-run-source "docs/bad.tl" (doc-test-run-unexpected-error-source))]
    [failures : (& report doc_run_failure_vec.Vec)
      (doc-test-report-failures (& report))]
    (if (= (doc_run_failure_vec.len failures) 1)
      (let
        [failure : doc_test.DocTestRunFailure (doc-test-failure-at failures 0)]
        (unless (= (doc-test-run-failure-index (& failure)) 1) (return false))
        (unless (= (doc-test-run-failure-line (& failure)) 1) (return false))
        (unless
          (string.eq (doc-test-run-failure-path (& failure)) "docs/bad.tl")
          (return false))
        (string.contains
          (doc-test-run-failure-message failure)
          "return type mismatch"))
      false)))

;; An `expect-error` example that checks successfully is a failure.
(define (doc-test-run-smoke-unexpected-pass-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-run-source "docs/bad.tl" (doc-test-run-unexpected-pass-source))]
    [failures : (& report doc_run_failure_vec.Vec)
      (doc-test-report-failures (& report))]
    (if (= (doc_run_failure_vec.len failures) 1)
      (string.contains
        (doc-test-run-failure-message (doc-test-failure-at failures 0))
        "was expected to fail")
      false)))

;; Malformed fences (the shared malformed source's three extraction errors)
;; become three runner failures with no examples.
(define (doc-test-run-smoke-malformed-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-run-source "docs/malformed.tl" (doc-test-malformed-source))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 0)
      (=
        (let
          [failures : (& report doc_run_failure_vec.Vec)
            (doc-test-report-failures (& report))]
          (doc_run_failure_vec.len failures))
        3)
      false)))

;; A source with no examples reports success with a zero count.
(define (doc-test-run-smoke-empty-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-run-source "docs/empty.tl" (doc-test-run-empty-source))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 0)
      (doc_test.doc-test-run-report-ok? report)
      false)))

(define (doc-test-run-smoke-runnable-unsupported-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc_test.doc-test-run-source-with-roots
        "docs/run.tl"
        (doc-test-runnable-source)
        (doc-test-run-smoke-stdlib-roots))]
    [failures : (& report doc_run_failure_vec.Vec)
      (doc-test-report-failures (& report))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 2)
      (if (= (doc_run_failure_vec.len failures) 2)
        (let
          [first : doc_test.DocTestRunFailure (doc-test-failure-at failures 0)]
          [second : doc_test.DocTestRunFailure (doc-test-failure-at failures 1)]
          (if (string.contains
            (doc-test-run-failure-message first)
            "unsupported")
            (string.contains
              (doc-test-run-failure-message second)
              "unsupported")
            false))
        false)
      false)))

(define (doc-test-run-smoke-runnable-exec-pass-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc_test.doc-test-run-source-with-roots
        "docs/run.tl"
        (doc-test-runnable-source)
        (doc-test-run-smoke-stdlib-roots))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 2)
      (doc_test.doc-test-run-report-ok? report)
      false)))

;; A runnable block needs its own `main`: none is synthesized (#7071).
(define (doc-test-run-smoke-runnable-missing-main-ok?) : bool
  (doc-test-run-single-failure-message-contains?
    ";# ```typelisp run
;# ;; doctest-exit: 0
;# (define answer : i64 1)
;# ```
"
    "executable has no `main`"))

(define (doc-test-run-single-failure-message-contains?
  [source : String]
  [fragment : String]) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc_test.doc-test-run-source-with-roots
        "docs/run.tl"
        source
        (doc-test-run-smoke-stdlib-roots))]
    [failures : (& report doc_run_failure_vec.Vec)
      (doc-test-report-failures (& report))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 1)
      (if (= (doc_run_failure_vec.len failures) 1)
        (string.contains
          (doc-test-run-failure-message (doc-test-failure-at failures 0))
          fragment)
        false)
      false)))

(define (doc-test-run-smoke-runnable-failures-ok?) : bool
  (unless
    (doc-test-run-single-failure-message-contains?
      (doc-test-run-runnable-wrong-exit-source)
      "expected exit: 0")
    (return false))
  (unless
    (doc-test-run-single-failure-message-contains?
      (doc-test-run-runnable-wrong-exit-source)
      "actual exit: 7")
    (return false))
  (unless
    (doc-test-run-single-failure-message-contains?
      (doc-test-run-runnable-stdout-mismatch-source)
      "expected stdout:")
    (return false))
  (unless
    (doc-test-run-single-failure-message-contains?
      (doc-test-run-runnable-stdout-mismatch-source)
      "actual\n")
    (return false))
  (unless
    (doc-test-run-single-failure-message-contains?
      (doc-test-run-runnable-stderr-mismatch-source)
      "expected stderr:")
    (return false))
  (unless
    (doc-test-run-single-failure-message-contains?
      (doc-test-run-runnable-stderr-mismatch-source)
      "actual-error\n")
    (return false))
  (unless
    (doc-test-run-single-failure-message-contains?
      ";# ```typelisp run
;# ;; doctest-exit: 0
;# (define (main) : i64 true)
;# ```
"
      "runnable compile failed")
    (return false))
  true)

(define (doc-test-typecheck-smoke-runnable-only-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-typecheck-source-with-roots-and-cfg
        "docs/run.tl"
        (doc-test-run-runnable-wrong-exit-source)
        (doc-test-run-smoke-stdlib-roots)
        (check_core.compiler-check-language-cfgs))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 1)
      (doc_test.doc-test-run-report-ok? report)
      false)))

(define (doc-test-cfg-across-reset-source) : String
  ;; Escaped newlines keep these examples out of the repository doctest gate,
  ;; which reads `;:` lines from this file and runs without the cfg.
  (str_cat.str-cat
    ";: First example.\n;: ```typelisp\n;: (define (one) : i64 1)\n;: ```\n"
    "(define (first-doc) : i64 1)\n\n"
    ";: Valid only while the `doc-probe-flag` cfg is enabled.\n"
    ";: ```typelisp\n;: (cfg doc-probe-flag (define (probe) : i64 42))\n"
    ";: (define (use) : i64 (probe))\n;: ```\n(define (second-doc) : i64 2)\n"))

;; Every check-only example resets the interner to the session floor, which
;; retires the interned cfg names the caller built its cfgs from. A cfg must
;; still reach the second example (#8663), and must matter there.
(define (doc-test-typecheck-smoke-cfg-across-reset-ok?) : bool
  (let
    [with-flag : doc_test.DocTestRunReport
      (doc-test-typecheck-source-with-roots-and-cfg
        "docs/cfg.tl"
        (doc-test-cfg-across-reset-source)
        (doc-test-run-smoke-stdlib-roots)
        (cfg_core.compiler-cfg-enable
          (check_core.compiler-check-language-cfgs)
          "doc-probe-flag"))]
    [without-flag : doc_test.DocTestRunReport
      (doc-test-typecheck-source-with-roots-and-cfg
        "docs/cfg.tl"
        (doc-test-cfg-across-reset-source)
        (doc-test-run-smoke-stdlib-roots)
        (check_core.compiler-check-language-cfgs))]
    [unflagged-failures : (& without-flag doc_run_failure_vec.Vec)
      (doc-test-report-failures (& without-flag))]
    (and
      (= (doc_test.doc-test-run-report-count-ref (& with-flag)) 2)
      (doc_test.doc-test-run-report-ok? with-flag)
      (= (doc_run_failure_vec.len unflagged-failures) 1))))

(define (doc-test-typecheck-smoke-unexpected-pass-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-typecheck-source
        "docs/bad.tl"
        (doc-test-run-unexpected-pass-source))]
    [failures : (& report doc_run_failure_vec.Vec)
      (doc-test-report-failures (& report))]
    (if (= (doc_run_failure_vec.len failures) 1)
      (string.contains
        (doc-test-run-failure-message (doc-test-failure-at failures 0))
        "was expected to fail")
      false)))

(define (doc-test-typecheck-smoke-malformed-ok?) : bool
  (let
    [report : doc_test.DocTestRunReport
      (doc-test-typecheck-source
        "docs/malformed.tl"
        (doc-test-malformed-source))]
    (if (= (doc_test.doc-test-run-report-count-ref (& report)) 0)
      (=
        (let
          [failures : (& report doc_run_failure_vec.Vec)
            (doc-test-report-failures (& report))]
          (doc_run_failure_vec.len failures))
        3)
      false)))

(define (doc-test-run-smoke-runnable-ok?) : bool
  (if (doc-test-runnable-supported?)
    (begin
      (unless (doc-test-run-smoke-runnable-exec-pass-ok?) (return false))
      (unless (doc-test-run-smoke-runnable-missing-main-ok?) (return false))
      (doc-test-run-smoke-runnable-failures-ok?))
    (doc-test-run-smoke-runnable-unsupported-ok?)))

;; The rendered failure carries the path, line, and message.
(define (doc-test-run-smoke-render-ok?) : bool
  (let
    [rendered : String
      (doc_test.doc-test-run-failure-render
        (&
          (Failure
            "docs/bad.tl"
            4
            2
            "doctest example 2 was expected to pass
typecheck: return type mismatch")))]
    (if (string.contains rendered "docs/bad.tl:4:")
      (if (string.contains rendered "doctest example 2")
        (string.contains rendered "return type mismatch")
        false)
      false)))

;; Report-level text: a clean run renders the `Doc tests passed: N example(s)`
;; line with status 0, and a failing run renders the
;; `doc tests failed: M failure(s) across N example(s)` summary with status 1.
(define (doc-test-run-smoke-report-render-ok?) : bool
  (let
    [pass-report : doc_test.DocTestRunReport
      (doc-test-run-source "docs/ok.tl" (doc-test-smoke-source))]
    [fail-report : doc_test.DocTestRunReport
      (doc-test-run-source "docs/bad.tl" (doc-test-run-unexpected-error-source))]
    (unless (doc_test.doc-test-run-report-ok? (& pass-report)) (return false))
    (unless
      (string.eq
        (doc_test.doc-test-run-report-render pass-report)
        "Doc tests passed: 2 example(s)")
      (return false))
    (when (doc_test.doc-test-run-report-ok? (& fail-report)) (return false))
    (let
      [rendered : String (doc_test.doc-test-run-report-render fail-report)]
      (and
        (string.contains
          (& rendered)
          "doc tests failed: 1 failure(s) across 1 example(s)")
        (string.contains (& rendered) "return type mismatch")))))

(define (doc-test-session-cache-smoke-ok?) : bool
  (let
    [root : String "target/doc_test_session_cache"]
    [dep-file : String "target/doc_test_session_cache/dep.tl"]
    [doc-file : String "target/doc_test_session_cache/docs.tl"]
    [roots : doc_svec.Vec
      (let
        [items : doc_svec.Vec (doc_svec.new)]
        (doc_svec.push-ref! (&mut items) "target/doc_test_session_cache")
        items)]
    (compiler_load.compiler-load-test-mkdir "target")
    (compiler_load.compiler-load-test-mkdir (& root))
    (let
      [contents : String "(define shared-value : i64 7)"]
      (io.write-file dep-file (byte_buf.str-as-bytes (& contents))))
    (compiler_load.compiler-load-session-cache-enable!)
    (compiler_load.compiler-load-program-cache-clear!)
    (let
      [report : doc_test.DocTestRunReport
        (doc-test-typecheck-source-with-roots-and-cfg
          doc-file
          ";# ```typelisp
;# (import stdlib.dep)
;# (define (main) : i64 dep.shared-value)
;# ```
;# ```typelisp
;# (import stdlib.dep)
;# (define (main) : i64 dep.shared-value)
;# ```
"
          roots
          (check_core.compiler-check-language-cfgs))]
      [hits : i64 (load_tests.compiler-load-program-cache-hit-count-value)]
      (compiler_load.compiler-load-session-cache-disable-for-test!)
      (and (doc_test.doc-test-run-report-ok? report) (> hits 0)))))

(define (doc-test-package-walk-example-source [value : i64]) : String
  (str_cat.str-cat
    ";# ```typelisp
;# (define (main) : i64 "
    (string.int->string value)
    ")
;# ```
"))

(define (doc-test-package-walk-numbered-path
  [root : (& str)]
  [prefix : String]
  [index : i64]) : String
  (str_cat.str-cat root "/" prefix (string.int->string index) ".tl"))

(define (doc-test-package-walk-write-empty-paths
  [root : (& str)]
  [count : i64]
  [paths : ast.AstDeclPathList]) : ast.AstDeclPathList
  (let
    [out : ast.AstDeclPathList paths]
    (for [i (iterator.range 0 count)]
      (let
        [path : String
          (doc-test-package-walk-numbered-path (& root) "empty_" i)]
        (let
          [contents : String ";; no doctest fence
"]
          (io.write-file path (byte_buf.str-as-bytes (& contents))))
        (set!
          out
          (ast.ast-decl-path-list-prepend-builder-with-owner-id
            path
            cbi.compiler-builtin-id-fix-empty
            out))))
    out))

(define (doc-test-package-walk-long-list-smoke-ok?) : bool
  (let
    [root : String "target/doc_test_package_walk"]
    [example-a : String
      (doc-test-package-walk-numbered-path (& root) "example_" 1)]
    [example-b : String
      (doc-test-package-walk-numbered-path (& root) "example_" 2)]
    [example-c : String
      (doc-test-package-walk-numbered-path (& root) "example_" 3)]
    (compiler_load.compiler-load-test-mkdir "target")
    (compiler_load.compiler-load-test-mkdir (& root))
    (let
      [contents-a : String (doc-test-package-walk-example-source 1)]
      [contents-b : String (doc-test-package-walk-example-source 2)]
      [contents-c : String (doc-test-package-walk-example-source 3)]
      (io.write-file example-a (byte_buf.str-as-bytes (& contents-a)))
      (io.write-file example-b (byte_buf.str-as-bytes (& contents-b)))
      (io.write-file example-c (byte_buf.str-as-bytes (& contents-c))))
    (let
      [paths : ast.AstDeclPathList
        (doc-test-package-walk-write-empty-paths
          (& root)
          128
          (ast.ast-decl-root-path-cons
            (string.copy (& example-a))
            (ast.ast-decl-root-path-cons
              example-a
              (ast.ast-decl-root-path-cons
                example-b
                (ast.ast-decl-root-path-cons
                  example-c
                  (ast.ast-decl-path-list-new))))))]
      [report : doc_test.DocTestRunReport
        (doc-test-typecheck-package-paths
          paths
          (doc-test-run-smoke-stdlib-roots)
          root)]
      (and
        (doc_test.doc-test-run-report-ok? (& report))
        (= (doc_test.doc-test-run-report-count-ref (& report)) 3)))))

(define (doc-test-advisory-list-single [diagnostic : cdiag.CompilerDiagnostic]) : cdiag.CompilerAdvisoryList
  (let
    [list : cdiag.CompilerAdvisoryList
      (cdiag.compiler-advisory-list-with-capacity 1)]
    (set!
      (array-ref list.slots 0)
      (cdiag.CompilerAdvisory (cdiag.CompilerAdvisoryPhase.Semantic) diagnostic))
    (cdiag.CompilerAdvisoryList list.slots 1)))

(define (doc-test-advisory-capture-smoke-ok?) : bool
  (let
    [warning : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-level
        (&
          (cdiag.compiler-diagnostic-simple
            "docs/advisory.tl.doctest.0"
            1
            22
            "unnecessary unsafe block"))
        CompilerDiagnosticWarning)]
    [advisories-out : doc_svec.Vec (doc_svec.new)]
    [ok-res : doc_test.DocTestMaybeFailure
      (doc_test.doc-test-handle-check-result!
        "docs/advisory.tl"
        2
        0
        false
        ""
        (check_core.ResultCompilerCheck.Ok
          (CompilerTypecheckSummary 1 0 0)
          (doc-test-advisory-list-single warning))
        (&mut advisories-out))]
    [err-warning : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-level
        (&
          (cdiag.compiler-diagnostic-simple
            "docs/advisory.tl.doctest.1"
            1
            5
            "expected-error doctest advisory"))
        CompilerDiagnosticWarning)]
    [fatal : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple
        "docs/advisory.tl.doctest.1"
        1
        1
        "intentional error")]
    [err-res : doc_test.DocTestMaybeFailure
      (doc_test.doc-test-handle-check-result!
        "docs/advisory.tl"
        6
        1
        true
        ""
        (check_core.ResultCompilerCheck.Err
          (cdiag.compiler-diagnostic-list-box-single (box fatal))
          (doc-test-advisory-list-single err-warning))
        (&mut advisories-out))]
    [report : doc_test.DocTestRunReport
      (doc_test.DocTestRunReport.Report
        2
        (doc_test.doc-test-run-failure-list-empty)
        (doc_test.doc-test-join-advisories (& advisories-out)))]
    [captured : String (doc_test.doc-test-run-report-advisories (& report))]
    (and
      (match ok-res
        [(No) true]
        [(Some _) false])
      (match err-res
        [(No) true]
        [(Some _) false])
      (doc_test.doc-test-run-report-ok? report)
      (string.contains (& captured) "warning: unnecessary unsafe block")
      (string.contains (& captured) "docs/advisory.tl.doctest.0:1:22")
      (string.contains (& captured) "warning: expected-error doctest advisory"))))

(define (doc-test-run-smoke) : i64
  (unless
    (doc-test-error-vector-growth-smoke-ok?)
    (return (io.panic "doc-test-run: generated error vector growth mismatch")))
  (unless
    (doc-test-line-vector-growth-smoke-ok?)
    (return (io.panic "doc-test-run: generated line vector growth mismatch")))
  (unless
    (doc-test-example-vector-growth-smoke-ok?)
    (return (io.panic "doc-test-run: generated example vector growth mismatch")))
  (unless
    (doc-test-run-failure-vector-growth-smoke-ok?)
    (return (io.panic "doc-test-run: generated failure vector growth mismatch")))
  (unless
    (doc-test-run-smoke-pass-ok?)
    (return (io.panic "doc-test-run: pass-case mismatch")))
  (unless
    (doc-test-run-smoke-unexpected-error-ok?)
    (return (io.panic "doc-test-run: unexpected-error mismatch")))
  (unless
    (doc-test-run-smoke-unexpected-pass-ok?)
    (return (io.panic "doc-test-run: unexpected-pass mismatch")))
  (unless
    (doc-test-run-smoke-malformed-ok?)
    (return (io.panic "doc-test-run: malformed mismatch")))
  (unless
    (doc-test-run-smoke-empty-ok?)
    (return (io.panic "doc-test-run: empty-source mismatch")))
  (unless
    (doc-test-run-smoke-runnable-ok?)
    (return (io.panic "doc-test-run: runnable execution mismatch")))
  (unless
    (doc-test-typecheck-smoke-runnable-only-ok?)
    (return (io.panic "doc-test-typecheck: runnable typecheck mismatch")))
  (unless
    (doc-test-typecheck-smoke-unexpected-pass-ok?)
    (return (io.panic "doc-test-typecheck: unexpected-pass mismatch")))
  (unless
    (doc-test-typecheck-smoke-malformed-ok?)
    (return (io.panic "doc-test-typecheck: malformed mismatch")))
  (unless
    (doc-test-typecheck-smoke-cfg-across-reset-ok?)
    (return (io.panic "doc-test-typecheck: cfg across reset mismatch")))
  (unless
    (doc-test-public-diagnostic-render-smoke-ok?)
    (return (io.panic "doc-test-run: public diagnostic render mismatch")))
  (unless
    (doc-test-run-smoke-render-ok?)
    (return (io.panic "doc-test-run: render mismatch")))
  (unless
    (doc-test-run-smoke-report-render-ok?)
    (return (io.panic "doc-test-run: report render mismatch")))
  (unless
    (doc-test-session-cache-smoke-ok?)
    (return (io.panic "doc-test-run: session cache smoke mismatch")))
  (unless
    (doc-test-package-walk-long-list-smoke-ok?)
    (return (io.panic "doc-test-run: package walk long-list mismatch")))
  (unless
    (doc-test-advisory-capture-smoke-ok?)
    (return (io.panic "doc-test-run: advisory capture smoke mismatch")))
  42)

;; Combined smoke: extraction then runner. Returns 42 iff both
;; self-test batteries pass.
(define (doc-test-smoke-all) : i64
  (unless
    (= (doc-test-smoke) 42)
    (return (io.panic "doc-test: extraction smoke regressed")))
  (unless
    (build_run_tests.source-tool-link-inputs-dedupe-smoke-ok?)
    (return (io.panic "source-tool: link input dedupe smoke regressed")))
  (unless
    (build_run_tests.source-tool-link-dependency-section-smoke-ok?)
    (return (io.panic "source-tool: link dependency section smoke regressed")))
  (unless
    (build_run_tests.source-tool-windows-stack-reserve-smoke-ok?)
    (return (io.panic "source-tool: windows stack reserve smoke regressed")))
  (unless
    (build_run_tests.source-tool-windows-system-libs-smoke-ok?)
    (return (io.panic "source-tool: windows system libs smoke regressed")))
  (unless
    (build_run_tests.source-tool-windows-debug-linker-smoke-ok?)
    (return (io.panic "source-tool: windows debug linker smoke regressed")))
  (unless
    (build_run_tests.source-tool-windows-reproducible-linker-smoke-ok?)
    (return
      (io.panic "source-tool: windows reproducible linker smoke regressed")))
  (unless
    (build_run_tests.source-tool-linux-assembly-object-smoke-ok?)
    (return (io.panic "source-tool: Linux assembly object smoke regressed")))
  (unless
    (build_run_tests.source-tool-windows-assembly-object-smoke-ok?)
    (return (io.panic "source-tool: Windows assembly object smoke regressed")))
  (unless
    (build_run_tests.source-tool-windows-allocation-object-smoke-ok?)
    (return (io.panic "source-tool: Windows allocation object smoke regressed")))
  (unless
    (build_run_tests.source-tool-windows-extern-relocations-smoke-ok?)
    (return
      (io.panic "source-tool: Windows external relocation smoke regressed")))
  (doc-test-run-smoke))

;; Overwrite retired scratch storage, so a row that still points there is seen.
(define (doc-test-reuse-scratch!) : unit
  (with-scratch
    (let
      [slots : (__tl_dyn-array i64) (__tl_make-array i64 1048576)]
      [index : i64 0]
      (while (< index (array-length slots))
        (set! (array-ref slots index) 7666)
        (+= index 1)))))

(test
  package-extraction-owns-code-output-and-errors
  (compiler_load.compiler-load-test-mkdir "target/exp")
  (compiler_load.compiler-load-test-mkdir
    "target/exp/doctest-extraction-lifetime")
  (load_tests.compiler-load-write-file-text
    "target/exp/doctest-extraction-lifetime/extract.tl"
    (doc-test-runnable-source))
  (let
    [runnable : doc_test.DocTestExtraction
      (doc_test.doc-test-extract-package-file-text
        "target/exp/doctest-extraction-lifetime/extract.tl")]
    [_replace : unit
      (load_tests.compiler-load-write-file-text
        "target/exp/doctest-extraction-lifetime/extract.tl"
        (doc-test-malformed-source))]
    [malformed : doc_test.DocTestExtraction
      (doc_test.doc-test-extract-package-file-text
        "target/exp/doctest-extraction-lifetime/extract.tl")]
    (doc-test-reuse-scratch!)
    (match runnable
      [(Extraction examples errors)
        (unless
          (and
            (= (doc_example_vec.len examples) 2)
            (= (doc_error_vec.len errors) 0)
            (doc-test-runnable-example-ok?
              (doc-test-example-at examples 0)
              1
              2
              0
              "hello\n"
              "error\tline\r"
              "(define (main)")
            (doc-test-runnable-example-ok?
              (doc-test-example-at examples 1)
              2
              14
              42
              ""
              ""
              "42"))
          (io.panic "extracted code or runnable expectations escaped scratch"))])
    (match malformed
      [(Extraction examples errors)
        (unless
          (and
            (= (doc_example_vec.len examples) 0)
            (= (doc_error_vec.len errors) 3)
            (doc-test-malformed-errors-ok? errors))
          (io.panic "malformed fence ordering or messages escaped scratch"))])
    (match (doc_test.doc-test-extract-package-file-text
      "target/exp/doctest-extraction-lifetime/not-present.tl")
      [(Extraction examples errors)
        (unless
          (and
            (= (doc_example_vec.len examples) 0)
            (= (doc_error_vec.len errors) 0))
          (io.panic "missing package doctest path changed behavior"))])))