;; doc_test.tl - Self-hosted TypeLisp doctest extraction + runner.
;;
;; Extraction pulls TypeLisp fenced examples from public doc comments, mirroring
;; the public doc scanning policy: module docs (`;#`) are scanned as standalone
;; doc blocks, item docs (`;:`) attach only to the next supported top-level
;; declaration, blank physical lines are tolerated between doc comment lines,
;; ordinary comments are ignored, and unattached item docs are dropped.
;;
;; The runner checks extracted examples through the in-memory
;; virtual-source loader/typechecker (`compiler-check-source`), and runs
;; `typelisp run` / `tl run` examples through the self-hosted build/run
;; path where the target supports process execution. Each failure records the
;; source path, the fence's source line, the example index, and the rendered
;; diagnostic when one is available.
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.byte_buf)
(import stdlib.arena)
(import stdlib.io)
(import stdlib.process)
(import stdlib.vector)
(import (vector.vector String) as doc_svec)
(import cli_event_core as events)
(import compiler_check_core)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_driver_core as driver)
(import compiler_cfg_core as cfg_core)
(import compiler_target_cfg_core as target_cfg)
(import compiler_lower as lower)
(import compiler_optimize as opt)
(import compiler_typecheck_core as tc)
(import compiler_load)
(import compiler_dependency_tlci)
(import build_run_core)
(import package_profile_core as pkg_profile)
(import stdlib.string)
(import stdlib.text_buf)
(import source_text_core as source_text)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.option)
(import (option.option i64) as option_i64)
(import sym_i64_env)

(defenum DocTestExpectation
  (Pass)
  (Error)
  (Run i64 String String))

(defenum DocTestFenceMode
  (Check DocTestExpectation)
  (Run))

(defenum DocTestLine
  (Line i64 String))

(import (vector.vector DocTestLine core) as doc_line_vec)

(defenum DocTestExample
  (Example i64 i64 DocTestExpectation String))

(import (vector.vector DocTestExample core) as doc_example_vec)

(defenum DocTestError
  (Error i64 String))

(import (vector.vector DocTestError core) as doc_error_vec)

(defenum DocTestExtraction
  (Extraction doc_example_vec.Vec doc_error_vec.Vec))

;; The owner clone hook clone-out uses (`stdlib.clone`). Extraction contains
;; only scalar locations, expectations and owned strings. Copy live rows
;; explicitly; vector capacity can include uninitialized slots.
(define (clone-doc-test-extraction [extraction : (& DocTestExtraction)])
  (:cold) : DocTestExtraction
  (match extraction
    [(Extraction examples errors)
      (let
        [out-examples : doc_example_vec.Vec (doc_example_vec.new)]
        [out-errors : doc_error_vec.Vec (doc_error_vec.new)]
        (for [index (iterator.range 0 (doc_example_vec.len examples))]
          (match (doc-test-example-list-ref examples index)
            [(Example ordinal line expectation code)
              (doc_example_vec.push-ref!
                (&mut out-examples)
                (Example
                  ordinal
                  line
                  (match expectation
                    [(Pass) (Pass)]
                    [(Error) (Error)]
                    [(Run status stdout stderr)
                      (Run status (string.copy stdout) (string.copy stderr))])
                  (string.copy code)))]))
        (for [index (iterator.range 0 (doc_error_vec.len errors))]
          (match (doc-test-error-list-ref errors index)
            [(Error line message)
              (doc_error_vec.push-ref!
                (&mut out-errors)
                (DocTestError.Error line (string.copy message)))]))
        (Extraction out-examples out-errors))]))

;; The source bytes and line/fence scanner are disposable; only extracted code,
;; runnable output expectations and errors survive into compiler typechecking.
(define (doc-test-extract-package-file-text [path : String])
  (:cold) : DocTestExtraction
  (with-scratch
    (match (compiler_load.compiler-load-try-read-optional-file-text (& path))
      [(OkIoString text) (doc-test-extract-source text)]
      [(ErrIoString error)
        (Extraction
          (doc-test-example-list-empty)
          (doc-test-error-list-append
            (doc-test-error-list-empty)
            (DocTestError.Error 1 (io.error-message error))))])))

(defenum DocTestPackageDiscovery
  (Readable bool)
  (Unreadable))

(define (doc-test-discover-package-file [path : (& str)])
  (:cold) : DocTestPackageDiscovery
  (with-scratch
    (match (compiler_load.compiler-load-try-read-optional-file-text path)
      [(ErrIoString _) (Unreadable)]
      [(OkIoString text)
        (Readable
          (and
            (string.contains (& text) "```")
            (match (doc-test-extract-source text)
              [(Extraction examples errors)
                (or
                  (> (doc_example_vec.len (& examples)) 0)
                  (> (doc_error_vec.len (& errors)) 0))])))])))

(defenum DocTestMaybeString
  (No)
  (Some String))

(defstruct DocTestPackageRun
  (name String)
  (manifest-dir String)
  (deps compiler_load.CompilerPkgDeps)
  (profile pkg_profile.PackageProfile)
  (target be_state.CompilerBackendTarget)
  (opt-level i64)
  (mode be_state.CompilerBackendMode)
  (check-config compiler_check_core.CompilerCheckPackageConfig)
  (link-inputs build_run_core.SourceToolLinkInputs))

(defenum DocTestExecution
  (Standalone)
  (Package DocTestPackageRun))

(defenum DocTestFenceInfo
  (Ignore)
  (TypeLisp DocTestFenceMode)
  (Malformed DocTestError))

(defenum DocTestCodeCollect
  (Collect i64 String doc_line_vec.Vec bool))

(defenum DocTestMaybeOutput
  (No String)
  (Some String))

(defenum DocTestRunMetadata
  (Metadata bool i64 bool String bool String doc_error_vec.Vec))

(defenum DocTestRunMetadataParse
  (Ok DocTestExpectation)
  (Err doc_error_vec.Vec))

(defenum DocTestScanState
  (State doc_example_vec.Vec doc_error_vec.Vec i64))

(define (doc-test-example-list-empty) : doc_example_vec.Vec
  (doc_example_vec.new))

(define (doc-test-example-list-count
  [examples : (& examples doc_example_vec.Vec)]) : i64
  (doc_example_vec.len examples))

(define (doc-test-line-copy [line : (& line DocTestLine)])
  (:cold) : DocTestLine
  (match line
    [(Line line-number text) (Line line-number (string.copy text))]))

(define (doc-test-expectation-copy
  [expectation : (& expectation DocTestExpectation)])
  (:cold) : DocTestExpectation
  (match expectation
    [(Pass) (Pass)]
    [(Error) (Error)]
    [(Run status stdout stderr)
      (Run status (string.copy stdout) (string.copy stderr))]))

(define (doc-test-example-list-ref
  [examples : (& examples doc_example_vec.Vec)]
  [index : i64])
  (:cold) : DocTestExample
  (if (and (>= index 0) (< index (doc_example_vec.len examples)))
    (let
      [view : (& examples (Slice DocTestExample))
        (doc_example_vec.view examples)]
      (match (& (array-ref view index))
        [(Example ordinal line expectation code)
          (Example
            ordinal
            line
            (doc-test-expectation-copy expectation)
            (string.copy code))]))
    (Example 0 0 (Pass) "")))

(define (doc-test-example-list-append
  [examples : doc_example_vec.Vec]
  [example : DocTestExample])
  (:cold) : doc_example_vec.Vec
  (let
    [out : doc_example_vec.Vec examples]
    (doc_example_vec.push-ref! (&mut out) example)
    out))

(define (doc-test-error-list-empty) : doc_error_vec.Vec
  (doc_error_vec.new))

(define (doc-test-error-list-count [errors : (& errors doc_error_vec.Vec)]) : i64
  (doc_error_vec.len errors))

(define (doc-test-error-list-ref
  [errors : (& errors doc_error_vec.Vec)]
  [index : i64])
  (:cold) : DocTestError
  (if (and (>= index 0) (< index (doc_error_vec.len errors)))
    (let
      [view : (& errors (Slice DocTestError)) (doc_error_vec.view errors)]
      (match (& (array-ref view index))
        [(Error line message) (DocTestError.Error line (string.copy message))]))
    (DocTestError.Error 0 "")))

(define (doc-test-error-list-append
  [errors : doc_error_vec.Vec]
  [err : DocTestError])
  (:cold) : doc_error_vec.Vec
  (let
    [out : doc_error_vec.Vec errors]
    (doc_error_vec.push-ref! (&mut out) err)
    out))

(define (doc-test-error-list-append-all-from
  [errors : doc_error_vec.Vec]
  [more : (& more doc_error_vec.Vec)]
  [index : i64])
  (:cold) : doc_error_vec.Vec
  (if (>= index (doc-test-error-list-count more))
    errors
    (doc-test-error-list-append-all-from
      (doc-test-error-list-append errors (doc-test-error-list-ref more index))
      more
      (+ index 1))))

(define (doc-test-error-list-append-all
  [errors : doc_error_vec.Vec]
  [more : doc_error_vec.Vec])
  (:cold) : doc_error_vec.Vec
  (doc-test-error-list-append-all-from errors more 0))

(define (doc-test-line-number [line : DocTestLine])
  (:cold) : i64
  (match line
    [(Line line-number _) line-number]))

(define (doc-test-line-text [line : DocTestLine])
  (:cold) : String
  (match line
    [(Line _ text) text]))

(define (doc-test-example-index [example : DocTestExample])
  (:cold) : i64
  (match example
    [(Example index _ _ _) index]))

(define (doc-test-example-source-line [example : DocTestExample])
  (:cold) : i64
  (match example
    [(Example _ source-line _ _) source-line]))

(define (doc-test-example-expectation [example : DocTestExample])
  (:cold) : DocTestExpectation
  (match example
    [(Example _ _ expectation _) expectation]))

(define (doc-test-example-code [example : DocTestExample])
  (:cold) : String
  (match example
    [(Example _ _ _ code) code]))

(define (doc-test-error-line [err : DocTestError])
  (:cold) : i64
  (match err
    [(Error line-number _) line-number]))

(define (doc-test-error-message [err : DocTestError])
  (:cold) : String
  (match err
    [(Error _ message) message]))

(define (doc-test-expectation-error? [expectation : DocTestExpectation])
  (:cold) : bool
  (match expectation
    [(Error) true]
    [(or (Pass) (Run _ _ _)) false]))

(define (doc-test-expectation-run? [expectation : DocTestExpectation])
  (:cold) : bool
  (match expectation
    [(Run _ _ _) true]
    [_ false]))

(define (doc-test-expectation-run-exit [expectation : DocTestExpectation])
  (:cold) : i64
  (match expectation
    [(Run expected-exit _ _) expected-exit]
    [_ -1]))

(define (doc-test-expectation-run-stdout [expectation : DocTestExpectation])
  (:cold) : String
  (match expectation
    [(Run _ expected-stdout _) expected-stdout]
    [_ ""]))

(define (doc-test-expectation-run-stderr [expectation : DocTestExpectation])
  (:cold) : String
  (match expectation
    [(Run _ _ expected-stderr) expected-stderr]
    [_ ""]))

(define (doc-test-space? [c : char]) : bool
  (or (= c ' ') (= c '\t') (= c '\n') (= c '\r')))

(define (doc-test-inline-space? [c : char]) : bool
  (or (= c ' ') (= c '\t')))

(define (doc-test-trim-left [text : String]) : String
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [start : i64 0]
    [done : bool false]
    (while (< i n)
      (if done
        (set! i n)
        (if (doc-test-inline-space? (string.string-ref text i))
          (begin
            (set! start (+ i 1))
            (+= i 1))
          (set! done true))))
    (string.substring text start (- n start))))

(define (doc-test-trim-right [text : String])
  (:cold) : String
  (let
    [end : i64 (string.string-length text)]
    [keep : bool true]
    (while keep
      (if (> end 0)
        (if (doc-test-inline-space? (string.string-ref text (- end 1)))
          (-= end 1)
          (set! keep false))
        (set! keep false)))
    (string.substring text 0 end)))

(define (doc-test-trim [text : String])
  (:cold) : String
  (doc-test-trim-right (doc-test-trim-left text)))

(define (doc-test-char-code [c : char])
  (:cold) : i64
  (cast c : i64))

(define (doc-test-decimal-digit-value [c : char])
  (:cold) : i64
  (let
    [code : i64 (doc-test-char-code c)]
    (if (and (>= code 48) (<= code 57))
      (- code 48)
      -1)))

(define (doc-test-parse-i64 [text : String])
  (:cold) : option_i64.Option
  (let
    [trimmed : String (doc-test-trim text)]
    [n : i64 (string.string-length trimmed)]
    (if (= n 0)
      None
      (let
        [i : i64 0]
        [sign : i64 1]
        [value : i64 0]
        [ok : bool true]
        (when (= (string.string-ref trimmed 0) '-') (set! sign -1) (set! i 1))
        (if (= i n)
          (set! ok false)
          unit)
        (while (and ok (< i n))
          (let
            [digit : i64
              (doc-test-decimal-digit-value (string.string-ref trimmed i))]
            (if (< digit 0)
              (set! ok false)
              (begin
                (set! value (+ (* value 10) digit))
                (+= i 1)))))
        (if ok
          (Some (* sign value))
          None)))))

(define (doc-test-decode-output-literal [text : String])
  (:cold) : DocTestMaybeOutput
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [out : String ""]
    [message : String ""]
    (while (and (= (string.string-length message) 0) (< i n))
      (let
        [c : char (string.string-ref text i)]
        (if (= c '\\')
          (if (>= (+ i 1) n)
            (set! message "trailing escape in doctest output metadata")
            (let
              [esc : char (string.string-ref text (+ i 1))]
              (cond
                [(= esc 'n')
                  (set! out (str_cat.str-cat out "\n" ""))
                  (+= i 2)]
                [(= esc 't')
                  (set! out (str_cat.str-cat out "\t" ""))
                  (+= i 2)]
                [(= esc 'r')
                  (set! out (str_cat.str-cat out "\r" ""))
                  (+= i 2)]
                [(= esc '\\')
                  (set! out (str_cat.str-cat out "\\" ""))
                  (+= i 2)]
                [else
                  (set!
                    message
                    (str_cat.str-cat
                      "unsupported doctest output escape `\\"
                      (string.substring text (+ i 1) 1)
                      "`"))])))
          (begin
            (set! out (str_cat.str-cat out (string.substring text i 1) ""))
            (+= i 1)))))
    (if (= (string.string-length message) 0)
      (Some out)
      (No message))))

(define (doc-test-parse-output-spec [text : String])
  (:cold) : DocTestMaybeOutput
  (let
    [trimmed : String (doc-test-trim text)]
    (if (string.eq trimmed "-")
      (Some "")
      (if (source_text.starts-with? trimmed "literal:")
        (doc-test-decode-output-literal
          (string.substring trimmed 8 (- (string.string-length trimmed) 8)))
        (No "doctest output metadata must be '-' or 'literal:<escaped text>'")))))

(define (doc-test-string-blank? [text : (& text str)]) : bool
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [blank : bool true]
    (while (< i n)
      (if blank
        (if (doc-test-space? (string.string-ref text i))
          (+= i 1)
          (begin
            (set! blank false)
            (set! i n)))
        (set! i n)))
    blank))

(define (doc-test-word-end [text : (& text str)] [start : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    [i : i64 start]
    [keep : bool true]
    (while keep
      (if (< i n)
        (if (doc-test-space? (string.string-ref text i))
          (set! keep false)
          (+= i 1))
        (set! keep false)))
    i))

(define (doc-test-doc-comment-body-with-prefix
  [line : String]
  [prefix : String]) : DocTestMaybeString
  (let
    [trimmed : String (doc-test-trim-left line)]
    (if (source_text.starts-with? trimmed prefix)
      (let
        [prefix-len : i64 (string.string-length prefix)]
        [trimmed-len : i64 (string.string-length trimmed)]
        [body : String
          (string.substring trimmed prefix-len (- trimmed-len prefix-len))]
        (if (> (string.string-length body) 0)
          (if (= (string.string-ref body 0) ' ')
            (Some (string.substring body 1 (- (string.string-length body) 1)))
            (Some body))
          (Some body)))
      (No))))

(define (doc-test-module-doc-comment-body [line : String]) : DocTestMaybeString
  (doc-test-doc-comment-body-with-prefix line ";#"))

(define (doc-test-item-doc-comment-body [line : String]) : DocTestMaybeString
  (doc-test-doc-comment-body-with-prefix line ";:"))

(define (doc-test-starts-with-form-head? [text : (& text str)] [head : String]) : bool
  (if (source_text.starts-with? text head)
    (let
      [head-len : i64 (string.string-length head)]
      [text-len : i64 (string.string-length text)]
      (if (= head-len text-len)
        true
        (let
          [c : char (string.string-ref text head-len)]
          (or (doc-test-space? c) (= c '(') (= c ')')))))
    false))

(define (doc-test-supported-item-declaration? [line : String]) : bool
  (let
    [trimmed : String (doc-test-trim-left line)]
    (if (> (string.string-length trimmed) 0)
      (if (= (string.string-ref trimmed 0) '(')
        (let
          [rest : String
            (doc-test-trim-left
              (string.substring trimmed 1 (- (string.string-length trimmed) 1)))]
          (or
            (doc-test-starts-with-form-head? rest "define")
            (doc-test-starts-with-form-head? rest "extern")
            (doc-test-starts-with-form-head? rest "defenum")
            (doc-test-starts-with-form-head? rest "defstruct")))
        false)
      false)))

(define (doc-test-parse-fence-options
  [text : String]
  [line-number : i64]
  [mode : DocTestFenceMode])
  (:cold) : DocTestFenceInfo
  (let
    [trimmed : String (doc-test-trim-left text)]
    (if (= (string.string-length trimmed) 0)
      (TypeLisp mode)
      (let
        [end : i64 (doc-test-word-end trimmed 0)]
        [option : String (string.substring trimmed 0 end)]
        [rest : String
          (string.substring trimmed end (- (string.string-length trimmed) end))]
        (if (string.eq option "expect-error")
          (match mode
            [(Run)
              (Malformed
                (Error
                  line-number
                  "TypeLisp doctest options `run` and `expect-error` cannot be combined"))]
            [(Check _)
              (doc-test-parse-fence-options rest line-number (Check (Error)))])
          (if (string.eq option "run")
            (match (owned_view.compiler-owned-shared-view mode)
              [(Run) (doc-test-parse-fence-options rest line-number mode)]
              [(Check expectation)
                (if (doc-test-expectation-error? expectation)
                  (Malformed
                    (Error
                      line-number
                      "TypeLisp doctest options `run` and `expect-error` cannot be combined"))
                  (doc-test-parse-fence-options rest line-number (Run)))])
            (Malformed
              (Error
                line-number
                (str_cat.str-cat
                  "unsupported TypeLisp doctest option `"
                  option
                  "`")))))))))

(define (doc-test-parse-fence-info [info : String] [line-number : i64])
  (:cold) : DocTestFenceInfo
  (let
    [trimmed : String (doc-test-trim-left info)]
    (if (= (string.string-length trimmed) 0)
      (Ignore)
      (let
        [end : i64 (doc-test-word-end trimmed 0)]
        [language : String (string.substring trimmed 0 end)]
        [rest : String
          (string.substring trimmed end (- (string.string-length trimmed) end))]
        (if (or (string.eq language "typelisp") (string.eq language "tl"))
          (doc-test-parse-fence-options rest line-number (Check (Pass)))
          (Ignore))))))

(define (doc-test-skip-ignored-fence-from
  [lines : (& lines doc_line_vec.Vec)]
  [index : i64])
  (:cold) : i64
  (if (>= index (doc_line_vec.len (& lines)))
    (doc_line_vec.len (& lines))
    (let
      [view : (& lines (Slice DocTestLine)) (doc_line_vec.view lines)]
      [line : DocTestLine (doc-test-line-copy (& (array-ref view index)))]
      (if (source_text.starts-with?
        (doc-test-trim-left (doc-test-line-text line))
        "```")
        (+ index 1)
        (doc-test-skip-ignored-fence-from lines (+ index 1))))))

(define (doc-test-collect-code-inner
  [lines : (& lines doc_line_vec.Vec)]
  [index : i64]
  [code : String]
  [collected : doc_line_vec.Vec])
  (:cold) : DocTestCodeCollect
  (if (>= index (doc_line_vec.len (& lines)))
    (Collect (doc_line_vec.len (& lines)) code collected false)
    (let
      [view : (& lines (Slice DocTestLine)) (doc_line_vec.view lines)]
      [line : DocTestLine (doc-test-line-copy (& (array-ref view index)))]
      (if (source_text.starts-with?
        (doc-test-trim-left (doc-test-line-text (doc-test-line-copy (& line))))
        "```")
        (Collect (+ index 1) code collected true)
        (let
          [out : doc_line_vec.Vec collected]
          (doc_line_vec.push-ref! (&mut out) (doc-test-line-copy (& line)))
          (doc-test-collect-code-inner
            lines
            (+ index 1)
            (str_cat.str-cat code (doc-test-line-text line) "\n")
            out))))))

(define (doc-test-collect-code
  [lines : (& lines doc_line_vec.Vec)]
  [index : i64])
  (:cold) : DocTestCodeCollect
  (doc-test-collect-code-inner lines index "" (doc_line_vec.new)))

(define (doc-test-metadata-value [line : DocTestLine] [prefix : String])
  (:cold) : DocTestMaybeString
  (let
    [trimmed : String (doc-test-trim-left (doc-test-line-text line))]
    (if (source_text.starts-with? trimmed prefix)
      (Some
        (doc-test-trim
          (string.substring
            trimmed
            (string.string-length prefix)
            (- (string.string-length trimmed) (string.string-length prefix)))))
      (No))))

(define (doc-test-metadata-line? [line : DocTestLine])
  (:cold) : bool
  (source_text.starts-with?
    (doc-test-trim-left (doc-test-line-text line))
    ";; doctest-"))

(define (doc-test-run-metadata-append-error
  [metadata : DocTestRunMetadata]
  [err : DocTestError])
  (:cold) : DocTestRunMetadata
  (match metadata
    [(Metadata
        has-exit
        expected-exit
        has-stdout
        expected-stdout
        has-stderr
        expected-stderr
        errors)
      (Metadata
        has-exit
        expected-exit
        has-stdout
        expected-stdout
        has-stderr
        expected-stderr
        (doc-test-error-list-append errors err))]))

(define (doc-test-run-metadata-set-exit
  [metadata : DocTestRunMetadata]
  [line : DocTestLine]
  [text : String])
  (:cold) : DocTestRunMetadata
  (match (owned_view.compiler-owned-shared-view metadata)
    [(Metadata
        has-exit
        expected-exit
        has-stdout
        expected-stdout
        has-stderr
        expected-stderr
        errors)
      (if has-exit
        (doc-test-run-metadata-append-error
          metadata
          (Error (doc-test-line-number line) "duplicate doctest-exit metadata"))
        (match (doc-test-parse-i64 text)
          [(Some parsed)
            (Metadata
              true
              parsed
              has-stdout
              expected-stdout
              has-stderr
              expected-stderr
              errors)]
          [None
            (doc-test-run-metadata-append-error
              (Metadata
                true
                expected-exit
                has-stdout
                expected-stdout
                has-stderr
                expected-stderr
                errors)
              (Error
                (doc-test-line-number line)
                "doctest-exit metadata must be an integer"))]))]))

(define (doc-test-run-metadata-set-stdout
  [metadata : DocTestRunMetadata]
  [line : DocTestLine]
  [text : String])
  (:cold) : DocTestRunMetadata
  (match (owned_view.compiler-owned-shared-view metadata)
    [(Metadata
        has-exit
        expected-exit
        has-stdout
        expected-stdout
        has-stderr
        expected-stderr
        errors)
      (if has-stdout
        (doc-test-run-metadata-append-error
          metadata
          (Error
            (doc-test-line-number line)
            "duplicate doctest-stdout metadata"))
        (match (doc-test-parse-output-spec text)
          [(Some parsed)
            (Metadata
              has-exit
              expected-exit
              true
              parsed
              has-stderr
              expected-stderr
              errors)]
          [(No message)
            (doc-test-run-metadata-append-error
              metadata
              (Error (doc-test-line-number line) message))]))]))

(define (doc-test-run-metadata-set-stderr
  [metadata : DocTestRunMetadata]
  [line : DocTestLine]
  [text : String])
  (:cold) : DocTestRunMetadata
  (match (owned_view.compiler-owned-shared-view metadata)
    [(Metadata
        has-exit
        expected-exit
        has-stdout
        expected-stdout
        has-stderr
        expected-stderr
        errors)
      (if has-stderr
        (doc-test-run-metadata-append-error
          metadata
          (Error
            (doc-test-line-number line)
            "duplicate doctest-stderr metadata"))
        (match (doc-test-parse-output-spec text)
          [(Some parsed)
            (Metadata
              has-exit
              expected-exit
              has-stdout
              expected-stdout
              true
              parsed
              errors)]
          [(No message)
            (doc-test-run-metadata-append-error
              metadata
              (Error (doc-test-line-number line) message))]))]))

(define (doc-test-run-metadata-parse-line
  [metadata : DocTestRunMetadata]
  [line : DocTestLine])
  (:cold) : DocTestRunMetadata
  (match (doc-test-metadata-value
    (owned_view.compiler-owned-shared-view line)
    ";; doctest-exit:")
    [(Some value) (doc-test-run-metadata-set-exit metadata line value)]
    [(No)
      (match (doc-test-metadata-value
        (owned_view.compiler-owned-shared-view line)
        ";; doctest-stdout:")
        [(Some value) (doc-test-run-metadata-set-stdout metadata line value)]
        [(No)
          (match (doc-test-metadata-value
            (owned_view.compiler-owned-shared-view line)
            ";; doctest-stderr:")
            [(Some value)
              (doc-test-run-metadata-set-stderr metadata line value)]
            [(No)
              (if (doc-test-metadata-line?
                (owned_view.compiler-owned-shared-view line))
                (doc-test-run-metadata-append-error
                  metadata
                  (Error
                    (doc-test-line-number line)
                    "unsupported runnable doctest metadata"))
                metadata)])])]))

(define (doc-test-run-metadata-parse-lines-from
  [lines : (& lines doc_line_vec.Vec)]
  [metadata : DocTestRunMetadata]
  [index : i64])
  (:cold) : DocTestRunMetadata
  (if (>= index (doc_line_vec.len (& lines)))
    metadata
    (let
      [view : (& lines (Slice DocTestLine)) (doc_line_vec.view lines)]
      (doc-test-run-metadata-parse-lines-from
        lines
        (doc-test-run-metadata-parse-line
          metadata
          (doc-test-line-copy (& (array-ref view index))))
        (+ index 1)))))

(define (doc-test-run-metadata-parse-lines
  [lines : doc_line_vec.Vec]
  [metadata : DocTestRunMetadata])
  (:cold) : DocTestRunMetadata
  (doc-test-run-metadata-parse-lines-from lines metadata 0))

(define (doc-test-parse-run-metadata
  [source-line : i64]
  [lines : doc_line_vec.Vec])
  (:cold) : DocTestRunMetadataParse
  (match (doc-test-run-metadata-parse-lines
    lines
    (Metadata false 0 false "" false "" (doc-test-error-list-empty)))
    [(Metadata
        has-exit
        expected-exit
        _
        expected-stdout
        _
        expected-stderr
        errors)
      (let
        [all-errors : doc_error_vec.Vec
          (if has-exit
            errors
            (doc-test-error-list-append
              errors
              (Error
                source-line
                "runnable TypeLisp doctest requires doctest-exit metadata")))]
        (if (= (doc-test-error-list-count all-errors) 0)
          (Ok (Run expected-exit expected-stdout expected-stderr))
          (Err all-errors)))]))

(define (doc-test-scan-type-lisp-fence
  [lines : (& lines doc_line_vec.Vec)]
  [index : i64]
  [state : DocTestScanState]
  [source-line : i64]
  [mode : DocTestFenceMode])
  (:cold) : DocTestScanState
  (match (doc-test-collect-code lines index)
    [(Collect remaining code code-lines closed)
      (match state
        [(State examples errors next-index)
          (if closed
            (if (doc-test-string-blank? code)
              (doc-test-scan-doc-block-from
                lines
                remaining
                (State
                  examples
                  (doc-test-error-list-append
                    errors
                    (Error source-line "empty TypeLisp doctest fence"))
                  next-index))
              (doc-test-scan-doc-block-from
                lines
                remaining
                (match mode
                  [(Check expectation)
                    (State
                      (doc-test-example-list-append
                        examples
                        (Example next-index source-line expectation code))
                      errors
                      (+ next-index 1))]
                  [(Run)
                    (match (doc-test-parse-run-metadata source-line code-lines)
                      [(Ok expectation)
                        (State
                          (doc-test-example-list-append
                            examples
                            (Example next-index source-line expectation code))
                          errors
                          (+ next-index 1))]
                      [(Err metadata-errors)
                        (State
                          examples
                          (doc-test-error-list-append-all
                            errors
                            metadata-errors)
                          next-index)])])))
            (State
              examples
              (doc-test-error-list-append
                errors
                (Error source-line "unterminated TypeLisp doctest fence"))
              next-index))])]))

(define (doc-test-scan-doc-block-from
  [lines : (& lines doc_line_vec.Vec)]
  [index : i64]
  [state : DocTestScanState]) : DocTestScanState
  (if (>= index (doc_line_vec.len (& lines)))
    state
    (let
      [view : (& lines (Slice DocTestLine)) (doc_line_vec.view lines)]
      [line : DocTestLine (doc-test-line-copy (& (array-ref view index)))]
      [trimmed : String
        (doc-test-trim-left (doc-test-line-text (doc-test-line-copy (& line))))]
      (if (source_text.starts-with? trimmed "```")
        (let
          [info : String
            (string.substring trimmed 3 (- (string.string-length trimmed) 3))]
          (match (doc-test-parse-fence-info
            info
            (doc-test-line-number (owned_view.compiler-owned-shared-view line)))
            [(Ignore)
              (doc-test-scan-doc-block-from
                lines
                (doc-test-skip-ignored-fence-from lines (+ index 1))
                state)]
            [(Malformed err)
              (match state
                [(State examples errors next-index)
                  (doc-test-scan-doc-block-from
                    lines
                    (doc-test-skip-ignored-fence-from lines (+ index 1))
                    (State
                      examples
                      (doc-test-error-list-append errors err)
                      next-index))])]
            [(TypeLisp expectation)
              (doc-test-scan-type-lisp-fence
                lines
                (+ index 1)
                state
                (doc-test-line-number line)
                expectation)]))
        (doc-test-scan-doc-block-from lines (+ index 1) state)))))

(define (doc-test-scan-doc-block
  [lines : (& lines doc_line_vec.Vec)]
  [state : DocTestScanState]) : DocTestScanState
  (doc-test-scan-doc-block-from lines 0 state))

(define (doc-test-extract-source [src : String]) : DocTestExtraction
  (let
    [n : i64 (string.string-length src)]
    [pos : i64 0]
    [line-number : i64 1]
    [module-lines : doc_line_vec.Vec (doc_line_vec.new)]
    [pending-lines : doc_line_vec.Vec (doc_line_vec.new)]
    [state : DocTestScanState
      (State (doc-test-example-list-empty) (doc-test-error-list-empty) 1)]
    (while (< pos n)
      (let
        [line-end : i64 (source_text.line-end src pos)]
        [line : String (string.substring src pos (- line-end pos))]
        (match (doc-test-module-doc-comment-body
          (owned_view.compiler-owned-shared-view line))
          [(Some body)
            (set! pending-lines (doc_line_vec.new))
            (doc_line_vec.push-ref! (&mut module-lines) (Line line-number body))]
          [(No)
            (unless
              (doc-test-string-blank? line)
              (set! state (doc-test-scan-doc-block module-lines state))
              (set! module-lines (doc_line_vec.new))
              (match (doc-test-item-doc-comment-body
                (owned_view.compiler-owned-shared-view line))
                [(Some body)
                  (doc_line_vec.push-ref!
                    (&mut pending-lines)
                    (Line line-number body))]
                [(No)
                  (if (doc-test-supported-item-declaration? line)
                    (begin
                      (set! state (doc-test-scan-doc-block pending-lines state))
                      (set! pending-lines (doc_line_vec.new)))
                    (set! pending-lines (doc_line_vec.new)))]))])
        (set! pos (source_text.next-line-start src line-end))
        (+= line-number 1)))
    (set! state (doc-test-scan-doc-block module-lines state))
    (match state
      [(State examples errors _) (Extraction examples errors)])))

;; --- runner --------------------------------------------------------------------
;; A single doctest failure: the doc'd source path, the fence's 1-based source
;; line, the example index (`-1` for a fence-level extraction error that has no
;; example), and a human-readable reason (the rendered diagnostic when one is
;; available).
(defenum DocTestRunFailure
  (Failure String i64 i64 String))

(import (vector.vector DocTestRunFailure core) as doc_run_failure_vec)

;; Outcome of running a source: how many examples were checked, which failed,
;; and any rendered compiler advisories captured during checking/compilation.
(defenum DocTestRunReport
  (Report i64 doc_run_failure_vec.Vec String))

(define (clone-doc-test-run-report [report : (& DocTestRunReport)])
  (:cold) : DocTestRunReport
  (match report
    [(Report count failures advisories)
      (let
        [copied : doc_run_failure_vec.Vec
          (doc_run_failure_vec.with-capacity (doc_run_failure_vec.len failures))]
        (for [index (iterator.range 0 (doc_run_failure_vec.len failures))]
          (doc_run_failure_vec.push-ref!
            (&mut copied)
            (doc-test-run-failure-list-ref failures index)))
        (Report count copied (string.copy advisories)))]))

(defenum DocTestMaybeFailure
  (No)
  (Some DocTestRunFailure))

(define (doc-test-run-report-count [report : DocTestRunReport])
  (:cold) : i64
  (match report
    [(Report count _ _) count]))

(define (doc-test-run-report-failures [report : DocTestRunReport]) : doc_run_failure_vec.Vec
  (match report
    [(Report _ failures _) failures]))

(define (doc-test-run-report-advisories [report : (& report DocTestRunReport)]) : String
  (match report
    [(Report _ _ advisories) (string.copy advisories)]))

(define (doc-test-run-report-with-advisories
  [report : DocTestRunReport]
  [advisories : String])
  (:cold) : DocTestRunReport
  (match report
    [(Report count failures _) (Report count failures advisories)]))

(define (doc-test-append-advisories!
  [advisories-out : (&mut advisories-out doc_svec.Vec)]
  [advisories : (& advisories cdiag.CompilerAdvisoryList)])
  (:cold) : unit
  (let
    [rendered : String (driver.compiler-driver-render-advisories advisories)]
    (when
      (> (string.string-length (& rendered)) 0)
      (doc_svec.push-ref! advisories-out rendered))))

(define (doc-test-join-advisories [chunks : (& chunks doc_svec.Vec)]) : String
  (let
    [count : i64 (doc_svec.len chunks)]
    (if (= count 0)
      ""
      (let
        [buf : text_buf.TextBuf (text_buf.empty)]
        (for [index (iterator.range 0 count)]
          (text_buf.append! buf (doc_svec.get chunks index "")))
        (text_buf.render buf)))))

(define (doc-test-run-failure-list-empty) : doc_run_failure_vec.Vec
  (doc_run_failure_vec.new))

(define (doc-test-run-failure-list-count
  [failures : (& failures doc_run_failure_vec.Vec)]) : i64
  (doc_run_failure_vec.len (& failures)))

(define (doc-test-run-failure-list-ref
  [failures : (& failures doc_run_failure_vec.Vec)]
  [index : i64])
  (:cold) : DocTestRunFailure
  (if (and (>= index 0) (< index (doc_run_failure_vec.len failures)))
    (let
      [view : (& failures (Slice DocTestRunFailure))
        (doc_run_failure_vec.view failures)]
      (match (& (array-ref view index))
        [(Failure path line ordinal message)
          (Failure (string.copy path) line ordinal (string.copy message))]))
    (Failure "" 0 0 "")))

(define (doc-test-run-report-ok? [report : (& DocTestRunReport)]) : bool
  (match report
    [(Report _ failures _) (= (doc_run_failure_vec.len failures) 0)]))

(define (doc-test-run-report-add-prefix-count
  [prefix-count : i64]
  [report : DocTestRunReport])
  (:cold) : DocTestRunReport
  (match report
    [(Report count failures advisories)
      (Report (+ prefix-count count) failures advisories)]))

(define (doc-test-run-failure-list-append
  [failures : doc_run_failure_vec.Vec]
  [failure : DocTestRunFailure])
  (:cold) : doc_run_failure_vec.Vec
  (let
    [out : doc_run_failure_vec.Vec failures]
    (doc_run_failure_vec.push-ref! (&mut out) failure)
    out))

;; Render a failure as `path:line: message`. Fence-level extraction
;; errors use index `-1`; example failures include the example number in their
;; message.
(define (doc-test-run-failure-render [failure : DocTestRunFailure])
  (:cold) : String
  (match failure
    [(Failure path line index message)
      (let
        [location : String
          (str_cat.str-cat path ":" (string.int->string line) ": ")]
        (cdiag.compiler-diagnostic-tool-message
          (DocExample)
          (str_cat.str-cat location message)))]))

(define (doc-test-unexpected-pass-message [index : i64])
  (:cold) : String
  (str_cat.str-cat
    "doctest example "
    (string.int->string index)
    " was expected to fail but passed"))

(define (doc-test-public-diagnostic-render [diag : cdiag.CompilerDiagnostic])
  (:cold) : String
  (cdiag.compiler-diagnostic-render-tool-source (& diag)))

(define (doc-test-unexpected-error-message
  [index : i64]
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : String
  (str_cat.str-cat
    "doctest example "
    (string.int->string index)
    " was expected to pass\n"
    (doc-test-public-diagnostic-render diag)))

;; Runnable doctests spawn nested build/run commands from a generated test
;; binary. This is a required gate on both Linux and Windows because skipped
;; runnable doctests can hide target-specific compiler/runtime bugs.
(define (doc-test-runnable-target-supported?
  [target : be_state.CompilerBackendTarget])
  (:cold) : bool
  (let
    [selected : String (build_run_core.source-tool-target-name target)]
    [host : String
      (build_run_core.source-tool-target-name
        (build_run_core.source-tool-default-target))]
    (string.eq (& selected) (& host))))

(define (doc-test-runnable-unsupported-message
  [index : i64]
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (str_cat.str-cat
    "doctest example "
    (string.int->string index)
    " is a runnable doctest, but runnable doctests are unsupported on target "
    (build_run_core.source-tool-target-name target)))

(define (doc-test-runnable-compile-message [index : i64] [message : String])
  (:cold) : String
  (str_cat.str-cat
    "doctest example "
    (string.int->string index)
    " runnable compile failed\n"
    message))

(define (doc-test-runnable-build-message [index : i64] [message : String])
  (:cold) : String
  (str_cat.str-cat
    "doctest example "
    (string.int->string index)
    " runnable build failed\n"
    message))

(define (doc-test-runnable-exec-message [index : i64] [message : String])
  (:cold) : String
  (str_cat.str-cat
    "doctest example "
    (string.int->string index)
    " runnable execution failed: "
    message))

(define (doc-test-output-comparison-message
  [name : String]
  [expected : String]
  [actual : String])
  (:cold) : String
  (str_cat.str-cat
    "expected "
    (owned_view.compiler-owned-shared-view name)
    ":\n"
    expected
    "\nactual "
    name
    ":\n"
    actual))

(define (doc-test-normalize-windows-crlf [text : String])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [out : String ""]
    (while (< i n)
      (if (and
        (= (string.string-ref text i) '\r')
        (< (+ i 1) n)
        (= (string.string-ref text (+ i 1)) '\n'))
        (begin
          (set! out (str_cat.str-cat out "\n" ""))
          (+= i 2))
        (begin
          (set! out (str_cat.str-cat out (string.substring text i 1) ""))
          (+= i 1))))
    out))

(define (doc-test-normalize-output-for-target
  [target : be_state.CompilerBackendTarget]
  [text : String])
  (:cold) : String
  (match target
    [(Linux) text]
    [(Windows) (doc-test-normalize-windows-crlf text)]))

(define (doc-test-runnable-mismatch-message
  [index : i64]
  [expectation : DocTestExpectation]
  [target : be_state.CompilerBackendTarget]
  [output : process.ProcessOutput])
  (:cold) : String
  (let
    [expected-exit : i64
      (doc-test-expectation-run-exit
        (owned_view.compiler-owned-shared-view expectation))]
    [expected-stdout : String
      (doc-test-expectation-run-stdout
        (owned_view.compiler-owned-shared-view expectation))]
    [expected-stderr : String (doc-test-expectation-run-stderr expectation)]
    [actual-exit : i64 (process.output-status output)]
    [actual-stdout : String
      (doc-test-normalize-output-for-target
        target
        (process.output-stdout output))]
    [actual-stderr : String
      (doc-test-normalize-output-for-target
        target
        (process.output-stderr output))]
    (str_cat.str-cat
      "doctest example "
      (string.int->string index)
      " runnable output mismatch\nexpected exit: "
      (string.int->string expected-exit)
      "\nactual exit: "
      (string.int->string actual-exit)
      "\n"
      (doc-test-output-comparison-message
        "stdout"
        expected-stdout
        actual-stdout)
      "\n"
      (doc-test-output-comparison-message
        "stderr"
        expected-stderr
        actual-stderr))))

(define (doc-test-runnable-output-matches?
  [expectation : DocTestExpectation]
  [target : be_state.CompilerBackendTarget]
  [output : (& output process.ProcessOutput)])
  (:cold) : bool
  (if (=
    (doc-test-expectation-run-exit
      (owned_view.compiler-owned-shared-view expectation))
    (process.output-status output))
    (if (string.eq
      (doc-test-expectation-run-stdout
        (owned_view.compiler-owned-shared-view expectation))
      (doc-test-normalize-output-for-target
        target
        (process.output-stdout output)))
      (string.eq
        (doc-test-expectation-run-stderr expectation)
        (doc-test-normalize-output-for-target
          target
          (process.output-stderr output)))
      false)
    false))

(define (doc-test-runnable-advisories!
  [virtual-path : (& str)]
  [code : (& str)]
  [advisories-out : (&mut doc_svec.Vec)]
  [advisories : (& cdiag.CompilerAdvisoryList)]) : unit
  (if (events.machine?)
    (doc-test-emit-source-advisories! virtual-path code advisories)
    (doc-test-append-advisories! advisories-out advisories)))

(define (doc-test-emit-runnable-assembly
  [path : String]
  [example : DocTestExample]
  [stdlib-roots : doc_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : build_run_core.ResultSourceToolString
  (driver.compiler-driver-reset-file-state!)
  (driver.compiler-driver-state-clear-pool-backed-caches!)
  (let
    [index : i64
      (doc-test-example-index (owned_view.compiler-owned-shared-view example))]
    [virtual-path : String (doc-test-example-virtual-path path index)]
    [code : String (doc-test-example-code example)]
    [cfgs : sym_i64_env.SymI64Env
      (driver.compiler-driver-target-cfgs target (cfg_core.compiler-cfg-empty))]
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : build_run_core.ResultSourceToolString
      (match (driver.compiler-driver-load-source-with-runtime-with-pools
        (owned_view.compiler-owned-shared-view virtual-path)
        (string.copy (& code))
        (owned_view.compiler-owned-shared-view stdlib-roots)
        cfgs
        pools)
        [(Ok decls paths _ _)
          ;; Lower for the target the example is emitted for, as `compile`
          ;; does: the return-storage authority records the lowering ABI and
          ;; the backend refuses one captured for another target.
          (match (lower.lower-compiler-program-with-decl-paths-mode-cache-and-pools
            (owned_view.compiler-owned-shared-view virtual-path)
            (ast.ast-program decls)
            paths
            (driver.compiler-driver-lower-mode-for-target
              target
              (be_state.CompilerBackendMode.Scalar))
            stdlib-roots
            cfgs
            (tc.tc-prefix-default-cache-scope)
            pools)
            [(Ok program spans lower-state)
              (let
                [emitted : driver.ResultCompilerDriver
                  (driver.compiler-driver-emit-lowered-with-level
                    (string.copy (& virtual-path))
                    program
                    spans
                    target
                    true
                    (opt.compiler-optimize-default-level)
                    lower-state)]
                [result : build_run_core.ResultSourceToolString
                  (match emitted
                    [(Ok asm advisories)
                      (doc-test-runnable-advisories!
                        (& virtual-path)
                        (& code)
                        advisories-out
                        (& advisories))
                      (Ok
                        (build_run_core.source-tool-augment-assembly-for-target
                          asm
                          target))]
                    [(Err diag advisories)
                      (doc-test-runnable-advisories!
                        (& virtual-path)
                        (& code)
                        advisories-out
                        (& advisories))
                      (doc-example-emit-diagnostic!
                        (& virtual-path)
                        (& code)
                        (deref diag))
                      (Err
                        (cdiag.compiler-diagnostic-render-tool-source
                          (deref diag)))])]
                (driver.compiler-driver-release-lower-arenas-after-emit!
                  lower-state)
                result)]
            [(Err diag)
              (doc-example-emit-diagnostic!
                (& virtual-path)
                (& code)
                (deref diag))
              (Err (cdiag.compiler-diagnostic-render-tool-source (deref diag)))])]
        [(Err diag)
          (doc-example-emit-diagnostic! (& virtual-path) (& code) (deref diag))
          (Err (cdiag.compiler-diagnostic-render-tool-source (deref diag)))])]
    (driver.compiler-driver-state-clear-pool-backed-caches!)
    (driver.compiler-driver-reset-file-state!)
    result))

(define (doc-test-emit-package-runnable-in-scope
  [scope : (&mut driver.CompilerDriverPackageRuntimeScope)]
  [path : String]
  [code : String]
  [roots : doc_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [package-run : (& DocTestPackageRun)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : build_run_core.ResultSourceToolString
  (let
    [cfgs : sym_i64_env.SymI64Env
      (cfg_core.compiler-cfg-snapshot-to-env (& package-run.check-config.cfgs))]
    [opt-level : i64 package-run.opt-level]
    (compiler_load.compiler-load-session-set-package-profile!
      (compiler_load.compiler-load-serial-test-session-state)
      (pkg_profile.clone-package-profile (& package-run.profile)))
    (compiler_dependency_tlci.compiler-dependency-tlci-prepare-deps!
      (compiler_load.compiler-load-serial-test-session-state)
      (string.copy (& package-run.manifest-dir))
      (compiler_load.clone-compiler-pkg-deps (& package-run.deps)))
    (match (driver.compiler-driver-package-runtime-open-tli!
      scope
      (& path)
      (& package-run.manifest-dir)
      (& package-run.deps)
      target
      (& roots)
      cfgs
      (cfg_core.compiler-cfg-snapshot-to-env
        (& package-run.check-config.graph.cfgs))
      (& package-run.check-config.graph.roots)
      opt-level
      true)
      [(Err diag)
        (doc-example-emit-diagnostic! (& path) (& code) (deref diag))
        (return
          (Err
            (compiler_load.compiler-load-render-package-diagnostic (deref diag))))]
      [(Ok) unit])
    (match (driver.compiler-driver-package-runtime-load-entry
      scope
      (& path)
      (compiler_load.CompilerLoadMaybeString.CompilerLoadSomeString
        (string.copy (& code)))
      (& roots)
      (& package-run.manifest-dir)
      (& package-run.deps)
      true
      cfgs)
      [(Err diag)
        (doc-example-emit-diagnostic! (& path) (& code) (deref diag))
        (Err (cdiag.compiler-diagnostic-render-tool-source (deref diag)))]
      [(Ok decls paths _ _)
        (let
          [owned-paths : ast.AstDeclPathList
            (compiler_load.compiler-load-package-owned-paths-for-decls
              (& package-run.name)
              (& package-run.manifest-dir)
              (& roots)
              (& path)
              (& decls)
              (& paths))]
          (match (driver.compiler-driver-emit-lowered-result-with-level-mode-entry-and-crt
            (string.copy (& path))
            (driver.compiler-driver-package-runtime-lower
              scope
              (string.copy (& package-run.name))
              target
              (be_state.clone-compiler-backend-mode (& package-run.mode))
              decls
              owned-paths
              cfgs
              opt-level)
            target
            true
            (be_state.clone-compiler-backend-mode (& package-run.mode))
            opt-level
            true
            (build_run_core.source-tool-linux-crt-entry?
              target
              (& package-run.link-inputs))
            false)
            [(Ok asm advisories)
              (doc-test-runnable-advisories!
                (& path)
                (& code)
                advisories-out
                (& advisories))
              (Ok
                (build_run_core.source-tool-augment-assembly-for-target
                  asm
                  target))]
            [(Err diag advisories)
              (doc-test-runnable-advisories!
                (& path)
                (& code)
                advisories-out
                (& advisories))
              (doc-example-emit-diagnostic! (& path) (& code) (deref diag))
              (Err (cdiag.compiler-diagnostic-render-tool-source (deref diag)))]))])))

(define (doc-test-emit-package-runnable-assembly
  [path : String]
  [code : String]
  [roots : doc_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [package-run : (& DocTestPackageRun)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : build_run_core.ResultSourceToolString
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (let
        [scope : driver.CompilerDriverPackageRuntimeScope
          (unsafe
            ;; unsafe: the runtime scope installs a load session until release
            (driver.compiler-driver-package-runtime-scope-new home))]
        [result : build_run_core.ResultSourceToolString
          (in-arena
            home
            (unsafe
              ;; unsafe: the scope owns frontend state and is released below
              (doc-test-emit-package-runnable-in-scope
                (&mut scope)
                path
                code
                roots
                target
                package-run
                advisories-out)))]
        (unsafe
          ;; unsafe: restore the enclosing load session before scratch ends
          (driver.compiler-driver-package-runtime-scope-release! scope))
        result))))

(define (doc-test-runnable-output-record!
  [path : (& str)]
  [source-line : i64]
  [index : i64]
  [expectation : (& DocTestExpectation)]
  [target : be_state.CompilerBackendTarget]
  [output : (& process.ProcessOutput)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord
          (doc-test-event-record "doctest-output" path source-line index)]
        (match expectation
          [(Run exit-code stdout stderr)
            (events.int-field (&mut out) "expected_exit_code" exit-code)
            (events.string-field (&mut out) "expected_stdout" stdout)
            (events.string-field (&mut out) "expected_stderr" stderr)]
          [_ unit])
        (events.int-field (&mut out) "exit_code" (process.output-status output))
        (events.string-field
          (&mut out)
          "stdout"
          (&
            (doc-test-normalize-output-for-target
              target
              (process.output-stdout output))))
        (events.string-field
          (&mut out)
          "stderr"
          (&
            (doc-test-normalize-output-for-target
              target
              (process.output-stderr output))))
        (events.finish-record! out)))))

(define (doc-test-run-runnable-output
  [path : String]
  [example : DocTestExample]
  [stdlib-roots : doc_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [temp-dir : String]
  [execution : (& DocTestExecution)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestMaybeFailure
  (let
    [index : i64
      (doc-test-example-index (owned_view.compiler-owned-shared-view example))]
    [source-line : i64
      (doc-test-example-source-line
        (owned_view.compiler-owned-shared-view example))]
    [expectation : DocTestExpectation
      (doc-test-example-expectation
        (owned_view.compiler-owned-shared-view example))]
    [virtual-path : String
      (doc-test-example-virtual-path
        (owned_view.compiler-owned-shared-view path)
        index)]
    [files : build_run_core.SourceToolTempFiles
      (build_run_core.source-tool-temp-files
        temp-dir
        (string.copy (& virtual-path))
        target)]
    [message : DocTestMaybeString
      (match (match execution
        [(Standalone)
          (doc-test-emit-runnable-assembly
            (string.copy (& path))
            example
            stdlib-roots
            target
            advisories-out)]
        [(Package package-run)
          (doc-test-emit-package-runnable-assembly
            virtual-path
            (doc-test-example-code example)
            stdlib-roots
            target
            package-run
            advisories-out)])
        [(Err message) (Some (doc-test-runnable-compile-message index message))]
        [(Ok asm)
          (match (build_run_core.source-tool-link-and-run
            (build_run_core.SourceToolLinkRequest
              ""
              (Assembly asm)
              target
              (opt.compiler-optimize-default-level)
              (Scalar)
              (compiler_load.compiler-load-invocation-debug-info?)
              (match execution
                [(Standalone) (build_run_core.source-tool-link-inputs-empty)]
                [(Package package-run)
                  (build_run_core.clone-source-tool-link-inputs
                    (& package-run.link-inputs))])
              (owned_view.compiler-owned-shared-view files)
              "doctest: failed to write assembly artifact")
            (process.args-empty)
            (process.env-empty)
            false)
            [(LinkFailed message)
              (Some (doc-test-runnable-build-message index message))]
            [(Ran output)
              (doc-test-runnable-output-record!
                (& path)
                source-line
                index
                (& expectation)
                target
                (& output))
              (if (doc-test-runnable-output-matches?
                (owned_view.compiler-owned-shared-view expectation)
                target
                output)
                (No)
                (Some
                  (doc-test-runnable-mismatch-message
                    index
                    expectation
                    target
                    output)))]
            [(SpawnFailed error)
              (Some
                (doc-test-runnable-exec-message
                  index
                  (process.error-message error)))])])]
    (build_run_core.source-tool-clean-temp-files files true)
    (match message
      [(No) (No)]
      [(Some text) (Some (Failure path source-line index text))])))

(define (doc-test-run-runnable-example-with-roots
  [path : String]
  [example : DocTestExample]
  [stdlib-roots : doc_svec.Vec]
  [execution : (& DocTestExecution)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestMaybeFailure
  (let
    [index : i64
      (doc-test-example-index (owned_view.compiler-owned-shared-view example))]
    [source-line : i64
      (doc-test-example-source-line
        (owned_view.compiler-owned-shared-view example))]
    [target : be_state.CompilerBackendTarget
      (match execution
        [(Standalone) (build_run_core.source-tool-default-target)]
        [(Package package-run)
          (be_state.clone-compiler-backend-target (& package-run.target))])]
    (match (& example)
      [(Example _ _ _ code)
        (doc-test-virtual-source! (& path) source-line index code)])
    (let
      [failure : DocTestMaybeFailure
        (if (doc-test-runnable-target-supported? target)
          (match (build_run_core.source-tool-create-temp-dir "typelisp-doctest")
            [(Ok temp-dir)
              (doc-test-run-runnable-output
                (string.copy (& path))
                example
                stdlib-roots
                target
                temp-dir
                execution
                advisories-out)]
            [(Err message)
              (Some
                (Failure
                  (string.copy (& path))
                  source-line
                  index
                  (doc-test-runnable-build-message
                    index
                    (str_cat.str-cat
                      "doctest: failed to create temp dir: "
                      message))))])
          (Some
            (Failure
              (string.copy (& path))
              source-line
              index
              (doc-test-runnable-unsupported-message index target))))]
      (doc-test-publish-failure-result!
        (& path)
        source-line
        index
        "run"
        (& failure))
      failure)))

;; Check one extracted example through the virtual-source typechecker, comparing
;; the outcome against its expectation. Imports inside the example resolve
;; relative to a sibling of `path` (the doc'd source file), so examples may
;; import the doc'd file without colliding with the virtual source root.
(define (doc-test-example-virtual-path [path : String] [index : i64])
  (:cold) : String
  (str_cat.str-cat path ".doctest." (string.int->string index)))

(define (doc-test-event-record
  [kind : (& str)]
  [path : (& str)]
  [source-line : i64]
  [index : i64]) : events.EventRecord
  (let
    [out : events.EventRecord (events.begin-record kind)]
    (events.string-field (&mut out) "path" path)
    (events.int-field (&mut out) "source_line" source-line)
    (events.int-field (&mut out) "index" index)
    (when
      (>= index 0)
      (events.string-field
        (&mut out)
        "virtual_path"
        (& (doc-test-example-virtual-path (string.copy path) index))))
    out))

(define (doc-test-virtual-source!
  [path : (& str)]
  [source-line : i64]
  [index : i64]
  [code : (& str)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord
          (doc-test-event-record "doctest-source" path source-line index)]
        (events.string-field (&mut out) "text" code)
        (events.finish-record! out)))))

(define (doc-test-result!
  [path : (& str)]
  [source-line : i64]
  [index : i64]
  [expectation : (& str)]
  [passed? : bool]
  [message : (& str)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord
          (doc-test-event-record "doctest-result" path source-line index)]
        (events.string-field (&mut out) "expectation" expectation)
        (events.field (&mut out) "passed")
        (events.append
          (&mut out)
          (if passed?
            "true"
            "false"))
        (events.nullable-string-field (&mut out) "message" message)
        (events.finish-record! out)))))

(define (doc-test-publish-failure-result!
  [path : (& str)]
  [source-line : i64]
  [index : i64]
  [expectation : (& str)]
  [failure : (& DocTestMaybeFailure)]) : unit
  (when
    (events.enabled?)
    (match failure
      [(No) (doc-test-result! path source-line index expectation true "")]
      [(Some value)
        (match value
          [(Failure _ _ _ message)
            (doc-test-result! path source-line index expectation false message)])])))

(define (doc-example-diagnostic-sources
  [virtual-path : (& str)]
  [code : (& str)]) : cdiag.CompilerDiagnosticSources
  (let
    [sources : cdiag.CompilerDiagnosticSources
      (driver.compiler-driver-diagnostic-sources-new)]
    [_slot : i64
      (cdiag.compiler-diagnostic-sources-add!
        (&mut sources)
        (string.copy virtual-path)
        (cdiag.compiler-diagnostic-source-index (string.copy code)))]
    sources))

(define (doc-test-emit-source-advisories!
  [virtual-path : (& str)]
  [code : (& str)]
  [advisories : (& cdiag.CompilerAdvisoryList)]) : unit
  (when
    (and
      (events.enabled?)
      (> (cdiag.compiler-advisory-list-count advisories) 0))
    (with-scratch
      (let
        [sources : cdiag.CompilerDiagnosticSources
          (doc-example-diagnostic-sources virtual-path code)]
        (driver.compiler-driver-emit-advisories-from! (&mut sources) advisories)))))

(define (doc-example-emit-diagnostic!
  [virtual-path : (& str)]
  [code : (& str)]
  [diag : (& cdiag.CompilerDiagnostic)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [sources : cdiag.CompilerDiagnosticSources
          (doc-example-diagnostic-sources virtual-path code)]
        (driver.compiler-driver-emit-diagnostic-from! (&mut sources) diag "")))))

(define (doc-test-emit-check-diagnostics!
  [path : (& str)]
  [index : i64]
  [code : (& str)]
  [diagnostics : (& cdiag.CompilerDiagnosticList)]
  [advisories : (& cdiag.CompilerAdvisoryList)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [virtual-path : String
          (doc-test-example-virtual-path (string.copy path) index)]
        [sources : cdiag.CompilerDiagnosticSources
          (doc-example-diagnostic-sources (& virtual-path) code)]
        (driver.compiler-driver-emit-advisories-from! (&mut sources) advisories)
        (for [i
          (iterator.range 0 (cdiag.compiler-diagnostic-list-count diagnostics))]
          (driver.compiler-driver-emit-diagnostic-from!
            (&mut sources)
            (cdiag.compiler-diagnostic-list-ref diagnostics i)
            ""))))))

(define (doc-test-handle-check-result!
  [path : String]
  [source-line : i64]
  [index : i64]
  [expect-error : bool]
  [code : (& str)]
  [checked : compiler_check_core.ResultCompilerCheck]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestMaybeFailure
  (doc-test-virtual-source! (& path) source-line index code)
  (let
    [failure : DocTestMaybeFailure
      (match checked
        [(Ok _ advisories)
          (if (events.machine?)
            (doc-test-emit-source-advisories!
              (& (doc-test-example-virtual-path (string.copy (& path)) index))
              code
              (& advisories))
            (doc-test-append-advisories! advisories-out (& advisories)))
          (if expect-error
            (Some
              (Failure
                (string.copy (& path))
                source-line
                index
                (doc-test-unexpected-pass-message index)))
            (No))]
        [(Err diag advisories)
          (if (events.machine?)
            (doc-test-emit-check-diagnostics!
              (& path)
              index
              code
              (deref diag)
              (& advisories))
            (doc-test-append-advisories! advisories-out (& advisories)))
          (if expect-error
            (No)
            (Some
              (Failure
                (string.copy (& path))
                source-line
                index
                (doc-test-unexpected-error-message
                  index
                  (cdiag.compiler-diagnostic-list-first (deref diag))))))])]
    (doc-test-publish-failure-result!
      (& path)
      source-line
      index
      (if expect-error
        "error"
        "check")
      (& failure))
    failure))

(define (doc-test-typecheck-example-with-roots-and-cfg
  [path : String]
  [example : DocTestExample]
  [stdlib-roots : doc_svec.Vec]
  [cfg-snapshot : cfg_core.CompilerCfgSnapshot]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestMaybeFailure
  (let
    ;; Each check-only example is its own program. The check resets its pools
    ;; but not the interner, so reset that to the session floor first, as lint
    ;; does per file: otherwise an example inherits what the previous one
    ;; interned and generated, and after one instantiated
    ;; `(vector.vector i64)` the next one's `push!` lost `push-ref!` (#8580).
    ;; The session's program cache survives, so examples still share loaded
    ;; dependencies. Runnable examples get the full driver reset instead.
    [_reset : unit (compiler_check_core.compiler-check-reset-interns!)]
    ;; Cfg keys are interned names, and the reset retires every name above the
    ;; floor, so the cfgs travel as a snapshot of name strings and are interned
    ;; again here, after the reset (#8663).
    [cfgs : sym_i64_env.SymI64Env
      (cfg_core.compiler-cfg-snapshot-to-env (& cfg-snapshot))]
    [index : i64
      (doc-test-example-index (owned_view.compiler-owned-shared-view example))]
    [source-line : i64
      (doc-test-example-source-line
        (owned_view.compiler-owned-shared-view example))]
    [expectation : DocTestExpectation
      (doc-test-example-expectation
        (owned_view.compiler-owned-shared-view example))]
    [expect-error : bool (doc-test-expectation-error? expectation)]
    [code : String (doc-test-example-code example)]
    (doc-test-handle-check-result!
      path
      source-line
      index
      expect-error
      (& code)
      (compiler_check_core.compiler-check-source-with-roots-and-cfg
        (doc-test-example-virtual-path
          (owned_view.compiler-owned-shared-view path)
          index)
        (string.copy (& code))
        stdlib-roots
        cfgs)
      advisories-out)))

(define (doc-test-typecheck-example-with-roots
  [path : String]
  [example : DocTestExample]
  [stdlib-roots : doc_svec.Vec]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestMaybeFailure
  (doc-test-typecheck-example-with-roots-and-cfg
    path
    example
    stdlib-roots
    (cfg_core.compiler-cfg-snapshot-from-env
      (compiler_check_core.compiler-check-language-cfgs))
    advisories-out))

(define (doc-test-typecheck-package-example-with-roots-and-cfg
  [path : String]
  [example : DocTestExample]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [config : (& compiler_check_core.CompilerCheckPackageConfig)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestMaybeFailure
  (compiler_check_core.compiler-check-reset-interns!)
  (let
    [index : i64
      (doc-test-example-index (owned_view.compiler-owned-shared-view example))]
    [source-line : i64
      (doc-test-example-source-line
        (owned_view.compiler-owned-shared-view example))]
    [expectation : DocTestExpectation
      (doc-test-example-expectation
        (owned_view.compiler-owned-shared-view example))]
    [expect-error : bool (doc-test-expectation-error? expectation)]
    [code : String (doc-test-example-code example)]
    (doc-test-handle-check-result!
      path
      source-line
      index
      expect-error
      (& code)
      (compiler_check_core.compiler-check-package-source-with-roots-and-cfg
        (doc-test-example-virtual-path
          (owned_view.compiler-owned-shared-view path)
          index)
        (string.copy (& code))
        stdlib-roots
        manifest-dir
        deps
        config)
      advisories-out)))

(define (doc-test-check-example-with-roots
  [path : String]
  [example : DocTestExample]
  [stdlib-roots : doc_svec.Vec]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestMaybeFailure
  (if (doc-test-expectation-run?
    (doc-test-example-expectation
      (owned_view.compiler-owned-shared-view example)))
    (doc-test-run-runnable-example-with-roots
      path
      example
      stdlib-roots
      (& (DocTestExecution.Standalone))
      advisories-out)
    (doc-test-typecheck-example-with-roots
      path
      example
      stdlib-roots
      advisories-out)))

(define (doc-test-run-examples-with-roots
  [path : String]
  [examples : doc_example_vec.Vec]
  [failures : doc_run_failure_vec.Vec]
  [stdlib-roots : doc_svec.Vec]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : doc_run_failure_vec.Vec
  (let
    [count : i64 (doc-test-example-list-count (& examples))]
    [out : doc_run_failure_vec.Vec failures]
    (for [index (iterator.range 0 count)]
      (let
        [example : DocTestExample
          (doc-test-example-list-ref (& examples) index)]
        (match (doc-test-check-example-with-roots
          (owned_view.compiler-owned-shared-view path)
          example
          (owned_view.compiler-owned-shared-view stdlib-roots)
          advisories-out)
          [(No) unit]
          [(Some failure) (doc_run_failure_vec.push-ref! (&mut out) failure)])))
    out))

(define (doc-test-typecheck-examples-with-roots-and-cfg
  [path : String]
  [examples : doc_example_vec.Vec]
  [failures : doc_run_failure_vec.Vec]
  [stdlib-roots : doc_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [advisories-out : (&mut advisories-out doc_svec.Vec)]) : doc_run_failure_vec.Vec
  (let
    ;; Taken before the first example's interner reset; see
    ;; doc-test-typecheck-example-with-roots-and-cfg.
    [cfg-snapshot : cfg_core.CompilerCfgSnapshot
      (cfg_core.compiler-cfg-snapshot-from-env cfgs)]
    [count : i64 (doc-test-example-list-count (& examples))]
    [out : doc_run_failure_vec.Vec failures]
    (for [index (iterator.range 0 count)]
      (let
        [example : DocTestExample
          (doc-test-example-list-ref (& examples) index)]
        (match (doc-test-typecheck-example-with-roots-and-cfg
          (owned_view.compiler-owned-shared-view path)
          example
          (owned_view.compiler-owned-shared-view stdlib-roots)
          (owned_view.compiler-owned-shared-view cfg-snapshot)
          advisories-out)
          [(No) unit]
          [(Some failure) (doc_run_failure_vec.push-ref! (&mut out) failure)])))
    out))

(define (doc-test-typecheck-package-examples-with-roots-and-cfg
  [path : String]
  [examples : doc_example_vec.Vec]
  [failures : doc_run_failure_vec.Vec]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [config : (& compiler_check_core.CompilerCheckPackageConfig)]
  [execution : (& DocTestExecution)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : doc_run_failure_vec.Vec
  (let
    [count : i64 (doc-test-example-list-count (& examples))]
    [out : doc_run_failure_vec.Vec failures]
    (for [index (iterator.range 0 count)]
      (let
        [example : DocTestExample
          (doc-test-example-list-ref (& examples) index)]
        (match (if (and
          (match execution
            [(Package _) true]
            [(Standalone) false])
          (match (& example)
            [(Example _ _ (Run _ _ _) _) true]
            [_ false]))
          (doc-test-run-runnable-example-with-roots
            (string.copy (& path))
            example
            (doc_svec.clone-vec (& stdlib-roots))
            execution
            advisories-out)
          (doc-test-typecheck-package-example-with-roots-and-cfg
            (owned_view.compiler-owned-shared-view path)
            example
            (owned_view.compiler-owned-shared-view stdlib-roots)
            (owned_view.compiler-owned-shared-view manifest-dir)
            (owned_view.compiler-owned-shared-view deps)
            config
            advisories-out))
          [(No) unit]
          [(Some failure) (doc_run_failure_vec.push-ref! (&mut out) failure)])))
    out))

;; A malformed/empty/unterminated fence is a runner failure too; it has no
;; example index, so it is recorded with index `-1`.
(define (doc-test-errors-to-failures-from
  [path : String]
  [errors : (& errors doc_error_vec.Vec)]
  [index : i64]
  [failures : doc_run_failure_vec.Vec]) : doc_run_failure_vec.Vec
  (if (>= index (doc-test-error-list-count errors))
    failures
    (let
      [err : DocTestError (doc-test-error-list-ref errors index)]
      (match err
        [(Error line message)
          (doc-test-result! (& path) line -1 "extract" false (& message))
          (doc-test-errors-to-failures-from
            (owned_view.compiler-owned-shared-view path)
            errors
            (+ index 1)
            (doc-test-run-failure-list-append
              failures
              (Failure path line -1 message)))]))))

(define (doc-test-errors-to-failures
  [path : String]
  [errors : doc_error_vec.Vec]
  [failures : doc_run_failure_vec.Vec]) : doc_run_failure_vec.Vec
  (doc-test-errors-to-failures-from path errors 0 failures))

(define (doc-test-run-source-with-roots
  [path : String]
  [source : String]
  [stdlib-roots : doc_svec.Vec])
  (:cold) : DocTestRunReport
  (match (doc-test-extract-source source)
    [(Extraction examples errors)
      (let
        [count : i64 (doc-test-example-list-count (& examples))]
        [advisories-out : doc_svec.Vec (doc_svec.new)]
        [failures : doc_run_failure_vec.Vec
          (doc-test-run-examples-with-roots
            (owned_view.compiler-owned-shared-view path)
            examples
            (doc-test-errors-to-failures
              path
              errors
              (doc-test-run-failure-list-empty))
            stdlib-roots
            (&mut advisories-out))]
        (Report count failures (doc-test-join-advisories (& advisories-out))))]))

(define (doc-test-typecheck-source-with-roots
  [path : String]
  [source : String]
  [stdlib-roots : doc_svec.Vec])
  (:cold) : DocTestRunReport
  (doc-test-typecheck-source-with-roots-and-cfg
    path
    source
    stdlib-roots
    (compiler_check_core.compiler-check-language-cfgs)))

(define (doc-test-typecheck-source-with-roots-and-cfg
  [path : String]
  [source : String]
  [stdlib-roots : doc_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]) : DocTestRunReport
  (doc-test-typecheck-extraction-with-roots-and-cfg
    path
    (doc-test-extract-source source)
    stdlib-roots
    cfgs))

(define (doc-test-typecheck-extraction-with-roots-and-cfg
  [path : String]
  [extraction : DocTestExtraction]
  [stdlib-roots : doc_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]) : DocTestRunReport
  (match extraction
    [(Extraction examples errors)
      (let
        [count : i64 (doc-test-example-list-count (& examples))]
        [advisories-out : doc_svec.Vec (doc_svec.new)]
        [failures : doc_run_failure_vec.Vec
          (doc-test-typecheck-examples-with-roots-and-cfg
            (owned_view.compiler-owned-shared-view path)
            examples
            (doc-test-errors-to-failures
              path
              errors
              (doc-test-run-failure-list-empty))
            stdlib-roots
            cfgs
            (&mut advisories-out))]
        (Report count failures (doc-test-join-advisories (& advisories-out))))]))

(define (doc-test-typecheck-package-extraction-with-roots-and-cfg
  [path : String]
  [extraction : DocTestExtraction]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [config : (& compiler_check_core.CompilerCheckPackageConfig)]
  [execution : (& DocTestExecution)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestRunReport
  (match extraction
    [(Extraction examples errors)
      (let
        [count : i64 (doc-test-example-list-count (& examples))]
        (Report
          count
          (doc-test-typecheck-package-examples-with-roots-and-cfg
            (owned_view.compiler-owned-shared-view path)
            examples
            (doc-test-errors-to-failures
              path
              errors
              (doc-test-run-failure-list-empty))
            stdlib-roots
            manifest-dir
            deps
            config
            execution
            advisories-out)
          ""))]))

(define (doc-test-typecheck-file-with-roots-and-cfg
  [path : String]
  [stdlib-roots : doc_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]) : DocTestRunReport
  ;; Preflight leaves unreadable-file diagnostics to the owning command.
  (match (io.try-read-file (& path))
    [(ErrIoBytes _) (Report 0 (doc-test-run-failure-list-empty) "")]
    [(OkIoBytes contents)
      (doc-test-typecheck-source-with-roots-and-cfg
        path
        (byte_buf.to-string contents)
        stdlib-roots
        cfgs)]))

(define (doc-test-path-under-root? [path : (& path str)] [root : (& root str)])
  (:cold) : bool
  (let
    [normalized-path : String (compiler_load.compiler-load-normalize-path path)]
    [normalized-root : String (compiler_load.compiler-load-normalize-path root)]
    (and
      (> (string.string-length normalized-root) 0)
      (if (string.eq normalized-root ".")
        (not (compiler_load.compiler-load-path-escapes? (& normalized-path)))
        (compiler_load.compiler-load-path-under-root?
          normalized-path
          normalized-root)))))

(define (doc-test-dep-list-path?
  [path : (& path str)]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDepList])
  (:cold) : bool
  (for [index
    (iterator.range 0 (compiler_load.compiler-pkg-dep-list-count deps))]
    (let
      [dep : compiler_load.CompilerPkgDep
        (compiler_load.compiler-pkg-dep-list-at deps index)]
      [dep-path : String dep.path]
      [dep-root : String
        (compiler_load.compiler-load-normalize-path
          (if (compiler_load.compiler-load-absolute-path? dep-path)
            (string.copy (& dep-path))
            (compiler_load.compiler-load-join-root-path
              (owned_view.compiler-owned-shared-view manifest-dir)
              (owned_view.compiler-owned-shared-view dep-path))))]
      (when
        (and
          (not
            (compiler_load.compiler-load-github-dependency-path? (& dep-path)))
          (doc-test-path-under-root? path dep-root))
        (return true))))
  false)

(define (doc-test-typecheck-package-path-list-with-roots-from
  [paths : ast.AstDeclPathList]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [config : (& compiler_check_core.CompilerCheckPackageConfig)]
  [last-path : String]
  [count : i64]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestRunReport
  (match (ast.ast-decl-path-list-step paths)
    [(Nil) (Report count (doc-test-run-failure-list-empty) "")]
    [(Cons path rest)
      (let
        [rest : ast.AstDeclPathList rest]
        [normalized : String (compiler_load.compiler-load-normalize-path path)]
        [rooted : String
          (if (or
            (compiler_load.compiler-load-absolute-path? path)
            (doc-test-path-under-root? normalized manifest-dir))
            (owned_view.compiler-owned-shared-view normalized)
            (compiler_load.compiler-load-normalize-path
              (compiler_load.compiler-load-join-root-path
                (owned_view.compiler-owned-shared-view manifest-dir)
                (owned_view.compiler-owned-shared-view normalized))))]
        [stdlib-path : String
          (if (compiler_load.compiler-load-stdlib-import? normalized)
            normalized
            (compiler_load.compiler-load-stdlib-owned-path-from-roots
              (owned_view.compiler-owned-shared-view rooted)
              (& stdlib-roots)))]
        [manifest-stdlib-root : String
          (compiler_load.compiler-load-normalize-path
            (compiler_load.compiler-load-join-root-path
              (owned_view.compiler-owned-shared-view manifest-dir)
              "stdlib"))]
        [manifest-root : String
          (compiler_load.compiler-load-normalize-path manifest-dir)]
        [manifest-local : bool
          (if (string.eq manifest-root ".")
            (and
              (not (compiler_load.compiler-load-absolute-path? rooted))
              (doc-test-path-under-root? rooted manifest-dir))
            (doc-test-path-under-root? rooted manifest-dir))]
        [package-local : bool
          (and
            (> (string.string-length path) 0)
            (not (compiler_load.compiler-load-stdlib-import? stdlib-path))
            (not (doc-test-path-under-root? rooted manifest-stdlib-root))
            (not
              (doc-test-dep-list-path?
                rooted
                (owned_view.compiler-owned-shared-view manifest-dir)
                (compiler_load.compiler-pkg-deps-list
                  (owned_view.compiler-owned-shared-view deps))))
            manifest-local)]
        (if (and package-local (not (string.eq rooted last-path)))
          (let
            [report : DocTestRunReport
              (doc-test-typecheck-package-file-text-with-roots
                (owned_view.compiler-owned-shared-view rooted)
                (owned_view.compiler-owned-shared-view stdlib-roots)
                (owned_view.compiler-owned-shared-view manifest-dir)
                (owned_view.compiler-owned-shared-view deps)
                config
                advisories-out)]
            (if (doc-test-run-report-ok? (& report))
              (doc-test-typecheck-package-path-list-with-roots-from
                rest
                stdlib-roots
                manifest-dir
                deps
                config
                rooted
                (+ count (doc-test-run-report-count report))
                advisories-out)
              (doc-test-run-report-add-prefix-count count report)))
          (doc-test-typecheck-package-path-list-with-roots-from
            rest
            stdlib-roots
            manifest-dir
            deps
            config
            last-path
            count
            advisories-out)))]))

(define (doc-test-typecheck-package-file-text-with-roots
  [path : String]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [config : (& compiler_check_core.CompilerCheckPackageConfig)]
  [advisories-out : (&mut advisories-out doc_svec.Vec)])
  (:cold) : DocTestRunReport
  (doc-test-typecheck-package-extraction-with-roots-and-cfg
    (owned_view.compiler-owned-shared-view path)
    (doc-test-extract-package-file-text path)
    stdlib-roots
    manifest-dir
    deps
    config
    (& (DocTestExecution.Standalone))
    advisories-out))

(define (doc-test-run-package-file-with-roots
  [path : String]
  [stdlib-roots : doc_svec.Vec]
  [execution : (& DocTestExecution)])
  (:cold) : DocTestRunReport
  (let
    [advisories : doc_svec.Vec (doc_svec.new)]
    [report : DocTestRunReport
      (match execution
        [(Package config)
          (doc-test-typecheck-package-extraction-with-roots-and-cfg
            (string.copy (& path))
            (doc-test-extract-package-file-text path)
            stdlib-roots
            (string.copy (& config.manifest-dir))
            (compiler_load.clone-compiler-pkg-deps (& config.deps))
            (& config.check-config)
            execution
            (&mut advisories))]
        [(Standalone) (io.panic "doctest: expected package execution")])]
    (doc-test-run-report-with-advisories
      report
      (doc-test-join-advisories (& advisories)))))

(define (doc-test-typecheck-package-paths-with-roots
  [paths : ast.AstDeclPathList]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps])
  (:cold) : DocTestRunReport
  (doc-test-typecheck-package-paths-with-roots-and-cfg
    paths
    stdlib-roots
    manifest-dir
    deps
    (&
      (compiler_check_core.compiler-check-package-config
        (compiler_check_core.compiler-check-language-cfgs)
        (compiler_check_core.compiler-check-language-cfgs)
        (doc_svec.new)))))

(define (doc-test-typecheck-package-paths-with-roots-and-cfg
  [paths : ast.AstDeclPathList]
  [stdlib-roots : doc_svec.Vec]
  [manifest-dir : String]
  [deps : compiler_load.CompilerPkgDeps]
  [config : (& compiler_check_core.CompilerCheckPackageConfig)])
  (:cold) : DocTestRunReport
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (let
        [scope : driver.CompilerDriverPackageRuntimeScope
          (unsafe
            ;; unsafe: keep example resets in a child session until release
            (driver.compiler-driver-package-runtime-scope-new home))]
        [report : DocTestRunReport
          (in-arena
            home
            (unsafe
              ;; unsafe: loader state stays in the child scope until release
              (let
                [advisories : doc_svec.Vec (doc_svec.new)]
                [checked : DocTestRunReport
                  (doc-test-typecheck-package-path-list-with-roots-from
                    paths
                    stdlib-roots
                    manifest-dir
                    deps
                    config
                    ""
                    0
                    (&mut advisories))]
                (driver.compiler-driver-package-runtime-capture-frontend!
                  (&mut scope))
                (doc-test-run-report-with-advisories
                  checked
                  (doc-test-join-advisories (& advisories))))))]
        (unsafe
          ;; unsafe: restore the enclosing load session before scratch ends
          (driver.compiler-driver-package-runtime-scope-release! scope))
        report))))

;; Exit status for a report: 0 when every example passed (or there were none),
;; 1 otherwise. Callers turn this directly into a process exit code.
;; The exit status of a doctest run that another command (check, compile, build,
;; run) performs on its inputs: captured advisories and a failing report are
;; printed to stderr.
(define (doc-test-report-status [report : DocTestRunReport]) : i64
  (let
    [advisories : String (doc-test-run-report-advisories (& report))]
    (when
      (> (string.string-length (& advisories)) 0)
      (build_run_core.source-tool-stderr-write advisories))
    (if (doc-test-run-report-ok? (& report))
      0
      (begin
        (build_run_core.source-tool-stderr-write
          (doc-test-run-report-render report))
        1))))

;; Typecheck the doctests of the source file at `path` for another command; an
;; unreadable file has none (the command reports it).
(define (doc-test-typecheck-file-status
  [path : String]
  [stdlib-roots : doc_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [names : (& names doc_svec.Vec)]) : i64
  (match (io.try-read-file (& path))
    [(ErrIoBytes _) 0]
    [(OkIoBytes contents)
      (match (doc-test-extract-source (byte_buf.to-string contents))
        [(Extraction examples errors)
          ;; A file without doctests has nothing to typecheck, so it does not
          ;; build the language cfgs (and their builtin-id table) either.
          (if (and
            (= (doc-test-example-list-count (& examples)) 0)
            (= (doc-test-error-list-count (& errors)) 0))
            0
            (doc-test-report-status
              (doc-test-typecheck-extraction-with-roots-and-cfg
                path
                (Extraction examples errors)
                stdlib-roots
                (driver.compiler-driver-target-cfgs
                  target
                  (target_cfg.compiler-target-user-cfgs names)))))])]))

(define (doc-test-run-report-status [report : DocTestRunReport])
  (:cold) : i64
  (if (doc-test-run-report-ok? report)
    0
    1))

;; Render every failure as `path:line: ...`, one per line, in extraction order.
(define (doc-test-run-failures-render-from
  [failures : doc_run_failure_vec.Vec]
  [index : i64])
  (:cold) : String
  (if (>= index (doc-test-run-failure-list-count failures))
    ""
    (str_cat.str-cat
      (doc-test-run-failure-render
        (doc-test-run-failure-list-ref failures index))
      "\n"
      (doc-test-run-failures-render-from failures (+ index 1)))))

(define (doc-test-run-failures-render [failures : doc_run_failure_vec.Vec])
  (:cold) : String
  (doc-test-run-failures-render-from failures 0))

;; Human-readable report text. Success renders the
;; `Doc tests passed: N example(s)` line; failure renders the
;; `doc tests failed: M failure(s) across N example(s)` summary followed by each
;; rendered failure.
(define (doc-test-run-report-render [report : DocTestRunReport])
  (:cold) : String
  (match report
    [(Report count failures _)
      (if (= (doc-test-run-failure-list-count failures) 0)
        (str_cat.str-cat
          "Doc tests passed: "
          (string.int->string count)
          " example(s)")
        (str_cat.str-cat
          (str_cat.str-cat
            "doc tests failed: "
            (string.int->string (doc-test-run-failure-list-count failures))
            " failure(s) across "
            (string.int->string count)
            " example(s)\n")
          (doc-test-run-failures-render failures)))]))