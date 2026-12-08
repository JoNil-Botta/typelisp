;; lint_result_core_tests.tl - Executable coverage for owned lint result
;; composition: one policy decision per finding, allow dropping, forbid-only
;; suppression override, discovery order, and decision-driven severity.
(import stdlib.io)
(import stdlib.string)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import lint_core)
(import lint_policy_core as policy)
(import lint_policy_core_tests as policy_tests)
(import lint_result_core as lint_result)

(define (lint-result-test-expect [condition : bool] [message : String]) : unit
  (unless condition (io.panic message)))

(define (lint-result-test-finding [rule-id : String] [line : i64]) : lint_core.LintFinding
  (lint_core.lint-finding-new
    ""
    "message"
    rule-id
    0
    (ast.AstSourceSpan (cast line : i32) 1 (cast line : i32) 4)
    (lint_core.lint-fix-unproven)))

(define (lint-result-test-policy) : policy.LintPolicyResolution
  (policy.lint-policy-resolve
    (policy.lint-policy-groups-empty)
    (policy_tests.lint-policy-assignments-from
      (__tl_make-array
        (policy_tests.lint-policy-test-rule-assignment
          "nested-let"
          (Deny)
          (Project)
          true
          "result-deny")
        (policy_tests.lint-policy-test-rule-assignment
          "unused-import"
          (Warn)
          (Cli)
          true
          "result-warn")
        (policy_tests.lint-policy-test-rule-assignment
          "dead-code"
          (Forbid)
          (Project)
          true
          "result-forbid")
        (policy_tests.lint-policy-test-rule-assignment
          "redundant-begin"
          (Allow)
          (Project)
          true
          "result-allow")))))

(define (lint-result-test-findings) : lint_core.LintFindings
  (lint_core.lint-findings-add
    (lint-result-test-finding "no-such-rule" 5)
    (lint_core.lint-findings-add
      (lint-result-test-finding "dead-code" 4)
      (lint_core.lint-findings-add
        (lint-result-test-finding "redundant-begin" 3)
        (lint_core.lint-findings-add
          (lint-result-test-finding "unused-import" 2)
          (lint_core.lint-findings-add
            (lint-result-test-finding "nested-let" 1)
            (lint_core.lint-findings-empty)))))))

(define (lint-result-test-item-is?
  [result : (& lint_result.LintResult)]
  [index : i64]
  [rule-id : (& str)]
  [rank : i64]
  [origin : (& str)]) : bool
  (and
    (string.eq (& (array-ref result.items index).finding.rule-id) rule-id)
    (=
      (lint_result.lint-result-level-rank (& (array-ref result.items index)))
      rank)
    (string.eq (& (array-ref result.items index).decision.origin.source) origin)))

(define (lint-result-test-compose) : unit
  (let
    [findings (lint-result-test-findings)]
    [resolution (lint-result-test-policy)]
    [result
      (lint_result.lint-result-compose
        (& findings)
        (& (lint_result.lint-result-unsuppressed))
        (& resolution))]
    (lint-result-test-expect
      (and
        (= result.len 3)
        result.denied
        (lint-result-test-item-is? (& result) 0 "nested-let" 2 "result-deny")
        (lint-result-test-item-is? (& result) 1 "unused-import" 1 "result-warn")
        (lint-result-test-item-is? (& result) 2 "dead-code" 3 "result-forbid"))
      "lint result: compose must keep enabled findings in order with their decisions")))

(define (lint-result-test-suppression) : unit
  (let
    [findings (lint-result-test-findings)]
    [resolution (lint-result-test-policy)]
    [suppressed (__tl_make-array bool 5)]
    (set! (array-ref suppressed 0) true)
    (set! (array-ref suppressed 1) true)
    (set! (array-ref suppressed 3) true)
    (let
      [result
        (lint_result.lint-result-compose
          (& findings)
          (& suppressed)
          (& resolution))]
      (lint-result-test-expect
        (and
          (= result.len 1)
          result.denied
          (lint-result-test-item-is? (& result) 0 "dead-code" 3 "result-forbid"))
        "lint result: suppression must drop deny/warn findings but never forbid"))))

(define (lint-result-test-warn-only) : unit
  (let
    [findings
      (lint_core.lint-findings-add
        (lint-result-test-finding "unused-import" 7)
        (lint_core.lint-findings-empty))]
    [resolution (lint-result-test-policy)]
    [result
      (lint_result.lint-result-compose
        (& findings)
        (& (lint_result.lint-result-unsuppressed))
        (& resolution))]
    (lint-result-test-expect
      (and (= result.len 1) (not result.denied))
      "lint result: warn findings must not deny")))

(define (lint-result-test-diagnostic-level) : unit
  (let
    [findings (lint-result-test-findings)]
    [resolution (lint-result-test-policy)]
    [result
      (lint_result.lint-result-compose
        (& findings)
        (& (lint_result.lint-result-unsuppressed))
        (& resolution))]
    [deny
      (lint_result.lint-result-diagnostic "a.tl" (& (array-ref result.items 0)))]
    [warn
      (lint_result.lint-result-diagnostic "a.tl" (& (array-ref result.items 1)))]
    [forbid
      (lint_result.lint-result-diagnostic "a.tl" (& (array-ref result.items 2)))]
    (lint-result-test-expect
      (and
        (match deny.level
          [(CompilerDiagnosticError) true]
          [_ false])
        (match warn.level
          [(CompilerDiagnosticWarning) true]
          [_ false])
        (match forbid.level
          [(CompilerDiagnosticError) true]
          [_ false])
        (match (& warn.code)
          [(CompilerDiagnosticSomeString code) (string.eq code "unused-import")]
          [_ false]))
      "lint result: diagnostic severity and code must come from the decision")))

;: A finding's secondary labels become the diagnostic's, in order, on the
;: reported path.
(define (lint-result-test-secondary-labels) : unit
  (let
    [labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-label-list-prepend
        (lint-result-test-label 2 "first")
        (cdiag.compiler-diagnostic-label-list-prepend
          (lint-result-test-label 3 "second")
          (cdiag.compiler-diagnostic-label-list-empty)))]
    [diag : cdiag.CompilerDiagnostic
      (lint_result.lint-result-finding-diagnostic
        "labels.tl"
        (&
          (lint_core.LintFinding
            ""
            "message"
            "identical-if-branches"
            0
            (ast.AstSourceSpan 1 1 1 4)
            (lint_core.lint-fix-unproven)
            labels))
        false)]
    [first : cdiag.CompilerDiagnosticLabel
      (cdiag.compiler-diagnostic-label-list-get (& diag.secondary) 0)]
    [second : cdiag.CompilerDiagnosticLabel
      (cdiag.compiler-diagnostic-label-list-get (& diag.secondary) 1)]
    (lint-result-test-expect
      (and
        (= diag.secondary.len 2)
        (string.eq first.span.path "labels.tl")
        (= first.span.start-line 2)
        (= second.span.start-line 3)
        (match (& first.label)
          [(CompilerDiagnosticSomeString text) (string.eq text "first")]
          [_ false])
        (match (& second.label)
          [(CompilerDiagnosticSomeString text) (string.eq text "second")]
          [_ false]))
      "lint result: secondary labels must reach the diagnostic in order")))

(define (lint-result-test-label [line : i64] [text : String]) : cdiag.CompilerDiagnosticLabel
  (cdiag.CompilerDiagnosticLabel
    (cdiag.CompilerDiagnosticSpan "" line 5 line 9)
    (CompilerDiagnosticSomeString text)
    CompilerDiagnosticNoString))

(define (compiler-lint-result-self-test) : i64
  (lint-result-test-compose)
  (lint-result-test-suppression)
  (lint-result-test-warn-only)
  (lint-result-test-diagnostic-level)
  (lint-result-test-secondary-labels)
  42)

(test
  lint-result-composition
  (unless
    (= (compiler-lint-result-self-test) 42)
    (io.panic "lint result: focused self-test failed")))