;# lint_result_core.tl - Owned, deterministic lint result composition.
;#
;# Collectors return policy-neutral `LintFinding`s. This service resolves each
;# finding once against the typed lint policy, drops `allow` findings, and keeps
;# the winning decision (level, layer, assignment, origin) with the finding so
;# every consumer reads severity, deny state, and policy reason from one record
;# instead of re-resolving rules. The baseline matcher records the composed
;# findings in the run census (`lint_baseline_cli.attach!`); new/matched/stale
;# classification stays with that sorted census.
;# Results own every string and span: no AST, pool, or checker view escapes.
(import stdlib.iterator)
(import stdlib.string)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import lint_core)
(import lint_policy_core as lint_policy)

(defstruct LintResult
  ;; Enabled findings in collector discovery order.
  (items (__tl_dyn-array lint_policy.LintPolicyResolvedFinding))
  (len i64)
  ;; Some finding resolved to `deny` or `forbid`.
  (denied bool))

(define (lint-result-with-capacity [capacity : i64]) : LintResult
  (LintResult
    (__tl_make-array
      lint_policy.LintPolicyResolvedFinding
      (if (< capacity 1)
        1
        capacity))
    0
    false))

(define (lint-result-level-rank
  [item : (& lint_policy.LintPolicyResolvedFinding)]) : i64
  (lint_core.lint-level-rank (& item.decision.level)))

;: Append one resolved finding; the caller sized `result` for every candidate.
(define (lint-result-push!
  [result : (&mut LintResult)]
  [item : lint_policy.LintPolicyResolvedFinding]) : unit
  (when (>= (lint-result-level-rank (& item)) 2) (set! result.denied true))
  (set! (array-ref result.items result.len) item)
  (+= result.len 1))

;: Resolve every finding once, in discovery order, keeping only enabled ones.
;: `suppressed` is empty or holds one source-suppression flag per finding; a
;: `lint-allow` suppression never lowers an effective `forbid`.
(define (lint-result-compose
  [findings : (& lint_core.LintFindings)]
  [suppressed : (& (__tl_dyn-array bool))]
  [policy : (& lint_policy.LintPolicyResolution)]) : LintResult
  (let
    [result (lint-result-with-capacity findings.len)]
    [flags (array-length suppressed)]
    (for [i (iterator.range 0 findings.len)]
      (let
        [resolved
          (lint_policy.lint-policy-resolve-finding
            policy
            (lint_core.clone-lint-finding (& (array-ref findings.slots i))))]
        (when
          (and
            (lint_policy.lint-policy-level-enabled? resolved.decision.level)
            (or
              (>= i flags)
              (not (array-ref suppressed i))
              (= (lint_core.lint-level-rank (& resolved.decision.level)) 3)))
          (lint-result-push! (&mut result) resolved))))
    result))

(define (lint-result-unsuppressed) : (__tl_dyn-array bool)
  (__tl_make-array bool 0))

;: Convert a finding to the common diagnostic model. The diagnostic
;: code is deliberately the lint suppression key printed by `lint-allow`;
;: `error?` marks a `deny` or `forbid` finding; others render as warnings.
(define (lint-result-finding-diagnostic
  [path : (& str)]
  [finding : (& lint_core.LintFinding)]
  [error? : bool]) : cdiag.CompilerDiagnostic
  (let
    [suggestion : String
      (match (& finding.fix)
        [(LintFixUnavailable reason help)
          ;; These rules explain why their fix is withheld and what to write.
          (if (or
            (string.eq reason "must-use-handling")
            (string.eq
              (& finding.rule-id)
              (lint_core.lint-rule-manual-result-propagation-id)))
            (string.copy help)
            (lint_core.lint-rule-suggestion (string.copy (& finding.rule-id))))]
        [_ (lint_core.lint-rule-suggestion (string.copy (& finding.rule-id)))])]
    [coded : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (&
          (cdiag.compiler-diagnostic-with-level
            (&
              (cdiag.compiler-diagnostic-from-ast-span
                (string.copy path)
                (ast.clone-ast-source-span (& finding.span))
                (string.copy (& finding.message))))
            (if error?
              CompilerDiagnosticError
              CompilerDiagnosticWarning)))
        (string.copy (& finding.rule-id)))]
    [diagnostic : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-help
        (& (cdiag.compiler-diagnostic-with-category (& coded) "lint"))
        suggestion)]
    [labeled : cdiag.CompilerDiagnostic diagnostic]
    ;; Prepending reverses, so walk the finding's labels last to first.
    (for [offset (iterator.range 0 finding.secondary.len)]
      (let
        [label : cdiag.CompilerDiagnosticLabel
          (cdiag.compiler-diagnostic-label-list-get
            (& finding.secondary)
            (- (- finding.secondary.len 1) offset))]
        (set!
          labeled
          (cdiag.compiler-diagnostic-with-secondary
            (& labeled)
            (cdiag.CompilerDiagnosticSpan
              (string.copy path)
              label.span.start-line
              label.span.start-col
              label.span.end-line
              label.span.end-col)
            (cdiag.compiler-diagnostic-copy-maybe-string-ref (& label.label))))))
    (match (& finding.fix)
      [(LintFixAvailable fix) (cdiag.compiler-diagnostic-with-fix labeled fix)]
      [(LintFixUnavailable _ _) labeled])))

(define (lint-result-diagnostic
  [path : (& str)]
  [item : (& lint_policy.LintPolicyResolvedFinding)]) : cdiag.CompilerDiagnostic
  (lint-result-finding-diagnostic
    path
    (& item.finding)
    (>= (lint-result-level-rank item) 2)))

;: Deep-copy the enabled findings so a long-lived owner (an editor document
;: cache) can keep a result past the arena that composed it.
(define (lint-result-clone [result : (& LintResult)]) : LintResult
  (let
    [copy (lint-result-with-capacity result.len)]
    (for [i (iterator.range 0 result.len)]
      (lint-result-push!
        (&mut copy)
        (lint_policy.LintPolicyResolvedFinding
          (lint_core.clone-lint-finding (& (array-ref result.items i).finding))
          (lint_policy.clone-lint-policy-decision
            (& (array-ref result.items i).decision)))))
    copy))