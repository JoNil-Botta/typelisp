;# lint_result_core.tl - Owned, deterministic lint result composition.
;#
;# Collectors return policy-neutral `LintFinding`s. This service resolves each
;# finding once against the typed lint policy, drops `allow` findings, and keeps
;# the winning decision (level, layer, assignment, origin) with the finding so
;# every consumer reads severity, deny state, and policy reason from one record
;# instead of re-resolving rules. Baseline identity is attached afterwards by
;# the baseline matcher (`lint_baseline_cli.attach!`); run-level
;# new/matched/stale classification stays with the sorted baseline census.
;# Results own every string and span: no AST, pool, or checker view escapes.
(import stdlib.iterator)
(import stdlib.string)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import lint_core)
(import lint_policy_core as lint_policy)

(defenum LintResultBaseline
  ;; No baseline is active for this run.
  (Untracked)
  ;; The canonical #7278 identity recorded in the baseline census.
  (Identity String)
  ;; No unique identity exists; the payload is the finding's site.
  (Unbaselineable String))

(defstruct LintResultFinding
  (resolved lint_policy.LintPolicyResolvedFinding)
  (baseline LintResultBaseline))

(defstruct LintResult
  ;; Enabled findings in collector discovery order.
  (items (__tl_dyn-array LintResultFinding))
  (len i64)
  ;; Some finding resolved to `deny` or `forbid`.
  (denied bool))

(define (lint-result-with-capacity [capacity : i64]) : LintResult
  (LintResult
    (__tl_make-array
      LintResultFinding
      (if (< capacity 1)
        1
        capacity))
    0
    false))

(define (lint-result-level-rank [item : (& LintResultFinding)]) : i64
  (lint_core.lint-level-rank (& item.resolved.decision.level)))

;: Append one resolved finding; the caller sized `result` for every candidate.
(define (lint-result-push!
  [result : (&mut LintResult)]
  [item : LintResultFinding]) : unit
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
          (lint-result-push!
            (&mut result)
            (LintResultFinding resolved Untracked)))))
    result))

(define (lint-result-unsuppressed) : (__tl_dyn-array bool)
  (__tl_make-array bool 0))

;: Convert a finding to the common diagnostic model. The diagnostic
;: code is deliberately the lint suppression key printed by `lint-allow`;
;: `error?` marks a `deny` or `forbid` finding; others render as warnings.
(define (lint-result-finding-diagnostic
  [path : String]
  [finding : (& lint_core.LintFinding)]
  [error? : bool]) : cdiag.CompilerDiagnostic
  (let
    [suggestion : String
      (match (& finding.fix)
        [(LintFixUnavailable reason help)
          (if (string.eq reason "must-use-handling")
            (string.copy help)
            (lint_core.lint-rule-suggestion (string.copy (& finding.rule-id))))]
        [_ (lint_core.lint-rule-suggestion (string.copy (& finding.rule-id)))])]
    [coded : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (&
          (cdiag.compiler-diagnostic-with-level
            (&
              (cdiag.compiler-diagnostic-from-ast-span
                path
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
    (match (& finding.fix)
      [(LintFixAvailable fix)
        (cdiag.compiler-diagnostic-with-fix diagnostic fix)]
      [(LintFixUnavailable _ _) diagnostic])))

(define (lint-result-diagnostic [path : String] [item : (& LintResultFinding)]) : cdiag.CompilerDiagnostic
  (lint-result-finding-diagnostic
    path
    (& item.resolved.finding)
    (>= (lint-result-level-rank item) 2)))