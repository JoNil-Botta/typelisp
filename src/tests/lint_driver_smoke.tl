;; lint_driver_smoke.tl - Runnable smoke for lint_driver_core.tl: drives
;; the full load -> lint -> render path on an embedded source and returns 42.
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as lint_svec)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_load as load)
(import compiler_parse_core as parse_core)
(import lint_driver_core as lint_driver)
(import lint_manual_result)
(import lint_match_coverage)
(import lint_reborrow)
(import compiler_check_core as check)
(import lint_driver_core_tests as driver_tests)
(import lint_core)
(import lint_fix_plan_core as planner)
(import compiler_diagnostic as diag)

(define (lint-driver-smoke-write-text [path : String] [contents : String]) : unit
  (io.write-file path (byte_buf.str-as-bytes (& contents))))

(define (lint-driver-smoke-bare-self-named-import-macro-unused-test) : i64
  (let
    [findings : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots
        "lint_driver_smoke_test.tl"
        "(import pkg.vector)
(vector i64)"
        (lint_svec.new))]
    (if (driver_tests.selfhost-lint-unused-import-finding-ok? findings)
      42
      39)))

(define (lint-driver-smoke-clean-unused-variable-source) : String
  "(defstruct Pair
  (x i64)
  (y i64))
(defstruct TaggedPair
  (:lifetimes owner)
  (x i64))
(define (id [comptime T : type] [value : T]) : T
  value)
(define (dot-clean) : i64
  (let
    [p : Pair (Pair 1 2)]
    p.x))
(define (tagged [owner : (& owner i64)]) : (TaggedPair owner)
  (TaggedPair 1))
(defmacro (empty [T : type (:kind c-function)]) : Expr
  `(cast 0 : ,T))
(defmacro (pointer [T : type]) : Expr
  `(cast 0 : (CFunc nullable (-> ,T ,T))))
(defmacro (null-value [T : type (:kind c-function)]) : Expr
  `(ptr-null : ,T))
(defmacro (type-value [T : type]) : Expr
  `(type (CFunc nullable (-> T T))))
(defmacro (array-value [T : type]) : Expr
  `(make-array ,T 1))
(defmacro (dynamic-value [T : type]) : Expr
  `(__tl_make-array ,T 1))
(defmacro (pointer-cast [T : type]) : Expr
  `(ptr-cast (ptr-null : (Ptr i64)) : (Ptr ,T)))
(defmacro (pointer-address [T : type]) : Expr
  `(int->ptr 0 : (Ptr ,T)))
(defmacro (typed [T : type]) : Expr
  `(ann 0 : ,T))
(defmacro (converted [T : type]) : Expr
  `(cast 0 : ,T))
(defmacro (local [T : type]) : Expr
  `(let [value : ,T 0] value))
(defmacro (function [T : type]) : Expr
  `(lambda ([value : ,T]) : ,T value))
(define (main [_unused-param : i64] [used-param : i64]) : i64
  (let
    [_unused-local : i64 0]
    [used-local : i64 used-param]
    used-local))")

(define (lint-driver-smoke-unsafe-builtin-source [name : String]) : String
  (str_cat.str-cat "(define (main) : i64
  (unsafe (" name " 0)))"))

(define (lint-driver-smoke-program-unsafe-source [name : String]) : String
  (str_cat.str-cat "(define (main) : (Ptr (Ptr u8))
  (unsafe (" name ")))"))

(define (lint-driver-smoke-source-has-unused-unsafe-candidate?
  [path : String]
  [source : String]) : bool
  (match (parse_core.parse-ast-source-diagnostic path (& source))
    [(Ok program)
      (lint_core.lint-program-has-unused-unsafe-candidate? (& program))]
    [(Err _) true]))

(define (lint-driver-smoke-unsafe-surface-safe-source) : String
  "(import dep)
(define (main) : i64
  (unsafe (dep.safe 42)))")

(define (lint-driver-smoke-unsafe-surface-type-error-source) : String
  "(defmacro (identity [value : Expr]) : Expr value)
(define (main) : i64
  (unsafe (identity missing-value)))")

(define (lint-driver-smoke-name-case-source) : String
  "(define badGlobal : i64 1)
(defstruct bad-type (field i64))
(defenum bad_enum (Value))
(define (BadFunction [BadParam : i64] [_BadUnused : i64]) : i64
  (let
    [BadLocal : i64 BadParam]
    ((lambda ([BadLambda : i64]) : i64 BadLambda) BadLocal)))
(defmacro (BadMacro [BadMacroParam : Expr] [T : type]) : Expr BadMacroParam)
(defdispatch BadDispatch
  (scalar BadFunction)
  (avx2 BadFunction)
  (avx512 BadFunction))
(unsafe (define (BadUnsafe) : i64 0))
(define bad-comptime : i64 1)")

(define (lint-driver-smoke-source-finding-count-with-deprecated-string-concat
  [source : String]) : i64
  (lint_core.lint-findings-count
    (driver_tests.selfhost-lint-source-with-roots-and-options
      "lint_driver_smoke_test.tl"
      source
      (lint_svec.new)
      true)))

(define (lint-driver-smoke-source-findings-with-redundant-function-name
  [source : String]) : lint_core.LintFindings
  (driver_tests.selfhost-lint-source-with-roots-and-staged-options
    "lint_driver_smoke_test.tl"
    source
    (lint_svec.new)
    false
    true
    false))

(define (lint-driver-smoke-source-findings-with-prefer-dotted-field-compat
  [source : String]) : lint_core.LintFindings
  (driver_tests.selfhost-lint-source-with-roots-and-staged-options
    "lint_driver_smoke_test.tl"
    source
    (lint_svec.new)
    false
    false
    true))

(define (lint-driver-smoke-source-findings-with-name-case [source : String]) : lint_core.LintFindings
  (driver_tests.selfhost-lint-source-with-roots-and-all-options
    "lint_driver_smoke_test.tl"
    source
    (lint_svec.new)
    false
    false
    false
    false
    true))

(define (lint-driver-smoke-name-case-rule-count
  [findings : (& lint_core.LintFindings)]) : i64
  (+
    (driver_tests.selfhost-lint-findings-rule-count
      findings
      (lint_core.lint-rule-global-name-case-id))
    (+
      (driver_tests.selfhost-lint-findings-rule-count
        findings
        (lint_core.lint-rule-function-name-case-id))
      (+
        (driver_tests.selfhost-lint-findings-rule-count
          findings
          (lint_core.lint-rule-local-name-case-id))
        (driver_tests.selfhost-lint-findings-rule-count
          findings
          (lint_core.lint-rule-type-name-case-id))))))

(define (lint-driver-smoke-name-case-spans-positive-from
  [findings : (& lint_core.LintFindings)]) : bool
  (for [index (iterator.range 0 findings.len)]
    (let
      [finding : lint_core.LintFinding
        (lint_core.lint-findings-ref findings index)]
      [rule : String finding.rule-id]
      [is-name-case : bool
        (or
          (string.eq rule (lint_core.lint-rule-global-name-case-id))
          (string.eq rule (lint_core.lint-rule-function-name-case-id))
          (string.eq rule (lint_core.lint-rule-local-name-case-id))
          (string.eq rule (lint_core.lint-rule-type-name-case-id)))]
      [span : ast.AstSourceSpan finding.span]
      (unless
        (if is-name-case
          (and
            (> (ast.ast-source-span-start-line span) 0)
            (> (ast.ast-source-span-start-col span) 0))
          true)
        (return false))
      unit))
  true)

(define (lint-driver-smoke-name-case-spans-positive?
  [findings : (& lint_core.LintFindings)]) : bool
  (lint-driver-smoke-name-case-spans-positive-from findings))

(define (lint-driver-smoke-name-case-rule-at-line?
  [findings : (& lint_core.LintFindings)]
  [rule-id : String]
  [line : i64]) : bool
  (for [index (iterator.range 0 findings.len)]
    (let
      [finding : lint_core.LintFinding
        (lint_core.lint-findings-ref findings index)]
      (when
        (string.eq finding.rule-id rule-id)
        (return (= (ast.ast-source-span-start-line finding.span) line)))))
  false)

(define (lint-driver-smoke-source-rule-count-with-redundant-function-name
  [source : String]
  [rule : String]) : i64
  (let
    [arg
      (lint-driver-smoke-source-findings-with-redundant-function-name source)]
    (driver_tests.selfhost-lint-findings-rule-count arg rule)))

(define (lint-driver-smoke-finding-at
  [findings : (& lint_core.LintFindings)]
  [index : i64]) : lint_core.LintMaybeFinding
  (if (and (>= index 0) (< index findings.len))
    (Some (lint_core.lint-findings-ref findings index))
    (No)))

(define (lint-driver-smoke-string-concat-finding-ok?
  [findings : (& lint_core.LintFindings)]
  [index : i64]
  [depth : i64]) : bool
  (match (lint-driver-smoke-finding-at findings index)
    [(Some finding)
      (let
        [fspan : ast.AstSourceSpan finding.span]
        (and
          (= finding.depth depth)
          (> (ast.ast-source-span-start-line fspan) 0)
          (string.eq
            finding.rule-id
            (lint_core.lint-rule-deprecated-string-concat-id))))]
    [(No) false]))

(define (lint-driver-smoke-finding-rule-ok?
  [findings : (& lint_core.LintFindings)]
  [index : i64]
  [rule-id : String]) : bool
  (match (lint-driver-smoke-finding-at findings index)
    [(Some finding)
      (let
        [fspan : ast.AstSourceSpan finding.span]
        (and
          (> (ast.ast-source-span-start-line fspan) 0)
          (string.eq finding.rule-id rule-id)))]
    [(No) false]))

(define (lint-driver-smoke-finding-rule-line-ok?
  [findings : (& lint_core.LintFindings)]
  [index : i64]
  [rule-id : String]
  [line : i64]) : bool
  (match (lint-driver-smoke-finding-at findings index)
    [(Some finding)
      (let
        [fspan : ast.AstSourceSpan finding.span]
        (and
          (= (ast.ast-source-span-start-line fspan) line)
          (string.eq finding.rule-id rule-id)))]
    [(No) false]))

(define (lint-driver-smoke-redundant-begin-findings
  [source : String]
  [enabled : bool]) : lint_core.LintFindings
  (driver_tests.selfhost-lint-source-with-roots-and-all-options
    "lint_driver_smoke_test.tl"
    source
    (lint_svec.new)
    false
    false
    enabled
    false
    false))

(define (lint-driver-smoke-redundant-begin-count
  [source : String]
  [enabled : bool]) : i64
  (let
    [findings : lint_core.LintFindings
      (lint-driver-smoke-redundant-begin-findings source enabled)]
    (driver_tests.selfhost-lint-findings-rule-count
      (& findings)
      (lint_core.lint-rule-redundant-begin-id))))

(define (lint-driver-smoke-redundant-begin-source) : String
  "(define (main) : i64
  (let
    [x : i64 0]
    (begin
      (set! x 1)
      (match x
        [1
          (begin
            (set! x 2)
            x)]
        [_ x]))))")

;; The staged rule reports a written begin in a body position only behind
;; --redundant-begin, and honours `lint-allow`.
(define (lint-driver-smoke-redundant-begin-self-test) : i64
  (let
    [reported : lint_core.LintFindings
      (lint-driver-smoke-redundant-begin-findings
        (lint-driver-smoke-redundant-begin-source)
        true)]
    (cond
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            (& reported)
            (lint_core.lint-rule-redundant-begin-id))
          2)
        200]
      [(not
          (or
            (lint-driver-smoke-finding-rule-line-ok?
              (& reported)
              0
              (lint_core.lint-rule-redundant-begin-id)
              4)
            (lint-driver-smoke-finding-rule-line-ok?
              (& reported)
              1
              (lint_core.lint-rule-redundant-begin-id)
              4)))
        201]
      [(!=
          (lint-driver-smoke-redundant-begin-count
            (lint-driver-smoke-redundant-begin-source)
            false)
          0)
        202]
      [(!=
          (lint-driver-smoke-redundant-begin-count
            "(define (main) : i64
  (let
    [x : i64 0]
    ;; lint-allow: redundant-begin
    (begin
      (set! x 1)
      x)))"
            true)
          0)
        203]
      [else 42])))

(define (lint-driver-smoke-deprecated-string-concat-self-test) : i64
  (let
    [string-concat-reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_smoke_test.tl"
        "(define (main) : i64
  (string.string-length (string.append \"a\" \"b\")))"
        (lint_svec.new)
        true)]
    [loop-string-concat-reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_smoke_test.tl"
        "(define (main) : i64
  (let
    [i : i64 0]
    [out : String \"\"]
    (begin
      (while (< i 3)
        (begin
          (set! out (string.append out \"x\"))
          (set! i (+ i 1))))
      (string.string-length out))))"
        (lint_svec.new)
        true)]
    [nested-string-concat-reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_smoke_test.tl"
        "(define (main) : i64
  (string.string-length (string.append \"a\" (string.append \"b\" \"c\"))))"
        (lint_svec.new)
        true)]
    (cond
      [(!= string-concat-reported.len 1) 20]
      [(not
          (lint-driver-smoke-string-concat-finding-ok?
            string-concat-reported
            0
            0))
        21]
      [(!= loop-string-concat-reported.len 1) 22]
      [(not
          (lint-driver-smoke-string-concat-finding-ok?
            loop-string-concat-reported
            0
            2))
        23]
      [(!= nested-string-concat-reported.len 2) 24]
      [(not
          (lint-driver-smoke-string-concat-finding-ok?
            nested-string-concat-reported
            1
            1))
        25]
      [(!=
          (lint-driver-smoke-source-finding-count-with-deprecated-string-concat
            "(define (main) : i64
  ;; lint-allow: deprecated-string-concat
  (string.string-length (string.append \"a\" \"b\")))")
          0)
        26]
      [else 42])))

(define (lint-driver-smoke-no-effect-self-test) : i64
  (let
    [reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_no_effect.tl"
        "(define (main) : i64
  (let
    [x : i64 1]
    (begin
      1
      x
      (+ x 2)
      (cast x : i64)
      x)))"
        (lint_svec.new)
        true)]
    [clean : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_no_effect_clean.tl"
        "(define (touch [x : i64]) : i64 x)
(define (main) : i64
  (let
    [x : i64 0]
    (begin
      (touch x)
      (set! x 1)
      x)))"
        (lint_svec.new)
        true)]
    [suppressed : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_no_effect_suppressed.tl"
        "(define (main) : i64
  (begin
    ;; lint-allow: no-effect
    1
    42))"
        (lint_svec.new)
        true)]
    (cond
      [(!= reported.len 4) 30]
      [(not
          (lint-driver-smoke-finding-rule-ok?
            reported
            0
            (lint_core.lint-rule-no-effect-id)))
        31]
      [(!= (lint_core.lint-findings-count clean) 0) 32]
      [(!= (lint_core.lint-findings-count suppressed) 0) 33]
      [else 42])))

(define (lint-driver-smoke-unreachable-self-test) : i64
  (let
    [reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unreachable.tl"
        "(define (cleanup [_x : i64]) : unit unit)
(define (main [arena : i64]) : i64
  (begin
    (begin
      (return 1)
      (set! arena 2))
    (unsafe
      (io.panic \"stop\")
      (set! arena 3))
    (with-arena r
      (io.error \"stop\")
      (set! arena 4))
    (in-arena arena
      (return 2)
      (set! arena 5))
    (with ([handle 1 cleanup])
      (return 3)
      (set! arena 6))
    arena))"
        (lint_svec.new)
        true)]
    [clean : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unreachable_clean.tl"
        "(define (main [ok : bool]) : i64
  (begin
    (if ok (return 1) (return 2))
    3))"
        (lint_svec.new)
        true)]
    [suppressed : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unreachable_suppressed.tl"
        "(define (main) : i64
  (begin
    (return 1)
    ;; lint-allow: unreachable-code
    2))"
        (lint_svec.new)
        true)]
    (cond
      [(!= reported.len 7) 40]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            reported
            (lint_core.lint-rule-unreachable-code-id))
          5)
        41]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            reported
            (lint_core.lint-rule-redundant-divergence-padding-id))
          2)
        43]
      [(!= (lint_core.lint-findings-count clean) 0) 44]
      [(!= (lint_core.lint-findings-count suppressed) 0) 45]
      [else 42])))

(define (lint-driver-smoke-divergence-padding-self-test) : i64
  (let
    [reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_divergence_padding.tl"
        "(define (main [flag : bool]) : i64
  (begin
    (begin
      (io.panic \"stop\")
      ;; lint-allow: unreachable-code
      0)
    (unsafe
      (io.error \"stop\")
      ;; lint-allow: unreachable-code
      1)
    (with-arena scratch
      (io.panic \"stop\")
      ;; lint-allow: unreachable-code
      2)
    (if flag
      (begin
        (io.panic \"stop\")
        ;; lint-allow: unreachable-code
        3)
      4)))"
        (lint_svec.new)
        true)]
    [clean : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_divergence_padding_clean.tl"
        "(define (main [flag : bool]) : i64
  (if flag
    (io.panic \"stop\")
    4))"
        (lint_svec.new)
        true)]
    (cond
      [(!= reported.len 4) 46]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            reported
            (lint_core.lint-rule-redundant-divergence-padding-id))
          4)
        47]
      [(not
          (lint-driver-smoke-finding-rule-line-ok?
            reported
            0
            (lint_core.lint-rule-redundant-divergence-padding-id)
            4))
        48]
      [(!= (lint_core.lint-findings-count clean) 0) 49]
      [else 42])))

(define (lint-driver-smoke-unused-variable-self-test) : i64
  (let
    [reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unused_variable.tl"
        "(defmacro (emit [quoted-only : Expr] [used-macro : Expr]) : Expr
  `(quoted-only ,used-macro))
(defmacro (unused-type [T : type]) : Expr
  `(cast 0 : i64))
(defmacro (delayed-type [T : type]) : Expr
  ``(cast 0 : ,T))
(define (lambda-case) : i64
  (let
    [f (lambda ([x : i64] [unused-lambda : i64]) : i64 x)]
    (f 1 2)))
(define (main [unused-param : i64] [used-param : i64]) : i64
  (let
    [used-local : i64 used-param]
    [unused-local : i64 9]
    used-local))"
        (lint_svec.new)
        false)]
    [clean : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unused_variable_clean.tl"
        (lint-driver-smoke-clean-unused-variable-source)
        (lint_svec.new)
        false)]
    [shadow : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unused_variable_shadow.tl"
        "(define (main [x : i64]) : i64
  (let
    [x : i64 2]
    x))"
        (lint_svec.new)
        false)]
    [suppressed : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unused_variable_suppressed.tl"
        "(define (main
  ;; lint-allow: unused-variable
  [x : i64]
  [y : i64]) : i64
  y)"
        (lint_svec.new)
        false)]
    [prefix : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unused_variable_prefix.tl"
        "(define (prefix-long [buf : i64]) : i64
  buf)
(define (prefix [buf : i64]) : i64
  0)"
        (lint_svec.new)
        false)]
    [status : i64
      (match (parse_core.parse-ast-source-diagnostic
        "lint_driver_unused_variable_clean.tl"
        (& (lint-driver-smoke-clean-unused-variable-source)))
        [(Ok _) 42]
        [(Err _) 49])]
    (if (!= reported.len 6)
      (set! status 50)
      unit)
    (if (and
      (= status 42)
      (not
        (lint-driver-smoke-finding-rule-ok?
          reported
          0
          (lint_core.lint-rule-unused-variable-id))))
      (set! status 51)
      unit)
    (if (and (= status 42) (!= (lint_core.lint-findings-count clean) 0))
      (set! status 52)
      unit)
    (if (and (= status 42) (!= shadow.len 1))
      (set! status 53)
      unit)
    (if (and
      (= status 42)
      (not
        (lint-driver-smoke-finding-rule-ok?
          shadow
          0
          (lint_core.lint-rule-unused-variable-id))))
      (set! status 54)
      unit)
    (if (and (= status 42) (!= (lint_core.lint-findings-count suppressed) 0))
      (set! status 55)
      unit)
    (if (and (= status 42) (!= prefix.len 1))
      (set! status 56)
      unit)
    (if (and
      (= status 42)
      (not
        (lint-driver-smoke-finding-rule-line-ok?
          prefix
          0
          (lint_core.lint-rule-unused-variable-id)
          3)))
      (set! status 57)
      unit)
    status))

(define (lint-driver-smoke-unused-unsafe-self-test) : i64
  (let
    [reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unused_unsafe.tl"
        "(define (main) : i64
  (unsafe (+ 1 2)))"
        (lint_svec.new)
        false)]
    [required : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_required_unsafe.tl"
        "(define (main [p : (Ptr i64)]) : i64
  (unsafe (ptr-read p)))"
        (lint_svec.new)
        false)]
    [safe-call : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unused_unsafe_call.tl"
        "(define (safe-helper) : i64
  7)
(define (main) : i64
  (unsafe (cast (safe-helper) : i64)))"
        (lint_svec.new)
        false)]
    [required-call : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_required_unsafe_call.tl"
        "(unsafe (define (danger [value : i64]) : i64
  value))
(define (main) : i64
  (unsafe (danger 9)))"
        (lint_svec.new)
        false)]
    [nested : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_nested_unsafe.tl"
        "(define (main [p : (Ptr i64)]) : i64
  (unsafe
    (unsafe (ptr-read p))))"
        (lint_svec.new)
        false)]
    [suppressed : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_suppressed_unused_unsafe.tl"
        "(define (main) : i64
  ;; lint-allow: unused-unsafe
  (unsafe (+ 1 2)))"
        (lint_svec.new)
        false)]
    [parameter-shadow : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unsafe_parameter_shadow.tl"
        "(define (main [atomic-load : (-> i64 i64)]) : i64
  (unsafe (atomic-load 1)))"
        (lint_svec.new)
        false)]
    [local-shadow : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unsafe_local_shadow.tl"
        "(define (identity [value : i64]) : i64 value)
(define (main) : i64
  ((lambda ([atomic-add! : (-> i64 i64)]) : i64
    (unsafe (atomic-add! 1)))
    identity))"
        (lint_svec.new)
        false)]
    [let-shadow : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unsafe_let_shadow.tl"
        "(define (identity [value : i64]) : i64 value)
(define (main) : i64
  (let
    [atomic-store! : (-> i64 i64) identity]
    (unsafe (atomic-store! 1))))"
        (lint_svec.new)
        false)]
    [top-level-shadow : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unsafe_top_level_shadow.tl"
        "(define (volatile-load [value : i64]) : i64 value)
(define (main) : i64
  (unsafe (volatile-load 1)))"
        (lint_svec.new)
        false)]
    [tls-shadow : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_unsafe_tls_shadow.tl"
        "(define (tls-current-arena-set! [value : i64]) : i64 value)
(define (main) : i64
  (unsafe (tls-current-arena-set! 1)))"
        (lint_svec.new)
        false)]
    ;; Only types tell a raw-pointer `deref`, which needs unsafe, from a Box
    ;; or reference one, which does not.
    [raw-field : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_raw_field_unsafe.tl"
        "(defstruct Point (x i64) (y i64))
(define (main [p : (MutPtr Point)]) : i64
  (begin
    (unsafe (set! (deref p).x 1))
    (unsafe (deref p).y)))"
        (lint_svec.new)
        false)]
    [box-field : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_box_field_unsafe.tl"
        "(defstruct Point (x i64) (y i64))
(define (main [b : (Box Point)]) : i64
  (unsafe (deref b).y))"
        (lint_svec.new)
        false)]
    (cond
      [(!= reported.len 1) 60]
      [(not
          (lint-driver-smoke-finding-rule-line-ok?
            reported
            0
            (lint_core.lint-rule-unused-unsafe-id)
            2))
        61]
      [(!= (lint_core.lint-findings-count required) 0) 62]
      [(!= safe-call.len 1) 63]
      [(not
          (lint-driver-smoke-finding-rule-line-ok?
            safe-call
            0
            (lint_core.lint-rule-unused-unsafe-id)
            4))
        64]
      [(!= (lint_core.lint-findings-count required-call) 0) 65]
      [(!= nested.len 1) 66]
      [(not
          (lint-driver-smoke-finding-rule-line-ok?
            nested
            0
            (lint_core.lint-rule-unused-unsafe-id)
            2))
        67]
      [(!= (lint_core.lint-findings-count suppressed) 0) 68]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_atomic_load.tl"
          (lint-driver-smoke-unsafe-builtin-source "atomic-load"))
        160]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_atomic_store.tl"
          (lint-driver-smoke-unsafe-builtin-source "atomic-store!"))
        161]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_atomic_add.tl"
          (lint-driver-smoke-unsafe-builtin-source "atomic-add!"))
        162]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_atomic_fetch_add.tl"
          (lint-driver-smoke-unsafe-builtin-source "atomic-fetch-add!"))
        163]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_atomic_cas.tl"
          (lint-driver-smoke-unsafe-builtin-source "atomic-cas!"))
        164]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_volatile_load.tl"
          (lint-driver-smoke-unsafe-builtin-source "volatile-load"))
        165]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_volatile_store.tl"
          (lint-driver-smoke-unsafe-builtin-source "volatile-store!"))
        166]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_tls_set.tl"
          (lint-driver-smoke-unsafe-builtin-source "tls-current-arena-set!"))
        167]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_program_argv.tl"
          (lint-driver-smoke-program-unsafe-source "program-argv"))
        168]
      [(lint-driver-smoke-source-has-unused-unsafe-candidate?
          "lint_driver_program_envp.tl"
          (lint-driver-smoke-program-unsafe-source "program-envp"))
        169]
      [(not
          (lint-driver-smoke-source-has-unused-unsafe-candidate?
            "lint_driver_program_argc.tl"
            "(define (main) : i64
  (unsafe (program-argc)))"))
        170]
      [(not
          (lint-driver-smoke-source-has-unused-unsafe-candidate?
            "lint_driver_tls_current.tl"
            "(define (main) : i64
  (unsafe (tls-current-arena)))"))
        171]
      [(!= (lint_core.lint-findings-count parameter-shadow) 1) 172]
      [(!= (lint_core.lint-findings-count local-shadow) 1) 173]
      [(!= (lint_core.lint-findings-count let-shadow) 1) 174]
      [(!= (lint_core.lint-findings-count top-level-shadow) 1) 175]
      [(!= (lint_core.lint-findings-count tls-shadow) 1) 176]
      [(!= (lint_core.lint-findings-count raw-field) 0) 180]
      [(not
          (lint-driver-smoke-finding-rule-line-ok?
            box-field
            0
            (lint_core.lint-rule-unused-unsafe-id)
            3))
        181]
      [(not
          (lint-driver-smoke-source-has-unused-unsafe-candidate?
            "lint_driver_unsafe_resource_snapshot.tl"
            "(define (main) : i64
  (unsafe
    (with ([atomic-load
      (let [clobber : i64 0] 0)
      (atomic-load 1)])
      0)))"))
        178]
      [(not
          (lint-driver-smoke-source-has-unused-unsafe-candidate?
            "lint_driver_unsafe_spmd_scan_snapshot.tl"
            "(define (main) : i64
  (unsafe
    (spmd-scan sum
      ([atomic-load : i64 (let [clobber : i64 0] 0) 1]
       [prefix : i64 0])
      (atomic-load 1)
      prefix)))"))
        179]
      [else 42])))

(define (lint-driver-smoke-raw-arena-op-count [path : String] [source : String]) : i64
  (let
    [arg
      (driver_tests.selfhost-lint-source-with-roots path source (lint_svec.new))]
    (driver_tests.selfhost-lint-findings-rule-count
      arg
      (lint_core.lint-rule-raw-arena-op-id))))

(define (lint-driver-smoke-raw-arena-op-self-test) : i64
  (let
    [source : String
      "(define (exercise [handle : i64]) : unit
  (begin
    (arena.tl_arena_set handle)
    (arena.tl_arena_destroy handle)
    (arena.tl_region_reset handle)
    (tl_arena_set handle)
    (tl_arena_destroy handle)
    (tl_region_reset handle)
    (arena.set! handle)
    (arena.destroy handle)
    (arena.rewind handle)))"]
    [ordinary-count : i64
      (lint-driver-smoke-raw-arena-op-count
        "src/new_module.tl"
        (string.copy source))]
    [absolute-allowlisted-count : i64
      (lint-driver-smoke-raw-arena-op-count
        "C:\\checkout\\src\\compiler_ast_types.tl"
        (string.copy source))]
    [similar-path-count : i64
      (lint-driver-smoke-raw-arena-op-count
        "src/not_compiler_ast_types.tl"
        source)]
    [text-count : i64
      (lint-driver-smoke-raw-arena-op-count
        "src/emitter_text.tl"
        "(define emitted : String
  \"(arena.tl_arena_set x) tl_arena_destroy arena.rewind\")")]
    [suppressed-count : i64
      (lint-driver-smoke-raw-arena-op-count
        "src/new_suppressed_module.tl"
        "(define (exercise [handle : i64]) : unit
  ;; lint-allow: raw-arena-op
  (arena.tl_arena_set handle))")]
    (cond
      [(!= ordinary-count 9) 180]
      [(!= absolute-allowlisted-count 0) 181]
      [(!= similar-path-count 9) 182]
      [(!= text-count 0) 183]
      [(!= suppressed-count 0) 184]
      [(not
          (string.eq
            (lint_core.lint-rule-message (lint_core.lint-rule-raw-arena-op-id))
            (lint_core.lint-rule-raw-arena-op-message)))
        185]
      [(string.eq
          (lint_core.lint-rule-suggestion (lint_core.lint-rule-raw-arena-op-id))
          "")
        186]
      [else 42])))

(define (lint-driver-smoke-unsafe-surface-paths) : lint_svec.Vec
  (let
    [paths : lint_svec.Vec (lint_svec.new)]
    (lint_svec.push-ref!
      (&mut paths)
      "target/lint_unsafe_surface/required_a.tl")
    (lint_svec.push-ref!
      (&mut paths)
      "target/lint_unsafe_surface/required_b.tl")
    paths))

(define (lint-driver-smoke-unsafe-surface-error-paths) : lint_svec.Vec
  (let
    [paths : lint_svec.Vec (lint_svec.new)]
    (lint_svec.push-ref!
      (&mut paths)
      "target/lint_unsafe_surface/type_error.tl")
    (lint_svec.push-ref!
      (&mut paths)
      "target/lint_unsafe_surface/required_a.tl")
    paths))

(define (lint-driver-smoke-unsafe-surface-macro-paths) : lint_svec.Vec
  (let
    [paths : lint_svec.Vec (lint_svec.new)]
    (lint_svec.push-ref! (&mut paths) "target/lint_unsafe_surface/macro.tl")
    paths))

(define (lint-driver-smoke-unsafe-surface-request-count
  [source : String]
  [stdlib-roots : lint_svec.Vec]) : i64
  (with-arena
    request
    (let
      [findings : lint_core.LintFindings
        (unsafe
          ;; unsafe: resets the global lint caches; they keep no allocation of this arena
          (driver_tests.selfhost-lint-source-with-roots-and-options
            "target/lint_unsafe_surface/direct_safe.tl"
            source
            stdlib-roots
            false))]
      findings.len)))

(define (lint-driver-smoke-unsafe-surface-self-test) : i64
  (load.compiler-load-test-mkdir "target/lint_unsafe_surface")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/dep.tl"
    "(module dep)
(unsafe
  (define (danger [value : i64]) : i64 value))
(define (safe [value : i64]) : i64 value)")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/legacy_dep.tl"
    "(unsafe
  (define (legacy-danger [value : i64]) : i64 value))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/required_a.tl"
    "(import dep)
(define (main) : i64
  (unsafe (dep.danger 42)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/required_b.tl"
    "(import dep as d)
(define (main) : i64
  (unsafe (d.danger 42)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/safe.tl"
    (lint-driver-smoke-unsafe-surface-safe-source))
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/shadow.tl"
    "(import dep)
(defstruct Holder
  (danger i64))
(define (read [dep : Holder]) : i64
  (unsafe dep.danger))
(define (main) : i64
  (read (Holder 42)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/macro.tl"
    "(defmacro (identity [value : Expr]) : Expr value)
(define (main) : i64
  (unsafe (identity 42)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/local_value.tl"
    "(define (main [value : i64]) : i64
  (unsafe (+ value 1)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/callable_value.tl"
    "(define (main) : i64
  (let
    [callable (lambda ([value : i64]) : i64 value)]
    (unsafe (callable 42))))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/legacy.tl"
    "(import legacy_dep)
(define (main) : i64
  (unsafe (legacy_dep.legacy-danger 42)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/type_error.tl"
    (lint-driver-smoke-unsafe-surface-type-error-source))
  ;; Only types tell a raw-pointer field `deref`, which needs unsafe, from a
  ;; Box or reference one, so the surface classifier defers it.
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/raw_field.tl"
    "(defstruct Point (x i64) (y i64))
(define (main [p : (MutPtr Point)]) : i64
  (begin
    (unsafe (set! (deref p).x 1))
    (unsafe (deref p).y)))")
  (let
    [_reset-direct : unit
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [direct-count : i64
      (lint-driver-smoke-unsafe-surface-request-count
        (lint-driver-smoke-unsafe-surface-safe-source)
        (lint_svec.new))]
    [direct-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [second-direct-count : i64
      (lint-driver-smoke-unsafe-surface-request-count
        (lint-driver-smoke-unsafe-surface-safe-source)
        (lint_svec.new))]
    [second-direct-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_reset-safe : unit (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [safe-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/safe.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [safe-parses : i64
      (driver_tests.selfhost-lint-unsafe-surface-cache-parse-count)]
    [safe-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_reset-shadow : unit
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [_shadow-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/shadow.tl"
        (lint_svec.new)
        false
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [shadow-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_reset-macro : unit
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [macro-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/macro.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [macro-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_reset-local-value : unit
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [local-value-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/local_value.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [local-value-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_reset-callable-value : unit
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [_callable-value-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/callable_value.tl"
        (lint_svec.new)
        false
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [callable-value-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_reset-dotted : unit
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [_dotted-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/legacy.tl"
        (lint_svec.new)
        false
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [dotted-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_reset-raw-field : unit
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)]
    [raw-field-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/raw_field.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [raw-field-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [_direct-error-findings : lint_core.LintFindings
      (lint_driver.selfhost-lint-typed-findings-for-baseline
        (& "target/lint_unsafe_surface/direct_type_error.tl")
        (& (lint-driver-smoke-unsafe-surface-type-error-source))
        (check.CompilerCheckEntry.Text
          (string.copy (& (lint-driver-smoke-unsafe-surface-type-error-source))))
        (& (lint_svec.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        (lint_driver.selfhost-lint-language-cfgs
          (& (lint_driver.selfhost-lint-default-invocation true)))
        true
        false
        0
        false
        (lint_manual_result.manual-result-scan-disabled)
        (lint_match_coverage.coverage-scan-disabled)
        (lint_reborrow.reborrow-scan-disabled))]
    [direct-error : String
      (string.copy (& lint_driver.selfhost-lint-typed-error))]
    [_direct-parse-error-findings : lint_core.LintFindings
      (lint_driver.selfhost-lint-typed-findings-for-baseline
        (& "target/lint_unsafe_surface/direct_parse_error.tl")
        (& "(define (main) : i64
  (unsafe (+ 1 2))")
        (check.CompilerCheckEntry.Text
          "(define (main) : i64
  (unsafe (+ 1 2))")
        (& (lint_svec.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        (lint_driver.selfhost-lint-language-cfgs
          (& (lint_driver.selfhost-lint-default-invocation true)))
        true
        false
        0
        false
        (lint_manual_result.manual-result-scan-disabled)
        (lint_match_coverage.coverage-scan-disabled)
        (lint_reborrow.reborrow-scan-disabled))]
    [direct-parse-error : String
      (string.copy (& lint_driver.selfhost-lint-typed-error))]
    [file-error-status : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/type_error.tl"
        (lint_svec.new)
        false
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [batch-macro-status : i64
      (let
        [smoke-paths (lint-driver-smoke-unsafe-surface-macro-paths)]
        (lint_driver.selfhost-lint-files
          smoke-paths
          (lint_svec.new)
          true
          false
          0
          (& (lint_driver.selfhost-lint-default-invocation true))))]
    [package-macro-status : i64
      (let
        [smoke-paths (lint-driver-smoke-unsafe-surface-macro-paths)]
        (lint_driver.selfhost-lint-package-files
          smoke-paths
          (lint_svec.new)
          (& (lint_driver.SelfhostLintCheckContext.FileContext))
          (& (lint_svec.new))
          true
          (lint_driver.selfhost-lint-dead-decls-with-capacity 0)
          false
          0
          (& (lint_driver.selfhost-lint-default-invocation true))))]
    [batch-error-status : i64
      (let
        [smoke-paths (lint-driver-smoke-unsafe-surface-error-paths)]
        (lint_driver.selfhost-lint-files
          smoke-paths
          (lint_svec.new)
          false
          false
          0
          (& (lint_driver.selfhost-lint-default-invocation true))))]
    [package-error-status : i64
      (let
        [smoke-paths (lint-driver-smoke-unsafe-surface-error-paths)]
        (lint_driver.selfhost-lint-package-files
          smoke-paths
          (lint_svec.new)
          (& (lint_driver.SelfhostLintCheckContext.FileContext))
          (& (lint_svec.new))
          false
          (lint_driver.selfhost-lint-dead-decls-with-capacity 0)
          false
          0
          (& (lint_driver.selfhost-lint-default-invocation true))))]
    [batch-status : i64
      (let
        [smoke-paths (lint-driver-smoke-unsafe-surface-paths)]
        (lint_driver.selfhost-lint-files
          smoke-paths
          (lint_svec.new)
          false
          false
          0
          (& (lint_driver.selfhost-lint-default-invocation true))))]
    (cond
      [(!= direct-count 1) 115]
      [(!= direct-fallbacks 1) 116]
      [(!= second-direct-count 1) 117]
      [(!= second-direct-fallbacks 1) 118]
      [(!= safe-status 1) 100]
      [(!= safe-parses 1) 101]
      [(!= safe-fallbacks 1) 102]
      [(!= shadow-fallbacks 1) 103]
      [(!= macro-status 1) 178]
      [(!= macro-fallbacks 1) 104]
      [(!= dotted-fallbacks 0) 105]
      [(!= raw-field-status 0) 186]
      [(!= raw-field-fallbacks 1) 187]
      [(!= batch-status 0) 106]
      [(!= (driver_tests.selfhost-lint-unsafe-surface-cache-parse-count) 1) 107]
      [(!= (driver_tests.selfhost-lint-unsafe-surface-cache-hit-count) 1) 108]
      [(!= (driver_tests.selfhost-lint-unused-unsafe-fallback-count) 0) 109]
      [(!= (driver_tests.selfhost-lint-unused-unsafe-surface-required-total) 2)
        110]
      [(!=
          (driver_tests.selfhost-lint-unused-unsafe-surface-classified-total)
          2)
        114]
      [(!= local-value-status 1) 111]
      [(!= local-value-fallbacks 0) 112]
      [(!= callable-value-fallbacks 1) 113]
      [(not
          (and
            (string.contains
              (& direct-error)
              "target/lint_unsafe_surface/direct_type_error.tl")
            (string.contains (& direct-error) "typecheck:")))
        179]
      [(not
          (and
            (string.contains
              (& direct-parse-error)
              "target/lint_unsafe_surface/direct_parse_error.tl")
            (string.contains (& direct-parse-error) "reader:")))
        180]
      [(!= file-error-status 1) 181]
      [(!= batch-error-status 1) 182]
      [(!= package-error-status 1) 183]
      [(!= batch-macro-status 1) 184]
      [(!= package-macro-status 1) 185]
      [else 42])))

;; Raw arena and mark interop require unsafe through import aliases.
;; Same-spelled public constructors still trigger the unused-unsafe lint.
(define (lint-driver-smoke-arena-interop-effect-self-test) : i64
  (load.compiler-load-test-mkdir "target/lint_unsafe_surface")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/arena_effect.tl"
    "(import stdlib.arena as pool)
(define (main) : i64
  (let [value (unsafe (pool.from-raw-handle 0))] (pool.raw-handle value)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/arena_effect_again.tl"
    "(import stdlib.arena as other)
(define (main) : i64
  (let [value (unsafe (other.mark-from-raw-handle 0))] (other.mark-raw-handle value)))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/nominal_dep.tl"
    "(module nominal_dep)
(defstruct Arena (handle i64))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/arena_lookalike.tl"
    "(import nominal_dep as arena)
(define (main) : i64
  (let [value (unsafe (arena.Arena 42))] value.handle))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/arena_local.tl"
    "(module arena_local)
(defstruct Arena (handle i64))
(define (main) : i64
  (let [value (unsafe (Arena 42))] value.handle))")
  (lint-driver-smoke-write-text
    "target/lint_unsafe_surface/arena_moduleless.tl"
    "(defstruct Arena (handle i64))
(define (main) : i64
  (let [value (unsafe (Arena 42))] value.handle))")
  (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)
  (let
    [required : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/arena_effect.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [required-again : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/arena_effect_again.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [required-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [required-parses : i64
      (driver_tests.selfhost-lint-unsafe-surface-cache-parse-count)]
    [required-hits : i64
      (driver_tests.selfhost-lint-unsafe-surface-cache-hit-count)]
    [lookalike : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/arena_lookalike.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [local : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/arena_local.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [known-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    [moduleless : i64
      (lint_driver.selfhost-lint-run-file-in-scratch
        "target/lint_unsafe_surface/arena_moduleless.tl"
        (lint_svec.new)
        true
        (& (lint_driver.selfhost-lint-default-invocation true)))]
    [moduleless-fallbacks : i64
      (driver_tests.selfhost-lint-unused-unsafe-fallback-count)]
    (cond
      [(!= required 0) 186]
      [(!= required-again 0) 187]
      [(!= required-fallbacks 0) 188]
      [(!= required-parses 1) 189]
      [(!= required-hits 1) 190]
      [(!= lookalike 1) 191]
      [(!= local 1) 192]
      [(!= known-fallbacks 2) 193]
      [(!= moduleless 1) 194]
      [(!= moduleless-fallbacks 3) 195]
      [else 42])))

(define (lint-driver-smoke-copy-on-update-struct-self-test) : i64
  (let
    [rule : String (lint_core.lint-rule-copy-on-update-struct-id)]
    [reported : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-options
        "lint_driver_copy_on_update_struct.tl"
        "(defstruct Point
  (x i64)
  (y i64))
(define (main [p : Point] [y : i64]) : i64
  (begin
    (set! p (Point p.x y))
    p.y))"
        (lint_svec.new)
        false)]
    (cond
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            reported
            (string.copy (& rule)))
          1)
        81]
      [(not
          (lint-driver-smoke-finding-rule-line-ok?
            reported
            0
            (string.copy (& rule))
            6))
        82]
      [(!=
          (driver_tests.selfhost-lint-source-rule-count
            "(defstruct Point
  (x i64)
  (y i64))
(define (main [p : Point] [y : i64]) : i64
  (begin
    ;; lint-allow: copy-on-update-struct
    (set! p (Point p.x y))
    p.y))"
            (string.copy (& rule)))
          0)
        83]
      [(!=
          (driver_tests.selfhost-lint-source-rule-count
            "(defstruct Point
  (x i64)
  (y i64))
(define (main [p : Point] [x : i64] [y : i64]) : i64
  (begin
    (set! p (Point (+ p.x x) y))
    p.y))"
            (string.copy (& rule)))
          0)
        84]
      [(!=
          (driver_tests.selfhost-lint-source-rule-count
            "(defstruct Point
  (x i64)
  (y i64))
(define (main [p : Point] [q : Point] [y : i64]) : i64
  (begin
    (set! p (Point q.x y))
    p.y))"
            (string.copy (& rule)))
          0)
        85]
      [(!=
          (driver_tests.selfhost-lint-source-rule-count
            "(defenum State
  (A i64 i64)
  (B i64 i64))
(define (main [s : State] [x : i64]) : i64
  (begin
    (set! s (B x 2))
    x))"
            (string.copy (& rule)))
          0)
        86]
      [(not
          (string.eq
            (lint_core.lint-rule-message (string.copy (& rule)))
            (lint_core.lint-rule-copy-on-update-struct-message)))
        87]
      [(not
          (string.eq
            (lint_core.lint-rule-suggestion (string.copy (& rule)))
            (lint_core.lint-rule-copy-on-update-struct-suggestion)))
        88]
      [(!=
          (driver_tests.selfhost-lint-source-rule-count
            "(defstruct Point
  (x i64)
  (y i64))
(define (main [p : Point] [y : i64]) : i64
  (begin
    (set! p (Point p.x y))
    p.y))"
            rule)
          1)
        89]
      [else 42])))

(define (lint-driver-smoke-prefer-dotted-field-compat-self-test) : i64
  (let
    [source : String
      "(defstruct Point
  (x i64)
  (y i64))
(define (main [p : Point] [y : i64]) : i64
  (begin
    (set! p.x y)
    (__tl-project-field p x)))"]
    [ordinary : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots-and-staged-options
        "lint_driver_smoke_test.tl"
        (string.copy (& source))
        (lint_svec.new)
        false
        false
        false)]
    [compat : lint_core.LintFindings
      (lint-driver-smoke-source-findings-with-prefer-dotted-field-compat source)]
    (cond
      [(!= ordinary.len 0) 90]
      [(!= compat.len 0) 92]
      [(!=
          (lint_core.lint-findings-count ordinary)
          (lint_core.lint-findings-count compat))
        94]
      [else 42])))

(define (lint-driver-smoke-redundant-import-alias-self-test) : i64
  (let
    [rule : String (lint_core.lint-rule-redundant-import-alias-id)]
    (cond
      [(!=
          (driver_tests.selfhost-lint-source-rule-count
            (str_cat.str-cat
              "(import pkg.data "
              "as data)
(define (main) : i64 (data.value))")
            (string.copy (& rule)))
          1)
        69]
      [(!=
          (driver_tests.selfhost-lint-source-finding-count
            "(import pkg.data)
(define (main) : i64 (data.value))")
          0)
        71]
      [(!=
          (driver_tests.selfhost-lint-source-finding-count
            "(import pkg.data as d)
(define (main) : i64 (d.value))")
          0)
        72]
      [(!=
          (driver_tests.selfhost-lint-source-rule-count
            (str_cat.str-cat
              ";; lint-allow: redundant-import-alias
(import pkg.data "
              "as data)
(define (main) : i64 (data.value))")
            (string.copy (& rule)))
          0)
        73]
      [(not
          (string.eq
            (lint_core.lint-rule-message rule)
            (lint_core.lint-rule-redundant-import-alias-message)))
        74]
      [else 42])))

(define (lint-driver-smoke-redundant-function-name-self-test) : i64
  (let
    [rule : String (lint_core.lint-rule-redundant-function-name-id)]
    (cond
      [(!=
          (lint-driver-smoke-source-rule-count-with-redundant-function-name
            "(module sample.vector)
(define (vector-push [x : i64]) : i64 x)
(define (push [x : i64]) : i64 x)"
            (string.copy (& rule)))
          1)
        75]
      [(!=
          (lint-driver-smoke-source-rule-count-with-redundant-function-name
            "(module sample.vector)
(defmacro (build [module-name : Expr]) : Module
  `(begin
    (module ,module-name)
    (define (vector-push [x : i64]) : i64 x)))"
            (string.copy (& rule)))
          1)
        76]
      [(!=
          (lint_core.lint-findings-count
            (lint-driver-smoke-source-findings-with-redundant-function-name
              "(module sample.vector)
(define (push [x : i64]) : i64 x)
(defmacro (build [module-name : Expr]) : Module
  `(begin
    (module ,module-name)
    (define (push [x : i64]) : i64 x)))"))
          0)
        77]
      [(!=
          (lint-driver-smoke-source-rule-count-with-redundant-function-name
            "(module sample.vector)
;; lint-allow: redundant-function-name
(define (vector-push [x : i64]) : i64 x)"
            (string.copy (& rule)))
          0)
        78]
      [(not
          (string.eq
            (lint_core.lint-rule-message (string.copy (& rule)))
            (lint_core.lint-rule-redundant-function-name-message)))
        79]
      [(not
          (string.eq
            (lint_core.lint-rule-suggestion rule)
            (lint_core.lint-rule-redundant-function-name-suggestion)))
        80]
      [else 42])))

(define (lint-driver-smoke-name-case-self-test) : i64
  (let
    [findings : lint_core.LintFindings
      (lint-driver-smoke-source-findings-with-name-case
        (lint-driver-smoke-name-case-source))]
    [binder-findings : lint_core.LintFindings
      (lint-driver-smoke-source-findings-with-name-case
        "(defenum Choice (Some i64) (None))
(define (cleanup [value : i64]) : unit unit)
(define (binder-cases [n : i64]) : i64
  (begin
    (match (Some 1)
      [(Some BadPattern) BadPattern]
      [(Some Choice.None) 0]
      [None 0])
    (foreach ([BadIndex : i64 0 n]) unit)
    (spmd-reduce sum ([BadReduce : i64 0 n]) 0 BadReduce)
    (spmd-scan sum
      ([BadScanIndex : i64 0 n] [BadPrefix : i64 0])
      BadScanIndex
      BadPrefix)
    (with ([BadResource 1 cleanup]) BadResource)
    0))")]
    [module-findings : lint_core.LintFindings
      (lint-driver-smoke-source-findings-with-name-case
        "(module nested
  ;; (define badGlobal : i64 0)
  (define badGlobal : i64 1)
  (define (BadFunction [BadParam : i64] [unused-name : i64]) : i64
    BadParam))")]
    [default-findings : lint_core.LintFindings
      (driver_tests.selfhost-lint-source-with-roots
        "lint_driver_smoke_test.tl"
        (lint-driver-smoke-name-case-source)
        (lint_svec.new))]
    (cond
      [(not
          (and
            (lint_core.lint-name-case-kebab? "good-name")
            (lint_core.lint-name-case-kebab? "ready?")
            (lint_core.lint-name-case-kebab? "mutate!")
            (lint_core.lint-name-case-kebab? "int->string")
            (lint_core.lint-name-case-kebab? "sha-256")
            (lint_core.lint-name-case-kebab? "u16-7")
            (lint_core.lint-name-case-kebab? "+")
            (lint_core.lint-name-case-kebab? "name2")
            (not (lint_core.lint-name-case-kebab? "Bad"))
            (not (lint_core.lint-name-case-kebab? "bad_name"))
            (not (lint_core.lint-name-case-kebab? "-bad"))
            (not (lint_core.lint-name-case-kebab? "bad-"))
            (not (lint_core.lint-name-case-kebab? "bad--name"))
            (not (lint_core.lint-name-case-kebab? "bad->"))
            (not (lint_core.lint-name-case-kebab? "bad->->name"))
            (not (lint_core.lint-name-case-kebab? "2bad"))))
        81]
      [(not
          (and
            (lint_core.lint-name-case-local-kebab? "_unused")
            (lint_core.lint-name-case-local-kebab? "_")
            (not (lint_core.lint-name-case-local-kebab? "__unused"))
            (not (lint_core.lint-name-case-local-kebab? "_Bad"))))
        82]
      [(not
          (and
            (lint_core.lint-name-case-type-operand? "T")
            (lint_core.lint-name-case-type-operand? "value-type")
            (lint_core.lint-name-case-type-operand? "_T")
            (not (lint_core.lint-name-case-type-operand? "ValueType"))
            (not (lint_core.lint-name-case-type-operand? "__T"))))
        83]
      [(not
          (and
            (lint_core.lint-name-case-upper-camel? "ByteBuf")
            (lint_core.lint-name-case-upper-camel? "TlciHostABI")
            (lint_core.lint-name-case-upper-camel? "A2")
            (not (lint_core.lint-name-case-upper-camel? "byteBuf"))
            (not (lint_core.lint-name-case-upper-camel? "Bad-Type"))
            (not (lint_core.lint-name-case-upper-camel? "Bad_Type"))
            (not (lint_core.lint-name-case-upper-camel? "2Bad"))))
        84]
      [(not
          (and
            (string.eq
              (lint_core.lint-name-case-kebab-suggestion "BadFunction" false)
              "bad-function")
            (string.eq
              (lint_core.lint-name-case-kebab-suggestion "BadGlobal" false)
              "bad-global")
            (string.eq
              (lint_core.lint-name-case-upper-camel-suggestion "bad-type")
              "BadType")))
        85]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            findings
            (lint_core.lint-rule-global-name-case-id))
          1)
        86]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            findings
            (lint_core.lint-rule-function-name-case-id))
          4)
        87]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            findings
            (lint_core.lint-rule-type-name-case-id))
          2)
        88]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            findings
            (lint_core.lint-rule-local-name-case-id))
          5)
        89]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            binder-findings
            (lint_core.lint-rule-local-name-case-id))
          6)
        90]
      [(not
          (lint-driver-smoke-name-case-rule-at-line?
            (& binder-findings)
            (lint_core.lint-rule-local-name-case-id)
            6))
        191]
      [(not
          (and
            (lint-driver-smoke-name-case-spans-positive? findings)
            (lint-driver-smoke-name-case-spans-positive? binder-findings)))
        91]
      [(!=
          (lint-driver-smoke-name-case-rule-count
            (&
              (lint-driver-smoke-source-findings-with-name-case
                ";; lint-allow: global-name-case
(define BadGlobal : i64 1)
;; lint-allow: type-name-case
(defstruct bad-type (field i64))
;; lint-allow: function-name-case
(define (BadFunction) : i64 1)
(define (good-function
  ;; lint-allow: local-name-case
  [BadParam : i64]) : i64 BadParam)")))
          0)
        92]
      [(!=
          (lint-driver-smoke-name-case-rule-count
            (&
              (lint-driver-smoke-source-findings-with-name-case
                (str_cat.str-cat
                  "(defstruct GoodType (bad_Field i64))
(defenum GoodEnum (bad-variant))
(extern BadExtern : i64)
(import pkg.data as BadAlias)
("
                  "test BadTest unit)
(defmacro (builder [T : type]) : Module
  `(begin
    (module generated.Bad)
    (define BadGenerated : i64 1)))"))))
          0)
        93]
      [(!= (lint-driver-smoke-name-case-rule-count default-findings) 0) 94]
      [(not
          (and
            (not
              (string.eq
                (lint_core.lint-rule-message
                  (lint_core.lint-rule-global-name-case-id))
                ""))
            (not
              (string.eq
                (lint_core.lint-rule-suggestion
                  (lint_core.lint-rule-function-name-case-id))
                ""))
            (not
              (string.eq
                (lint_core.lint-rule-message
                  (lint_core.lint-rule-local-name-case-id))
                ""))
            (not
              (string.eq
                (lint_core.lint-rule-suggestion
                  (lint_core.lint-rule-type-name-case-id))
                ""))))
        95]
      [(!= (lint-driver-smoke-name-case-rule-count (& module-findings)) 3) 96]
      [(!=
          (driver_tests.selfhost-lint-findings-rule-count
            module-findings
            (lint_core.lint-rule-unused-variable-id))
          0)
        97]
      [(not
          (lint-driver-smoke-name-case-rule-at-line?
            module-findings
            (lint_core.lint-rule-global-name-case-id)
            3))
        98]
      [else 42])))

(define (lint-driver-smoke-intern-len-after-lint
  [path : (& str)]
  [source : (& str)]
  [roots : (& lint_svec.Vec)]
  [invocation : (& lint_driver.SelfhostLintInvocation)]) : i64
  (match (lint_driver.selfhost-lint-source-findings
    path
    (string.copy source)
    roots
    (& (lint_driver.SelfhostLintCheckContext.FileContext))
    (lint_driver.selfhost-lint-language-cfgs invocation)
    (& invocation.policy)
    0)
    [(Ok _) (ci.intern-pool-len)]
    [(Err _) -1]))

(define (lint-driver-smoke-check-counts [path : (& str)] [source : (& str)]) : i64
  (let
    [invocation : lint_driver.SelfhostLintInvocation
      (lint_driver.selfhost-lint-default-invocation true)]
    [parses : i64 lint_driver.selfhost-lint-parse-count]
    [checks : i64 lint_driver.selfhost-lint-check-count]
    [reparses : i64 lint_driver.selfhost-lint-check-reparse-count]
    [linted : bool
      (match (lint_driver.selfhost-lint-source-findings
        path
        (string.copy source)
        (& (lint_svec.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        (lint_driver.selfhost-lint-language-cfgs (& invocation))
        (& invocation.policy)
        0)
        [(Ok _) true]
        [(Err _) false])]
    (lint_driver.selfhost-lint-reset-file-state!)
    ;; parses, checks and reparses packed as decimal digits.
    (if linted
      (+
        (* 100 (- lint_driver.selfhost-lint-parse-count parses))
        (* 10 (- lint_driver.selfhost-lint-check-count checks))
        (- lint_driver.selfhost-lint-check-reparse-count reparses))
      -1)))

;; Each linted source is parsed once and checked from that parse: one
;; production check, plus one test-phase check when the source has inline
;; tests. The test-phase check parses the text itself under `cfg test`. A
;; source whose tests leave nothing outside the test phase (no `main`, one
;; dependency view) gets only the test-phase check, reparsed only when its
;; `test` cfg selection can change its parse.
(define (lint-driver-smoke-one-check-self-test) : i64
  (let
    [plain : i64
      (lint-driver-smoke-check-counts
        "target/lint_one_check/plain.tl"
        "(define (one) : i64 1)
(define (main) : i64
  (one))")]
    [inline-test : i64
      (lint-driver-smoke-check-counts
        "target/lint_one_check/inline_test.tl"
        "(define (one) : i64 1)\n(test one-is-one (one))")]
    [cfg-test : i64
      (lint-driver-smoke-check-counts
        "target/lint_one_check/cfg_test.tl"
        "(define (one) : i64 1)\n(cfg test (define (two) : i64 2))\n(test one-is-one (one))")]
    [main-and-test : i64
      (lint-driver-smoke-check-counts
        "target/lint_one_check/main_and_test.tl"
        "(define (one) : i64 1)\n(define (main) : i64 (one))\n(test one-is-one (one))")]
    [not-test : i64
      (lint-driver-smoke-check-counts
        "target/lint_one_check/not_test.tl"
        "(define (one) : i64 1)\n(cfg (not test) (define (two) : i64 2))\n(test one-is-one (one))")]
    (cond
      [(!= plain 110) 231]
      [(!= inline-test 110) 232]
      [(!= cfg-test 111) 233]
      [(!= main-and-test 121) 234]
      [(!= not-test 121) 235]
      [else 42])))

;; A source with inline tests is checked as `check` checks it: `main` in the
;; production check, the tests in the test-phase check. A discard both checks
;; see is reported once; one only the test phase sees is reported too.
(define (lint-driver-smoke-inline-test-must-use-self-test) : i64
  (let
    [invocation : lint_driver.SelfhostLintInvocation
      (lint_driver.selfhost-lint-default-invocation true)]
    [source : String
      "(defenum Outcome (:must-use) (Good) (Bad))
(define (make) : Outcome (Good))
(define (shared) : i64
  (make)
  1)
(cfg test
  (define (test-only) : i64
    (make)
    2))
(define (main) : i64
  (make)
  (shared))\n(test shared-is-callable unit)"]
    [count : i64
      (match (lint_driver.selfhost-lint-source-findings
        "target/lint_one_check/inline_test_must_use.tl"
        source
        (& (lint_svec.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        (lint_driver.selfhost-lint-language-cfgs (& invocation))
        (& invocation.policy)
        0)
        [(Ok findings)
          (driver_tests.selfhost-lint-findings-rule-count
            (& findings)
            (lint_core.lint-rule-unused-must-use-value-id))]
        [(Err _) -1])]
    (lint_driver.selfhost-lint-reset-file-state!)
    (if (= count 3)
      42
      (+ 240 count))))

;; Code `test` deselects is checked as production source even without `main`:
;; its must-use discard is reported (#10835 review).
(define (lint-driver-smoke-not-test-must-use-self-test) : i64
  (let
    [invocation : lint_driver.SelfhostLintInvocation
      (lint_driver.selfhost-lint-default-invocation true)]
    [source : String
      "(defenum Outcome (:must-use) (Good) (Bad))
(define (make) : Outcome (Good))
(cfg (not test)
  (define (prod) : i64
    (make)
    1))
(define (one) : i64 1)\n(test one-is-one (let [_one : i64 (one)] unit))"]
    [count : i64
      (match (lint_driver.selfhost-lint-source-findings
        "target/lint_one_check/not_test_must_use.tl"
        source
        (& (lint_svec.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        (lint_driver.selfhost-lint-language-cfgs (& invocation))
        (& invocation.policy)
        0)
        [(Ok findings)
          (driver_tests.selfhost-lint-findings-rule-count
            (& findings)
            (lint_core.lint-rule-unused-must-use-value-id))]
        [(Err _) -1])]
    (lint_driver.selfhost-lint-reset-file-state!)
    (if (= count 1)
      42
      (+ 250 count))))

(define (lint-driver-smoke-dedup-finding [line : i64]) : lint_core.LintFinding
  (lint_core.lint-finding-new
    "make"
    "unused must-use value"
    (lint_core.lint-rule-unused-must-use-value-id)
    0
    (ast.ast-source-span line 1 line 5)
    (lint_core.lint-fix-unproven)))

;; Test-phase findings drop only what the production check reported; a site
;; the test phase reports twice keeps both.
(define (lint-driver-smoke-append-new-self-test) : i64
  (let
    [first : lint_core.LintFindings
      (lint_core.lint-findings-add
        (lint-driver-smoke-dedup-finding 1)
        (lint_core.lint-findings-empty))]
    [second : lint_core.LintFindings
      (lint_core.lint-findings-add
        (lint-driver-smoke-dedup-finding 2)
        (lint_core.lint-findings-add
          (lint-driver-smoke-dedup-finding 2)
          (lint_core.lint-findings-add
            (lint-driver-smoke-dedup-finding 1)
            (lint_core.lint-findings-empty))))]
    [merged : lint_core.LintFindings
      (lint_driver.selfhost-lint-findings-append-new first second)]
    (if (= merged.len 3)
      42
      (+ 260 merged.len))))

(define (lint-driver-smoke-typed-intern-isolation-self-test) : i64
  (load.compiler-load-test-mkdir "target/lint_intern_isolation")
  (lint-driver-smoke-write-text
    "target/lint_intern_isolation/shared_dep.tl"
    "(define (dep-ok) : i64
  (let
    [iso-local-0 : i64 0]
    [iso-local-1 : i64 1]
    [iso-local-2 : i64 2]
    (+ iso-local-0 (+ iso-local-1 iso-local-2))))")
  (lint-driver-smoke-write-text
    "target/lint_intern_isolation/first.tl"
    "(import shared_dep)
(define (use-first) : i64
  (shared_dep.dep-ok))")
  (let
    [second-path : String "target/lint_intern_isolation/second.tl"]
    [second-src : String
      "(import shared_dep)
(define (use-second) : i64
  (shared_dep.dep-ok))"]
    [roots : lint_svec.Vec (lint_svec.new)]
    [invocation : lint_driver.SelfhostLintInvocation
      (lint_driver.selfhost-lint-default-invocation true)]
    (lint-driver-smoke-write-text
      (string.copy (& second-path))
      (string.copy (& second-src)))
    (lint_svec.push-ref! (&mut roots) "target/lint_intern_isolation")
    ;; Cold surface cache: `shared_dep.tl` is parsed during unsafe-surface prep
    ;; from inside the file's one parse/check session.
    (lint_driver.selfhost-lint-reset-file-state!)
    (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)
    (let
      [cold-len : i64
        (lint-driver-smoke-intern-len-after-lint
          (& second-path)
          (& second-src)
          (& roots)
          (& invocation))]
      ;; Warm surface cache via `first.tl`, reset per-file state (keeping batch
      ;; surface cache warm), then lint `second.tl`: surface cache must hit and
      ;; typed checking must still finish with the exact same intern pool count.
      (lint_driver.selfhost-lint-reset-file-state!)
      (lint_driver.selfhost-lint-unsafe-surface-cache-reset!)
      (let
        [first-count : i64
          (match (lint_driver.selfhost-lint-source-findings
            "target/lint_intern_isolation/first.tl"
            "(import shared_dep)
(define (use-first) : i64
  (shared_dep.dep-ok))"
            (& roots)
            (& (lint_driver.SelfhostLintCheckContext.FileContext))
            (lint_driver.selfhost-lint-language-cfgs (& invocation))
            (& invocation.policy)
            0)
            [(Ok findings) (lint_core.lint-findings-count findings)]
            [(Err _) -1])]
        [_reset-between : unit (lint_driver.selfhost-lint-reset-file-state!)]
        [hits-before : i64
          (driver_tests.selfhost-lint-unsafe-surface-cache-hit-count)]
        [warm-len : i64
          (lint-driver-smoke-intern-len-after-lint
            (& second-path)
            (& second-src)
            (& roots)
            (& invocation))]
        [hits-after : i64
          (driver_tests.selfhost-lint-unsafe-surface-cache-hit-count)]
        (lint_driver.selfhost-lint-reset-file-state!)
        (lint_driver.selfhost-lint-unsafe-surface-cache-release!)
        (cond
          [(!= first-count 0) 221]
          [(<= cold-len 0) 222]
          [(not (> hits-after hits-before)) 223]
          [(!= cold-len warm-len) 224]
          [else 42])))))

;; Staged boolean/if rules: one line per finding of either rule, as
;; `line:col rule message`, its edit (`fix` when machine-applicable, `suggest`
;; when maybe-incorrect) or withheld reason, and any secondary label.
(define (lint-driver-smoke-boolean-if-summary
  [findings : lint_core.LintFindings]) : String
  (let
    [out : String ""]
    (for [index (iterator.range 0 findings.len)]
      (let
        [finding : lint_core.LintFinding
          (lint_core.lint-findings-ref findings index)]
        (when
          (or
            (string.eq
              finding.rule-id
              (lint_core.lint-rule-noncanonical-boolean-expression-id))
            (string.eq
              finding.rule-id
              (lint_core.lint-rule-identical-if-branches-id)))
          (set!
            out
            (str_cat.str-cat
              out
              (string.int->string (ast.ast-source-span-start-line finding.span))
              ":"
              (string.int->string (ast.ast-source-span-start-col finding.span))
              " "
              finding.rule-id
              " "
              finding.message
              (match (& finding.fix)
                [(LintFixAvailable fix)
                  (let
                    [edit (array-ref fix.edits.slots 0)]
                    (str_cat.str-cat
                      (match (& fix.applicability)
                        [(CompilerDiagnosticMachineApplicable) " fix "]
                        [_ " suggest "])
                      (string.int->string edit.span.start-line)
                      ":"
                      (string.int->string edit.span.start-col)
                      "-"
                      (string.int->string edit.span.end-line)
                      ":"
                      (string.int->string edit.span.end-col)
                      "="
                      (string.copy (& edit.replacement))))]
                [(LintFixUnavailable reason _)
                  (str_cat.str-cat " nofix " (string.copy reason))])
              (lint-driver-smoke-labels-summary (& finding.secondary))
              "\n")))))
    out))

(define (lint-driver-smoke-labels-summary
  [labels : (& diag.CompilerDiagnosticLabelList)]) : String
  (let
    [out : String ""]
    (for [index (iterator.range 0 labels.len)]
      (let
        [label : diag.CompilerDiagnosticLabel
          (diag.compiler-diagnostic-label-list-get labels index)]
        (set!
          out
          (str_cat.str-cat
            out
            " label "
            (string.int->string label.span.start-line)
            ":"
            (string.int->string label.span.start-col)
            "-"
            (string.int->string label.span.end-line)
            ":"
            (string.int->string label.span.end-col)
            "="
            (match (& label.label)
              [(CompilerDiagnosticSomeString text) (string.copy text)]
              [(CompilerDiagnosticNoString) ""])))))
    out))

(define (lint-driver-smoke-boolean-if-source) : String
  "(defstruct Ops (not (-> bool bool)))
(defmacro (gen-if [c : Expr]) : Expr
  `(if ,c true false))
(defmacro (gen-not [a : Expr] [b : Expr]) : Expr
  `(not (= ,a ,b)))
(defmacro (quoted) : Expr
  '(if (not (!= 1 2)) false true))
(define (canonical [a : i64] [b : i64] [c : bool]) : bool
  (and (not (= a b)) (not (!= a b)) (if c true false) (if c false true)))
(define (nested [a : i64] [b : i64]) : bool
  (if (not (= a b)) true false))
(define (commented [a : i64] [b : i64]) : bool
  (not ; keep this comment
    (= a b)))
(define (local-head [not : (-> bool bool)] [a : i64]) : bool
  (not (= a 1)))
(define (negatives [ops : Ops] [a : i64] [b : i64] [c : bool]) : bool
  (and
    (not (< a b))
    (ops.not (= a b))
    (gen-if c)
    (gen-not a b)
    (and c true)
    (or c false)
    (cond
      [c true]
      [else false])
    (string.eq \"(not (= a b)) (if c true false)\" \"\")))
(define (same [c : bool] [x : i64]) : i64
  (if c
    (+ x 1)
    (+ x 1)))
(define (same-let [c : bool] [x : i64]) : i64
  (if (= x 0)
    (let [y : i64 x] (+ y 1))
    (let [y : i64 x] (+ y 1))))
(define (differ [c : bool] [x : i64] [y : i64]) : i64
  (+
    (if c 1 2)
    (if c x y)
    (if c (- x y) (- y x))
    (cond
      [c 1]
      [else 1])))
(define (guard [c : bool]) : unit
  (when c unit))
(define (cfg-branches [c : bool]) : i64
  (+
    (if c (cfg windows 1 2) 2)
    (if c 2 (cfg windows 1 2))))
(define (cfg-unit [c : bool]) : unit
  (if c (cfg test (guard c) unit) unit))
(define (effect [n : i64]) : i64
  (if (> (bump n) 0) 7 7))
(define (commented-if [c : bool]) : i64
  (if c 1 ; keep
    1))")

(define (lint-driver-smoke-boolean-if-expected) : (__tl_dyn-array String)
  (__tl_make-array
    "9:8 noncanonical-boolean-expression noncanonical boolean expression: replace with (!= a b) fix 9:8-9:21=(!= a b)\n"
    "9:22 noncanonical-boolean-expression noncanonical boolean expression: replace with (= a b) fix 9:22-9:36=(= a b)\n"
    "9:37 noncanonical-boolean-expression noncanonical boolean expression: replace with c fix 9:37-9:54=c\n"
    "9:55 noncanonical-boolean-expression noncanonical boolean expression: replace with (not c) fix 9:55-9:72=(not c)\n"
    "11:3 noncanonical-boolean-expression noncanonical boolean expression: replace with (not (= a b)) fix 11:3-11:32=(not (= a b))\n"
    "11:7 noncanonical-boolean-expression noncanonical boolean expression: replace with (!= a b) nofix overlaps-enclosing-fix\n"
    "13:3 noncanonical-boolean-expression noncanonical boolean expression: replace with (!= a b) nofix comment-in-replaced-region\n"
    "16:3 noncanonical-boolean-expression noncanonical boolean expression: replace with (!= a 1) fix 16:3-16:16=(!= a 1)\n"
    "30:3 identical-if-branches identical if branches: both branches are identical; the condition is still evaluated fix 30:3-32:13=(+ x 1) label 30:7-30:7=this condition is still evaluated even though both branches are the same\n"
    "34:3 identical-if-branches identical if branches: both branches are identical; the condition is still evaluated suggest 34:3-36:31=(begin (= x 0) (let [y : i64 x] (+ y 1))) label 34:7-34:13=this condition is still evaluated even though both branches are the same\n"
    "54:3 identical-if-branches identical if branches: both branches are identical; the condition is still evaluated suggest 54:3-54:26=(begin (> (bump n) 0) 7) label 54:7-54:20=this condition is still evaluated even though both branches are the same\n"
    "56:3 identical-if-branches identical if branches: both branches are identical; the condition is still evaluated nofix comment-in-replaced-region label 56:7-56:7=this condition is still evaluated even though both branches are the same\n"))

;; Every expected summary line occurs, and nothing else was reported.
(define (lint-driver-smoke-boolean-if-summary-ok? [summary : (& summary str)]) : bool
  (let
    [expected : (__tl_dyn-array String) (lint-driver-smoke-boolean-if-expected)]
    [total : i64 0]
    (for [index (iterator.range 0 (array-length expected))]
      (let
        [line (& (array-ref expected index))]
        (unless (string.contains summary line) (return false))
        (+= total (string.string-length line))))
    (= total (string.string-length summary))))

;; Plan every boolean/if edit of `source` that `policy` admits as one batch.
(define (lint-driver-smoke-boolean-fix-plan-with
  [source : String]
  [policy : planner.LintFixPolicy]) : planner.LintFixPlan
  (lint-driver-smoke-fix-plan
    (string.copy (& source))
    (driver_tests.selfhost-lint-source-with-roots
      "fix.tl"
      (string.copy (& source))
      (lint_svec.new))
    policy))

;; Plan the fixes of `findings` over `source` as `fix.tl` that `policy` admits.
(define (lint-driver-smoke-fix-plan
  [source : String]
  [findings : lint_core.LintFindings]
  [policy : planner.LintFixPolicy]) : planner.LintFixPlan
  (let
    [snap : planner.LintFixSnapshot (planner.snapshot "fix.tl" source 1 true)]
    [slots : (__tl_dyn-array planner.LintFixCandidate)
      (__tl_make-array planner.LintFixCandidate findings.len)]
    [count : i64 0]
    (for [index (iterator.range 0 findings.len)]
      (let
        [finding : lint_core.LintFinding
          (lint_core.lint-findings-ref (& findings) index)]
        (match finding.fix
          [(lint_core.LintFixAvailable fix)
            (set!
              (array-ref slots count)
              (planner.LintFixCandidate
                (str_cat.str-cat "boolean-" (string.int->string index))
                (diag.compiler-diagnostic-with-fix
                  (diag.compiler-diagnostic-from-ast-span
                    "fix.tl"
                    finding.span
                    finding.message)
                  (& fix))
                (planner.LintFixSourceIdentitySeq
                  (__tl_make-array
                    (planner.source-identity
                      (planner.clone-lint-fix-snapshot (& snap))))
                  1)))
            (+= count 1)]
          [_ unit])))
    (planner.plan
      (planner.LintFixSnapshotSeq (__tl_make-array snap) 1)
      (planner.LintFixCandidateSeq slots count)
      policy)))

(define (lint-driver-smoke-boolean-fix-plan [source : String]) : planner.LintFixPlan
  (lint-driver-smoke-boolean-fix-plan-with source (planner.machine-only)))

;; Apply one publishable batch and return the fixed source, or "" when the
;; batch is not publishable or plans no edit.
(define (lint-driver-smoke-boolean-fix-once [source : String]) : String
  (lint-driver-smoke-boolean-fix-once-with source (planner.machine-only)))

(define (lint-driver-smoke-boolean-fix-once-with
  [source : String]
  [policy : planner.LintFixPolicy]) : String
  (let
    [batch : planner.LintFixPlan
      (lint-driver-smoke-boolean-fix-plan-with source policy)]
    (if (and batch.publishable (> batch.edits.len 0))
      (let
        [applied : planner.LintFixSnapshotSeq (planner.apply batch)]
        (string.copy (& (array-ref applied.slots 0).source)))
      "")))

;; A nested shape withholds its inner edit, so the first batch publishes the
;; outer rewrite, the second the inner one, and a third run plans nothing.
(define (lint-driver-smoke-boolean-fix-round-trip-ok?) : bool
  (let
    [source : String
      "(define (nested [a : i64] [b : i64]) : bool
  (if (not (= a b)) true false))
"]
    [first : String (lint-driver-smoke-boolean-fix-once source)]
    [second : String
      (lint-driver-smoke-boolean-fix-once (string.copy (& first)))]
    [third : planner.LintFixPlan
      (lint-driver-smoke-boolean-fix-plan (string.copy (& second)))]
    (and
      (string.eq
        first
        "(define (nested [a : i64] [b : i64]) : bool
  (not (= a b)))
")
      (string.eq
        second
        "(define (nested [a : i64] [b : i64]) : bool
  (!= a b))
")
      third.publishable
      (= third.edits.len 0)
      (= third.outcomes.len 0))))

;; Char-literal operands that are delimiters scan through their closing quote,
;; so the rewrite keeps the whole literal.
(define (lint-driver-smoke-boolean-fix-char-literals-ok?) : bool
  (string.eq
    (lint-driver-smoke-boolean-fix-once
      "(define (open? [c : char]) : bool
  (not (= c '(')))
(define (close? [c : char]) : bool
  (not (= c ')')))
(define (space? [c : char]) : bool
  (not (= c ' ')))
(define (semi? [c : char]) : bool
  (not (= c ';')))
")
    "(define (open? [c : char]) : bool
  (!= c '('))
(define (close? [c : char]) : bool
  (!= c ')'))
(define (space? [c : char]) : bool
  (!= c ' '))
(define (semi? [c : char]) : bool
  (!= c ';'))
"))

;; An atomic identical-if condition is dropped by one machine-applicable
;; edit; the result formats unchanged and a second run plans nothing.
(define (lint-driver-smoke-identical-if-fix-round-trip-ok?) : bool
  (let
    [fixed : String
      (lint-driver-smoke-boolean-fix-once
        "(define (same [c : bool] [x : i64]) : i64
  (if c
    (+ x 1)
    (+ x 1)))
")]
    [again : planner.LintFixPlan
      (lint-driver-smoke-boolean-fix-plan (string.copy (& fixed)))]
    (and
      (string.eq fixed "(define (same [c : bool] [x : i64]) : i64
  (+ x 1))
")
      again.publishable
      (= again.edits.len 0)
      (= again.outcomes.len 0))))

;; An identical-if suggestion around machine-applicable edits covers nothing:
;; a machine-only run applies the inner edits, and a run admitting the
;; suggestion withholds it while they apply, then offers it alone.
(define (lint-driver-smoke-identical-if-overlap-ok?) : bool
  (let
    [source : String
      "(define (pick [a : i64] [b : i64]) : bool
  (if (f) (not (= a b)) (not (= a b))))
"]
    [inner : String
      "(define (pick [a : i64] [b : i64]) : bool
  (if (f) (!= a b) (!= a b)))
"]
    [admit : planner.LintFixPolicy (planner.LintFixPolicy true false false)]
    [admitted : planner.LintFixPlan
      (lint-driver-smoke-boolean-fix-plan-with (string.copy (& source)) admit)]
    [withheld : i64 0]
    (for [index (iterator.range 0 admitted.outcomes.len)]
      (match (array-ref admitted.outcomes.slots index).reason
        [(OverlapWithheld) (+= withheld 1)]
        [_ unit]))
    (and
      (string.eq
        (lint-driver-smoke-boolean-fix-once (string.copy (& source)))
        (string.copy (& inner)))
      admitted.publishable
      (= admitted.edits.len 2)
      (= withheld 1)
      (string.eq
        (lint-driver-smoke-boolean-fix-once-with (string.copy (& source)) admit)
        (string.copy (& inner)))
      (string.eq
        (lint-driver-smoke-boolean-fix-once-with inner admit)
        "(define (pick [a : i64] [b : i64]) : bool
  (begin (f) (!= a b)))
"))))

;; The source of the once-evaluation check below. Its fixed text, formatted,
;; is the definition of `lint-driver-smoke-identical-if-once`.
(define (lint-driver-smoke-identical-if-once-source) : String
  "(define (lint-driver-smoke-identical-if-once [n : (&mut i64)]) : i64
  (+ 0 (if (lint-driver-smoke-identical-if-bump! n) 7 7)))
")

(define (lint-driver-smoke-identical-if-bump! [n : (&mut i64)]) : bool
  (set! (deref n) (+ (deref n) 1))
  (> (deref n) 0))

(define (lint-driver-smoke-identical-if-once [n : (&mut i64)]) : i64
  (+
    0
    (begin
      (lint-driver-smoke-identical-if-bump! n)
      7)))

;; A mutating condition is never dropped: a machine-only run excludes the
;; `(begin c a)` suggestion, and once a human admits it, the rewritten
;; function evaluates the condition exactly once and keeps the branch value.
(define (lint-driver-smoke-identical-if-once-ok?) : bool
  (let
    [machine : planner.LintFixPlan
      (lint-driver-smoke-boolean-fix-plan
        (lint-driver-smoke-identical-if-once-source))]
    [suggested : String
      (lint-driver-smoke-boolean-fix-once-with
        (lint-driver-smoke-identical-if-once-source)
        (planner.LintFixPolicy true false false))]
    [count : i64 0]
    [value : i64 (lint-driver-smoke-identical-if-once (&mut count))]
    (and
      machine.publishable
      (= machine.edits.len 0)
      (= machine.outcomes.len 1)
      (match (& (array-ref machine.outcomes.slots 0).reason)
        [(ApplicabilityExcluded) true]
        [_ false])
      (string.eq
        suggested
        "(define (lint-driver-smoke-identical-if-once [n : (&mut i64)]) : i64
  (+ 0 (begin (lint-driver-smoke-identical-if-bump! n) 7)))
")
      (= count 1)
      (= value 7))))

;; The redundant-reborrow findings of `source` from the full checked lint
;; path.
(define (lint-driver-smoke-reborrow-findings [source : String]) : lint_core.LintFindings
  (let
    [invocation : lint_driver.SelfhostLintInvocation
      (lint_driver.selfhost-lint-default-invocation true)]
    [found : lint_core.LintFindings
      (match (lint_driver.selfhost-lint-source-findings
        "fix.tl"
        source
        (& (lint_svec.new))
        (& (lint_driver.SelfhostLintCheckContext.FileContext))
        (lint_driver.selfhost-lint-language-cfgs (& invocation))
        (& invocation.policy)
        0)
        [(Ok findings) findings]
        [(Err _) (lint_core.lint-findings-empty)])]
    [kept : lint_core.LintFindings (lint_core.lint-findings-empty)]
    (lint_driver.selfhost-lint-reset-file-state!)
    (for [index (iterator.range 0 found.len)]
      (let
        [finding : lint_core.LintFinding
          (lint_core.lint-findings-ref (& found) index)]
        (when
          (string.eq
            finding.rule-id
            (lint_core.lint-rule-redundant-reborrow-id))
          (set! kept (lint_core.lint-findings-add finding kept)))))
    kept))

(define (lint-driver-smoke-reborrow-checks? [source : String]) : bool
  (let
    [ok : bool
      (match (check.compiler-check-source "fix.tl" source)
        [(Ok _ _) true]
        [(Err _ _) false])]
    (lint_driver.selfhost-lint-reset-file-state!)
    ok))

(define (lint-driver-smoke-reborrow-summary [source : String]) : String
  (let
    [findings : lint_core.LintFindings
      (lint-driver-smoke-reborrow-findings source)]
    [out : String ""]
    (for [index (iterator.range 0 findings.len)]
      (let
        [finding : lint_core.LintFinding
          (lint_core.lint-findings-ref (& findings) index)]
        (set!
          out
          (str_cat.str-cat
            out
            (string.int->string (ast.ast-source-span-start-line finding.span))
            ":"
            (string.int->string (ast.ast-source-span-start-col finding.span))
            " "
            finding.message
            (match (& finding.fix)
              [(LintFixAvailable fix)
                (str_cat.str-cat
                  " fix="
                  (string.copy (& (array-ref fix.edits.slots 0).replacement)))]
              [(LintFixUnavailable reason _)
                (str_cat.str-cat " nofix " (string.copy reason))])
            "\n"))))
    out))

(define (lint-driver-smoke-reborrow-source) : String
  "(defstruct H (v i64))
(defstruct Holder
  (:lifetimes a)
  (r (&mut a i64)))
(define (get [h : (& H)]) : i64 h.v)
(define (use-h [_h : (& H)]) : unit unit)
(define (bump [x : (&mut i64)]) : unit (set! (deref x) (+ (deref x) 1)))
(define (peek [x : (& i64)]) : i64 (deref x))
(define (text [_s : (& str)]) : i64 0)
(define (total [xs : (& (Slice i64))]) : i64 (length xs))
(define (keep [_h : (Holder a)]) : unit unit)
(defmacro (get-of [h : Expr]) : Expr `(get ,h))
(define (shared [h : (& a H)] [c : bool]) : i64
  (let [y (& h)]
    (when c (use-h (& h)))
    (+ (get (& h)) (get y) (get-of (& h)))))
(define (mutable [r : (&mut a i64)] [g : (-> (&mut i64) unit)]) : i64
  (bump (&mut r))
  (g (&mut r))
  (keep (Holder (&mut r)))
  (let [t (tuple (&mut r) 1)]
    (set! (deref (tuple-ref t 0)) 2))
  (peek (& r)))
(define (values [h : H] [n : i64] [s : (& String)] [a : (& (Array i64 2))]) : i64
  (+ (get (& h)) (peek (& n)) (text (& s)) (total (& a))))
(define (targets [h : (& a H)]) : i64
  (cfg linux (get (& h)) (get (& h))))
;; (cfg linux) in a comment
(define (commented [h : (& H)]) : i64 (get (& h)))
(cfg linux (define (selected [h : (& H)]) : i64 (get (& h))))
")

;; `(& r)` and `(&mut r)` call arguments are reported only where `r` already
;; is a reference of the needed kind and a bare `r` is reborrowed: never for
;; a `let`, a builtin, a value, a `String` or array referent, a macro
;; template's call, or a top-level form that holds a `(cfg` form (a comment
;; that spells one does not count). The fix round-trips.
(define (lint-driver-smoke-reborrow-self-test) : i64
  (let
    [summary : String
      (lint-driver-smoke-reborrow-summary (lint-driver-smoke-reborrow-source))]
    [expected : String
      "15:20 redundant reborrow: `h` is already a `&` reference; pass it directly fix=h
16:13 redundant reborrow: `h` is already a `&` reference; pass it directly fix=h
18:9 redundant reborrow: `r` is already a `&mut` reference; pass it directly fix=r
19:6 redundant reborrow: `r` is already a `&mut` reference; pass it directly fix=r
20:17 redundant reborrow: `r` is already a `&mut` reference; pass it directly fix=r
23:9 redundant reborrow: `r` is already a `&mut` reference; pass it directly fix=r
29:44 redundant reborrow: `h` is already a `&` reference; pass it directly fix=h
"]
    [plan : planner.LintFixPlan
      (lint-driver-smoke-fix-plan
        (lint-driver-smoke-reborrow-source)
        (lint-driver-smoke-reborrow-findings
          (lint-driver-smoke-reborrow-source))
        (planner.machine-only))]
    [fixed : String
      (if (and plan.publishable (= plan.edits.len 7))
        (let
          [applied : planner.LintFixSnapshotSeq (planner.apply plan)]
          (string.copy (& (array-ref applied.slots 0).source)))
        "")]
    (cond
      [(not (string.eq (& summary) (& expected)))
        (io.print-error summary)
        240]
      [(string.eq (& fixed) "") 241]
      [(not
          (string.contains (& fixed) "    (+ (get h) (get y) (get-of (& h)))))"))
        242]
      ;; The fixed source checks and reports nothing more.
      [(not
          (string.eq
            (& (lint-driver-smoke-reborrow-summary (string.copy (& fixed))))
            ""))
        243]
      [(not (lint-driver-smoke-reborrow-checks? (string.copy (& fixed)))) 244]
      [(lint-driver-smoke-reborrow-checks?
          (str_cat.str-cat
            (string.copy (& fixed))
            "(define (bad) : i64 (get 1))\n"))
        245]
      [else 42])))

;; The default-on rules report exactly the core spellings, render the
;; replacement, and offer one edit only when no comment is replaced.
(define (lint-driver-smoke-boolean-if-self-test) : i64
  (let
    [default : String
      (lint-driver-smoke-boolean-if-summary
        (driver_tests.selfhost-lint-source-with-roots
          "lint_driver_smoke_test.tl"
          (lint-driver-smoke-boolean-if-source)
          (lint_svec.new)))]
    (cond
      [(not (lint-driver-smoke-boolean-if-summary-ok? (& default)))
        (io.print-error default)
        210]
      [(not (lint-driver-smoke-boolean-fix-round-trip-ok?)) 213]
      [(not (lint-driver-smoke-boolean-fix-char-literals-ok?)) 214]
      [(not (lint-driver-smoke-identical-if-fix-round-trip-ok?)) 215]
      [(not (lint-driver-smoke-identical-if-once-ok?)) 216]
      [(not (lint-driver-smoke-identical-if-overlap-ok?)) 217]
      [else 42])))

(define (main) : i64
  ;; This smoke's manifest intentionally covers the stable machine-readable
  ;; path while verify-public-tools.sh covers the default rich CLI renderer.
  ;; The imported driver core defines output helpers; keep the output
  ;; runtime linked even when this smoke only exercises the pure source path.
  (io.print-format "{}" "")
  (let
    [core-result : i64 (driver_tests.compiler-lint-driver-self-test)]
    [unused-import-result : i64
      (driver_tests.selfhost-lint-unused-imports-self-test)]
    [import-forms-result : i64
      (driver_tests.selfhost-lint-import-forms-self-test)]
    [bare-import-result : i64
      (lint-driver-smoke-bare-self-named-import-macro-unused-test)]
    [redundant-import-result : i64
      (lint-driver-smoke-redundant-import-alias-self-test)]
    [redundant-name-result : i64
      (lint-driver-smoke-redundant-function-name-self-test)]
    [dead-code-result : i64
      (driver_tests.selfhost-lint-package-dead-code-self-test)]
    [unused-assignment-result : i64
      (driver_tests.selfhost-lint-unused-assignment-self-test)]
    [single-cell-result : i64
      (driver_tests.selfhost-lint-single-element-array-cell-self-test)]
    [dynamic-array-literal-result : i64
      (driver_tests.selfhost-lint-dynamic-array-literal-self-test)]
    [concat-result : i64 (lint-driver-smoke-deprecated-string-concat-self-test)]
    [redundant-begin-result : i64 (lint-driver-smoke-redundant-begin-self-test)]
    [boolean-if-result : i64 (lint-driver-smoke-boolean-if-self-test)]
    [no-effect-result : i64 (lint-driver-smoke-no-effect-self-test)]
    [unreachable-result : i64 (lint-driver-smoke-unreachable-self-test)]
    [divergence-result : i64 (lint-driver-smoke-divergence-padding-self-test)]
    [unused-variable-result : i64 (lint-driver-smoke-unused-variable-self-test)]
    [unused-unsafe-result : i64 (lint-driver-smoke-unused-unsafe-self-test)]
    [raw-arena-result : i64 (lint-driver-smoke-raw-arena-op-self-test)]
    [unsafe-surface-result : i64 (lint-driver-smoke-unsafe-surface-self-test)]
    [arena-interop-effect-result : i64
      (lint-driver-smoke-arena-interop-effect-self-test)]
    [copy-result : i64 (lint-driver-smoke-copy-on-update-struct-self-test)]
    [dotted-compat-result : i64
      (lint-driver-smoke-prefer-dotted-field-compat-self-test)]
    [name-case-result : i64 (lint-driver-smoke-name-case-self-test)]
    [intern-isolation-result : i64
      (lint-driver-smoke-typed-intern-isolation-self-test)]
    [one-check-result : i64 (lint-driver-smoke-one-check-self-test)]
    [inline-must-use-result : i64
      (lint-driver-smoke-inline-test-must-use-self-test)]
    [not-test-must-use-result : i64
      (lint-driver-smoke-not-test-must-use-self-test)]
    [append-new-result : i64 (lint-driver-smoke-append-new-self-test)]
    [unreachable-arm-result : i64
      (driver_tests.selfhost-lint-unreachable-match-arm-self-test)]
    [reborrow-result : i64 (lint-driver-smoke-reborrow-self-test)]
    [line-terminator-result : i64
      (driver_tests.selfhost-lint-line-terminator-self-test)]
    (cond
      [(!= core-result 42) core-result]
      [(!= unused-import-result 42) unused-import-result]
      [(!= import-forms-result 42) import-forms-result]
      [(!= bare-import-result 42) bare-import-result]
      [(!= redundant-import-result 42) redundant-import-result]
      [(!= redundant-name-result 42) redundant-name-result]
      [(!= dead-code-result 42) dead-code-result]
      [(!= unused-assignment-result 42) unused-assignment-result]
      [(!= single-cell-result 42) single-cell-result]
      [(!= dynamic-array-literal-result 42) dynamic-array-literal-result]
      [(!= concat-result 42) concat-result]
      [(!= redundant-begin-result 42) redundant-begin-result]
      [(!= boolean-if-result 42) boolean-if-result]
      [(!= no-effect-result 42) no-effect-result]
      [(!= unreachable-result 42) unreachable-result]
      [(!= divergence-result 42) divergence-result]
      [(!= unused-variable-result 42) unused-variable-result]
      [(!= unused-unsafe-result 42) unused-unsafe-result]
      [(!= raw-arena-result 42) raw-arena-result]
      [(!= unsafe-surface-result 42) unsafe-surface-result]
      [(!= arena-interop-effect-result 42) arena-interop-effect-result]
      [(!= copy-result 42) copy-result]
      [(!= dotted-compat-result 42) dotted-compat-result]
      [(!= name-case-result 42) name-case-result]
      [(!= intern-isolation-result 42) intern-isolation-result]
      [(!= one-check-result 42) one-check-result]
      [(!= inline-must-use-result 42) inline-must-use-result]
      [(!= not-test-must-use-result 42) not-test-must-use-result]
      [(!= append-new-result 42) append-new-result]
      [(!= unreachable-arm-result 42) (+ 900 unreachable-arm-result)]
      [(!= reborrow-result 42) reborrow-result]
      [(!= line-terminator-result 42) line-terminator-result]
      [else 42])))