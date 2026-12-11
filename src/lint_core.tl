;# TypeLisp lint engine + source cleanup rules.
;#
;# A selfhost lint pass: walk the parsed AST, run registered rules, and collect
;# findings. The rules flag body-only nested `let` forms, single-expression
;# `begin` wrappers, nested success-path `if` return chains, unit-branch return
;# guards, no-effect expression statements, nested `str-cat` calls,
;# deprecated user-facing string concatenation primitives, and `begin` forms
;# that an enclosing body sequence makes redundant. It also identifies raw
;# arena-operation calls for the driver's audited-module boundary.
;#
;# The `typelisp lint` CLI driver consumes the rule id attached to each finding
;# for suppression (`;; lint-allow: <rule-id>`). This module owns stable rule
;# metadata and the lint core verified by `compiler-lint-self-test` in the
;# `lint_core_tests.tl` companion (driver: `src/tests/lint_smoke.tl`).
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import compiler_diagnostic as cdiag)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import source_text_core as source_text)
(import stdlib.comptime)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)
(import token)
(import lex as lexer)

;: A rule either supplies an ordinary shared diagnostic fix or records why its
;: suggestion is not safe to apply automatically. A finding without a proved
;: edit is never silently promoted to machine-applicable.
(defenum LintFixDecision
  (LintFixUnavailable String String)
  (LintFixAvailable cdiag.CompilerDiagnosticFix))

(define (lint-fix-unproven) : LintFixDecision
  (LintFixUnavailable
    "rule-safety-unproven"
    "This lint suggestion has no validated source edit"))

;: A single lint finding: stable rule id, message, rule-specific depth, span,
;: and an explicit fix/applicability decision. `lint-no-span` denotes generated
;: expressions with no editable source location.
(defstruct LintFinding
  ;; Collector-owned spelling for named findings, independent of presentation.
  (subject String)
  (message String)
  (rule-id String)
  (depth i64)
  (span ast.AstSourceSpan)
  (fix LintFixDecision)
  ;; Secondary source labels; their spans carry no path (the report's path).
  (secondary cdiag.CompilerDiagnosticLabelList))

;: A finding with no secondary label; rules build findings through this.
(define (lint-finding-new
  [subject : String]
  [message : String]
  [rule-id : String]
  [depth : i64]
  [span : ast.AstSourceSpan]
  [fix : LintFixDecision]) : LintFinding
  (LintFinding
    subject
    message
    rule-id
    depth
    span
    fix
    (cdiag.compiler-diagnostic-label-list-empty)))

(define (clone-lint-finding [source : (& LintFinding)]) : LintFinding
  (LintFinding
    (string.copy (& source.subject))
    (string.copy (& source.message))
    (string.copy (& source.rule-id))
    source.depth
    (ast.AstSourceSpan
      source.span.start-line
      source.span.start-col
      source.span.end-line
      source.span.end-col)
    (match (& source.fix)
      [(LintFixUnavailable code message)
        (LintFixUnavailable (string.copy code) (string.copy message))]
      [(LintFixAvailable fix)
        (LintFixAvailable (cdiag.clone-compiler-diagnostic-fix fix))])
    (cdiag.compiler-diagnostic-copy-label-list-ref (& source.secondary))))

(define (lint-rule-nested-if-ladder-value-message) : String
  "nested if-ladder: value dispatch chain; prefer bracket-arm cond or match")

(define (lint-rule-nested-if-ladder-guard-message) : String
  "nested if-ladder: guard flow chain; prefer cond with guard arms or when/unless")

;: Stable lint severity ordered from disabled to non-overridable error.
(defenum LintLevel
  (Allow)
  (Warn)
  (Deny)
  (Forbid))

(define (lint-level-rank [level : (& level LintLevel)]) : i64
  (match level
    [(Allow) 0]
    [(Warn) 1]
    [(Deny) 2]
    [(Forbid) 3]))

(define lint-group-correctness-mask : i64
  1)
(define lint-group-style-mask : i64
  2)
(define lint-group-complexity-mask : i64
  4)
(define lint-group-performance-mask : i64
  8)
(define lint-group-unsafe-mask : i64
  16)
(define lint-group-compatibility-mask : i64
  32)
(define lint-group-future-incompatibility-mask : i64
  64)

(define (lint-group-correctness-name) : String
  "correctness")

(define (lint-group-style-name) : String
  "style")

(define (lint-group-complexity-name) : String
  "complexity")

(define (lint-group-performance-name) : String
  "performance")

(define (lint-group-unsafe-name) : String
  "unsafe")

(define (lint-group-compatibility-name) : String
  "compatibility")

(define (lint-group-future-incompatibility-name) : String
  "future-incompatibility")

;: Return the stable built-in group bit, or zero for a custom/unknown group.
(define (lint-built-in-group-mask [name : (& name str)]) : i64
  (cond
    [(string.eq name (lint-group-correctness-name)) lint-group-correctness-mask]
    [(string.eq name (lint-group-style-name)) lint-group-style-mask]
    [(string.eq name (lint-group-complexity-name)) lint-group-complexity-mask]
    [(string.eq name (lint-group-performance-name)) lint-group-performance-mask]
    [(string.eq name (lint-group-unsafe-name)) lint-group-unsafe-mask]
    [(string.eq name (lint-group-compatibility-name))
      lint-group-compatibility-mask]
    [(string.eq name (lint-group-future-incompatibility-name))
      lint-group-future-incompatibility-mask]
    [else 0]))

;: Metadata for one lint rule. Rule id is stable public API for suppressions;
;: message is the rendered finding text; suggestion is structured helper text
;: that drivers or tooling can render separately from the message. Defaults
;: preserve the pre-policy CLI, while `group-mask` declares deterministic
;: membership in the initial public rule groups.
(defstruct LintRule
  (rule-id String)
  (message String)
  (suggestion String)
  (default-level LintLevel)
  (group-mask i64))

;: Immutable contiguous registry of registered rules.
(defstruct LintRuleList
  (slots (__tl_dyn-array LintRule))
  (len i64))

(defenum LintMaybeRule
  (NotFound)
  (Found LintRule))

;: Declare lint rule `name`'s stable id (the `lint-allow` suppression key and
;: registry key), finding message and structured suggestion as
;: `lint-rule-<name>-id`, `-message` and `-suggestion`. The generated
;: declarations hold only literals: inline-test harnesses keep imported
;: generated helpers without walking their references, so a level or group
;: mask global used there could be pruned. `lint-rule-registry` pairs each
;: rule with its default level and groups.
(defmacro (deflint-rule [name : Expr] [message : Expr] [suggestion : Expr]) : Decls
  (let
    [id : String
      (match name
        [(Expr.Var value) value]
        [_ (comptime-error "deflint-rule: the rule name must be a bare name")])]
    [prefix : String (comptime.string-append "lint-rule-" id)]
    `(begin
      (define (,(comptime.expr-var (comptime.string-append prefix "-id"))) : String
        ,(comptime.expr-string id))
      (define (,(comptime.expr-var (comptime.string-append prefix "-message"))) : String
        ,message)
      (define (,(comptime.expr-var
          (comptime.string-append prefix "-suggestion"))) : String
        ,suggestion))))

;; The dormant nested-`if`-ladder rule stays registered (its id is the
;; `lint-allow` suppression key) while bootstrap source stays on nested `if`.
;; Findings use the value/guard messages above; the registry message remains
;; for rule metadata lookups.
(deflint-rule
  nested-if-ladder
  "nested if-ladder: chain of if/else-if; prefer cond (value/guard ladders) or match (variant dispatch)"
  "prefer cond (value/guard ladders) or match (variant dispatch)")

(deflint-rule
  nested-let
  "nested let: body is a single let; merge bindings into one sequential let"
  "merge the nested let bindings into one sequential let")

(deflint-rule
  single-begin
  "single begin: begin with one expression is redundant"
  "remove the begin wrapper")

(deflint-rule
  return-path-chain
  "return-path chain: nested success-path ifs; prefer guard clauses with (return ...)"
  "prefer early return guards with (return ...)")

(deflint-rule
  unit-if-guard
  "unit guard if: prefer when/unless"
  "prefer when/unless for unit guard branches")

(deflint-rule
  no-effect
  "no-effect expression: value is discarded"
  "remove the expression or use its value")

(deflint-rule
  unreachable-code
  "unreachable code: expression follows a terminal expression"
  "remove the unreachable expression or move it before the terminal expression")

(deflint-rule
  redundant-divergence-padding
  "redundant divergence padding: trailing expressions after panic/error are dead"
  "remove the trailing dead expression and the stale unreachable-code lint allow")

(deflint-rule
  unreachable-match-arm
  "unreachable match arm: earlier arms already match every value this arm matches"
  "remove the unreachable arm or reorder the arms so it can run")

(deflint-rule
  covered-match-arm
  "covered match arm: earlier arms together already match every value this arm matches"
  "remove the covered arm or reorder the arms so it can run")

(deflint-rule
  redundant-reborrow
  "redundant reborrow: the call argument already is a reference of the needed kind"
  "pass the reference itself instead of borrowing it again")

(deflint-rule
  deprecated-string-concat
  "deprecated string concatenation primitive: use str-cat for fixed arity or text_buf for incremental building"
  "import stdlib/str_cat.tl and use str-cat, or use stdlib/text_buf.tl in accumulation loops")

(deflint-rule
  redundant-begin
  "redundant begin: the enclosing form already evaluates a body sequence"
  "splice the begin forms into the enclosing body")

(deflint-rule
  nested-str-cat
  "nested str-cat: prefer one flat str-cat call"
  "flatten nested str-cat operands into the outer call")

(deflint-rule
  cascading-and-or
  "cascading and/or: prefer one flat n-ary macro call"
  "flatten same-operator and/or operands, e.g. (and a b c)")

(deflint-rule
  transitional-core-macro-qualifier
  "transitional core macro qualifier: use the bare prelude macro spelling"
  "replace core.when/core.unless/core.and/core.or/core.cond with when/unless/and/or/cond")

(deflint-rule
  unused-import
  "unused import: imported module alias is never referenced"
  "remove the import or prefix an intentionally unused alias with _")

(deflint-rule
  redundant-import-alias
  "redundant import alias: dotted module import already binds that alias"
  "remove the explicit as clause")

(deflint-rule
  redundant-function-name
  "redundant function name: local function or macro repeats the module prefix"
  "drop the module prefix from the local function or macro name")

(deflint-rule
  dead-code
  "dead code: top-level declaration is unreachable from package entry/test roots"
  "remove the declaration or reference it from package entry/test roots")

(deflint-rule
  unused-assignment
  "unused assignment: value is overwritten before it is read"
  "remove the assignment or read the value before overwriting it")

(deflint-rule
  copy-on-update-struct
  "copy-on-update struct mutation: prefer in-place field assignment"
  "replace same-struct reassignment with (set! value.field new-value)")

(deflint-rule
  prefer-dynamic-array-literal
  "hand-filled private dynamic buffer: prefer (__tl_make-array v0 v1 ...)"
  "replace the allocation and consecutive array element assignments with a dynamic array literal")

(deflint-rule
  single-element-array-cell
  "single-element array scalar cell: prefer Box T, &mut, or return-value refactoring"
  "replace the one-element array cell with Box T, &mut, or an explicit returned value")

(deflint-rule
  unused-variable
  "unused variable: parameter or local binding is never used"
  "remove the binding or prefix an intentionally unused name with _")

(deflint-rule
  unused-unsafe
  "unused unsafe block: body does not require unsafe context"
  "remove the unsafe wrapper")

(deflint-rule
  unused-must-use-value
  "unused must-use value"
  "use the value or bind it to an underscore-prefixed name to discard it explicitly")

(deflint-rule
  manual-result-propagation
  "manual Result propagation: the match passes the residual through unchanged"
  "bind the success value with (try ...) instead of matching the residual by hand")

(deflint-rule
  unknown-string-escape
  "unknown string escape: the escape denotes the literal next character"
  "write the character itself, or build the bytes with byte_buf or raw UTF-8")

(deflint-rule
  raw-arena-op
  "raw arena operation: direct set/destroy/rewind is restricted to audited modules"
  "use in-arena, with-scratch, with-arena, rewind-safe!, or destroy-safe!")

(deflint-rule
  noncanonical-boolean-expression
  "noncanonical boolean expression: use the canonical comparison or condition"
  "replace the expression with the rendered canonical form")

(deflint-rule
  identical-if-branches
  "identical if branches: both branches are identical; the condition is still evaluated"
  "remove the if when the condition is not needed, or evaluate the condition explicitly before the single body")

(deflint-rule
  global-name-case
  "global name case: top-level value bindings use kebab-case"
  "rename the binding to kebab-case")

(deflint-rule
  function-name-case
  "function name case: functions, dispatch functions, and macros use kebab-case"
  "rename the declaration to kebab-case")

(deflint-rule
  local-name-case
  "local name case: parameters and local binders use kebab-case; one-letter type operands may use uppercase"
  "rename the parameter or local binding to its conventional case")

(deflint-rule
  type-name-case
  "type name case: struct and enum declarations use UpperCamelCase"
  "rename the type declaration to UpperCamelCase")

;: Small registry for lint metadata. New rules plug into this table and the
;: shared lookup helpers without requiring public driver edits.
(define (lint-rule-registry) : LintRuleList
  (LintRuleList
    (__tl_make-array
      (LintRule
        (lint-rule-nested-if-ladder-id)
        (lint-rule-nested-if-ladder-message)
        (lint-rule-nested-if-ladder-suggestion)
        Warn
        (bit-or lint-group-style-mask lint-group-complexity-mask))
      (LintRule
        (lint-rule-nested-let-id)
        (lint-rule-nested-let-message)
        (lint-rule-nested-let-suggestion)
        Warn
        (bit-or lint-group-style-mask lint-group-complexity-mask))
      (LintRule
        (lint-rule-single-begin-id)
        (lint-rule-single-begin-message)
        (lint-rule-single-begin-suggestion)
        Warn
        lint-group-style-mask)
      (LintRule
        (lint-rule-return-path-chain-id)
        (lint-rule-return-path-chain-message)
        (lint-rule-return-path-chain-suggestion)
        Warn
        (bit-or lint-group-style-mask lint-group-complexity-mask))
      (LintRule
        (lint-rule-unit-if-guard-id)
        (lint-rule-unit-if-guard-message)
        (lint-rule-unit-if-guard-suggestion)
        Warn
        lint-group-style-mask)
      (LintRule
        (lint-rule-no-effect-id)
        (lint-rule-no-effect-message)
        (lint-rule-no-effect-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-unreachable-code-id)
        (lint-rule-unreachable-code-message)
        (lint-rule-unreachable-code-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-redundant-divergence-padding-id)
        (lint-rule-redundant-divergence-padding-message)
        (lint-rule-redundant-divergence-padding-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-deprecated-string-concat-id)
        (lint-rule-deprecated-string-concat-message)
        (lint-rule-deprecated-string-concat-suggestion)
        Allow
        (bit-or
          lint-group-compatibility-mask
          lint-group-future-incompatibility-mask))
      (LintRule
        (lint-rule-redundant-begin-id)
        (lint-rule-redundant-begin-message)
        (lint-rule-redundant-begin-suggestion)
        Allow
        lint-group-style-mask)
      (LintRule
        (lint-rule-nested-str-cat-id)
        (lint-rule-nested-str-cat-message)
        (lint-rule-nested-str-cat-suggestion)
        Warn
        (bit-or lint-group-style-mask lint-group-performance-mask))
      (LintRule
        (lint-rule-cascading-and-or-id)
        (lint-rule-cascading-and-or-message)
        (lint-rule-cascading-and-or-suggestion)
        Warn
        (bit-or lint-group-style-mask lint-group-complexity-mask))
      (LintRule
        (lint-rule-unused-import-id)
        (lint-rule-unused-import-message)
        (lint-rule-unused-import-suggestion)
        Warn
        (bit-or lint-group-correctness-mask lint-group-style-mask))
      (LintRule
        (lint-rule-redundant-import-alias-id)
        (lint-rule-redundant-import-alias-message)
        (lint-rule-redundant-import-alias-suggestion)
        Warn
        lint-group-style-mask)
      (LintRule
        (lint-rule-redundant-function-name-id)
        (lint-rule-redundant-function-name-message)
        (lint-rule-redundant-function-name-suggestion)
        Allow
        lint-group-style-mask)
      (LintRule
        (lint-rule-dead-code-id)
        (lint-rule-dead-code-message)
        (lint-rule-dead-code-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-unused-assignment-id)
        (lint-rule-unused-assignment-message)
        (lint-rule-unused-assignment-suggestion)
        Warn
        (bit-or lint-group-correctness-mask lint-group-performance-mask))
      (LintRule
        (lint-rule-copy-on-update-struct-id)
        (lint-rule-copy-on-update-struct-message)
        (lint-rule-copy-on-update-struct-suggestion)
        Warn
        lint-group-performance-mask)
      (LintRule
        (lint-rule-prefer-dynamic-array-literal-id)
        (lint-rule-prefer-dynamic-array-literal-message)
        (lint-rule-prefer-dynamic-array-literal-suggestion)
        Warn
        (bit-or lint-group-style-mask lint-group-performance-mask))
      (LintRule
        (lint-rule-single-element-array-cell-id)
        (lint-rule-single-element-array-cell-message)
        (lint-rule-single-element-array-cell-suggestion)
        Warn
        (bit-or lint-group-style-mask lint-group-performance-mask))
      (LintRule
        (lint-rule-unused-variable-id)
        (lint-rule-unused-variable-message)
        (lint-rule-unused-variable-suggestion)
        Warn
        (bit-or lint-group-correctness-mask lint-group-style-mask))
      (LintRule
        (lint-rule-unused-unsafe-id)
        (lint-rule-unused-unsafe-message)
        (lint-rule-unused-unsafe-suggestion)
        Warn
        lint-group-unsafe-mask)
      (LintRule
        (lint-rule-raw-arena-op-id)
        (lint-rule-raw-arena-op-message)
        (lint-rule-raw-arena-op-suggestion)
        Warn
        (bit-or lint-group-correctness-mask lint-group-unsafe-mask))
      (LintRule
        (lint-rule-transitional-core-macro-qualifier-id)
        (lint-rule-transitional-core-macro-qualifier-message)
        (lint-rule-transitional-core-macro-qualifier-suggestion)
        Warn
        (bit-or
          lint-group-compatibility-mask
          lint-group-future-incompatibility-mask))
      (LintRule
        (lint-rule-global-name-case-id)
        (lint-rule-global-name-case-message)
        (lint-rule-global-name-case-suggestion)
        Allow
        lint-group-style-mask)
      (LintRule
        (lint-rule-function-name-case-id)
        (lint-rule-function-name-case-message)
        (lint-rule-function-name-case-suggestion)
        Allow
        lint-group-style-mask)
      (LintRule
        (lint-rule-local-name-case-id)
        (lint-rule-local-name-case-message)
        (lint-rule-local-name-case-suggestion)
        Allow
        lint-group-style-mask)
      (LintRule
        (lint-rule-type-name-case-id)
        (lint-rule-type-name-case-message)
        (lint-rule-type-name-case-suggestion)
        Allow
        lint-group-style-mask)
      (LintRule
        (lint-rule-unused-must-use-value-id)
        (lint-rule-unused-must-use-value-message)
        (lint-rule-unused-must-use-value-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-unreachable-match-arm-id)
        (lint-rule-unreachable-match-arm-message)
        (lint-rule-unreachable-match-arm-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-manual-result-propagation-id)
        (lint-rule-manual-result-propagation-message)
        (lint-rule-manual-result-propagation-suggestion)
        Allow
        lint-group-complexity-mask)
      (LintRule
        (lint-rule-noncanonical-boolean-expression-id)
        (lint-rule-noncanonical-boolean-expression-message)
        (lint-rule-noncanonical-boolean-expression-suggestion)
        Warn
        lint-group-style-mask)
      (LintRule
        (lint-rule-identical-if-branches-id)
        (lint-rule-identical-if-branches-message)
        (lint-rule-identical-if-branches-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-covered-match-arm-id)
        (lint-rule-covered-match-arm-message)
        (lint-rule-covered-match-arm-suggestion)
        Warn
        lint-group-correctness-mask)
      (LintRule
        (lint-rule-redundant-reborrow-id)
        (lint-rule-redundant-reborrow-message)
        (lint-rule-redundant-reborrow-suggestion)
        Warn
        lint-group-style-mask)
      (LintRule
        (lint-rule-unknown-string-escape-id)
        (lint-rule-unknown-string-escape-message)
        (lint-rule-unknown-string-escape-suggestion)
        Warn
        lint-group-correctness-mask))
    36))

(define (lint-rule-find-at [rules : LintRuleList] [rule-id : (& str)]) : LintMaybeRule
  (for [index (iterator.range 0 rules.len)]
    (when
      (string.eq (array-ref rules.slots index).rule-id rule-id)
      (return
        (Found
          (replace! (array-ref rules.slots index) (LintRule "" "" "" Allow 0))))))
  NotFound)

(define (lint-rule-find-in [rules : LintRuleList] [rule-id : (& str)]) : LintMaybeRule
  (lint-rule-find-at rules rule-id))

(define (lint-rule-find [rule-id : (& str)]) : LintMaybeRule
  (lint-rule-find-in (lint-rule-registry) rule-id))

(define (lint-rule-list-count [rules : (& rules LintRuleList)]) : i64
  rules.len)

(define (lint-rule-list-ref [rules : (& rules LintRuleList)] [index : i64]) : LintRule
  (owned_view.compiler-owned-array-element-shared-view rules.slots index))

;: True when `rule` belongs to the named initial built-in group. Unknown and
;: custom group names return false; policy resolution owns custom expansion.
(define (lint-rule-in-built-in-group?
  [rule : (& rule LintRule)]
  [group : (& group str)]) : bool
  (let
    [mask : i64 (lint-built-in-group-mask group)]
    (and (> mask 0) (!= (bit-and rule.group-mask mask) 0))))

;: Rule registry message lookup. Unknown ids return the empty string.
(define (lint-rule-message [rule-id : (& str)]) : String
  (match (lint-rule-find rule-id)
    [(Found rule) rule.message]
    [(NotFound) ""]))

;: Rule registry suggestion lookup. Unknown ids return the empty string.
(define (lint-rule-suggestion [rule-id : (& str)]) : String
  (match (lint-rule-find rule-id)
    [(Found rule) rule.suggestion]
    [(NotFound) ""]))

;: Growable findings buffer. The backing array stores findings in discovery
;: order; the CLI renders from the end to preserve the historical output order.
(defstruct LintFindings
  (slots (__tl_dyn-array LintFinding))
  (len i64))

(defenum LintMaybeFinding
  (No)
  (Some LintFinding))

;: Number of live findings in `items`.
(define (lint-findings-count [items : LintFindings]) : i64
  items.len)

(define (lint-findings-with-capacity [capacity : i64]) : LintFindings
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (LintFindings (__tl_make-array LintFinding cap) 0)))

(define (lint-findings-empty) : LintFindings
  (lint-findings-with-capacity 4))

(define (lint-findings-push!
  [items : (&mut items LintFindings)]
  [finding : LintFinding]) : unit
  (when
    (>= items.len (array-length items.slots))
    (let
      [bigger : (__tl_dyn-array LintFinding)
        (__tl_make-array LintFinding (* (array-length items.slots) 2))]
      (for [index (iterator.range 0 items.len)]
        (set!
          (array-ref bigger index)
          (owned_view.compiler-owned-element-view (& items.slots) index)))
      (set! items.slots bigger)))
  (set! (array-ref items.slots items.len) finding)
  (set! items.len (+ items.len 1)))

;: Append `finding` to the discoveries, growing the backing array as needed.
(define (lint-findings-add [finding : LintFinding] [items : LintFindings]) : LintFindings
  (lint-findings-push! (&mut items) finding)
  items)

(define (lint-findings-ref [items : (& items LintFindings)] [index : i64]) : LintFinding
  (owned_view.compiler-owned-element-view items.slots index))

;: Default nested-`if`-ladder depth threshold (an else-chain of this many `if`s
;: or more is flagged).
(define (lint-default-ladder-threshold) : i64
  3)

;: Length of the `if`/else-`if` ladder headed by `expr`: 0 when `expr` is not an
;: `if`, otherwise 1 + the ladder length of its else-branch. Spans are
;: transparent.
(define (lint-ladder-length [expr : (& ast.AstExpr)]) : i64
  (match expr
    [(Spanned inner-box _)
      (lint-ladder-length (& (ast.ast-node-get inner-box)))]
    [(If _ _ else-branch-box)
      (+ 1 (lint-ladder-length (& (ast.ast-node-get else-branch-box))))]
    [_ 0]))

(define (lint-return-path-chain-length [expr : (& ast.AstExpr)]) : i64
  (match expr
    [(Spanned inner-box _)
      (lint-return-path-chain-length (& (ast.ast-node-get inner-box)))]
    [(If _ then-branch-box _)
      (+
        1
        (lint-return-path-chain-length (& (ast.ast-node-get then-branch-box))))]
    [_ 0]))

(define (lint-unit-expr? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _) (lint-unit-expr? (& (ast.ast-node-get inner-box)))]
    [(Literal (Unit)) true]
    [_ false]))

(define (lint-not-call? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _) (lint-not-call? (& (ast.ast-node-get inner-box)))]
    [(Call func-box args)
      (match (ast.ast-node-get func-box)
        [(Var name) (and (string.eq (ci.intern-str name) "not") (= args.len 1))]
        [_ false])]
    [(Unary (Not) _) true]
    [_ false]))

(define (lint-return-expr? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _) (lint-return-expr? (& (ast.ast-node-get inner-box)))]
    [(or (Return _) (Break) (Continue)) true]
    [_ false]))

(define (lint-expr-list-has-return? [exprs : (& ast.AstExprList)]) : bool
  (for [index (iterator.range 0 exprs.len)]
    (when
      (lint-return-expr?
        (& (ast.ast-node-get (ast.ast-expr-list-get exprs index 0))))
      (return true)))
  false)

(define (lint-return-branch? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _)
      (lint-return-branch? (& (ast.ast-node-get inner-box)))]
    [(or (Return _) (Break) (Continue)) true]
    [(Begin exprs) (lint-expr-list-has-return? exprs)]
    [_ false]))

;: True when `expr` is the remainder of an else-`if` ladder whose then arms
;: and terminal else all exit via return, break, or continue.
(define (lint-all-exit-ladder-tail? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _)
      (lint-all-exit-ladder-tail? (& (ast.ast-node-get inner-box)))]
    [(If _ then-branch-box else-branch-box)
      (and
        (lint-return-branch? (& (ast.ast-node-get then-branch-box)))
        (lint-all-exit-ladder-tail? (& (ast.ast-node-get else-branch-box))))]
    [_ (lint-return-branch? expr)]))

(define (lint-side-effect-branch? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _)
      (lint-side-effect-branch? (& (ast.ast-node-get inner-box)))]
    [(or (Set _ _) (ArraySet _ _ _) (ArrayTake _ _ _) (Replace _ _)
         (ArrayPush _ _) (StructSet _ _ _))
      true]
    [(Begin exprs) (lint-expr-list-has-side-effect? exprs)]
    [_ false]))

(define (lint-expr-list-has-side-effect? [exprs : (& ast.AstExprList)]) : bool
  (for [index (iterator.range 0 exprs.len)]
    (when
      (lint-side-effect-branch?
        (& (ast.ast-node-get (ast.ast-expr-list-get exprs index 0))))
      (return true)))
  false)

(define (lint-expr-list-last-guard-branch? [exprs : (& ast.AstExprList)]) : bool
  (or
    (= exprs.len 0)
    (lint-guard-ladder-branch?
      (& (ast.ast-node-get (ast.ast-expr-list-get exprs (- exprs.len 1) 0))))))

(define (lint-guard-ladder-branch? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _)
      (lint-guard-ladder-branch? (& (ast.ast-node-get inner-box)))]
    [(Literal (Unit)) true]
    [(or (Return _) (Break) (Continue) (Set _ _) (ArraySet _ _ _)
         (ArrayTake _ _ _) (Replace _ _) (ArrayPush _ _) (StructSet _ _ _))
      true]
    [(or (Begin exprs) (Unsafe exprs))
      (lint-expr-list-last-guard-branch? exprs)]
    [_ false]))

(define (lint-expr-list-last-value-branch? [exprs : (& ast.AstExprList)]) : bool
  (and
    (> exprs.len 0)
    (lint-value-ladder-branch?
      (& (ast.ast-node-get (ast.ast-expr-list-get exprs (- exprs.len 1) 0))))))

(define (lint-value-ladder-branch? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(or (Spanned inner-box _) (Ann inner-box _))
      (lint-value-ladder-branch? (& (ast.ast-node-get inner-box)))]
    [(Literal (Unit)) false]
    [(Literal _) true]
    [(or (Var _) (Binary _ _ _) (Unary _ _) (Tuple _) (TupleRef _ _) (Array _)
         (DynArray _) (FixedMakeArray _ _) (MakeArray _ _) (ArrayRef _ _)
         (StringRef _ _) (StructGet _ _) (Cast _ _) (PtrNull _) (PtrNullCheck _)
         (PtrRead _) (Box _) (BoxGet _) (BoxTake _) (TypeLiteral _))
      true]
    [(Begin exprs) (lint-expr-list-last-value-branch? exprs)]
    [_ false]))

(define (lint-if-ladder-guard?
  [then-branch : (& ast.AstExpr)]
  [else-branch : (& ast.AstExpr)]) : bool
  (and
    (lint-guard-ladder-branch? then-branch)
    (match else-branch
      [(Spanned inner-box _)
        (lint-if-ladder-guard? then-branch (& (ast.ast-node-get inner-box)))]
      [(If _ nested-then-box nested-else-box)
        (lint-if-ladder-guard?
          (& (ast.ast-node-get nested-then-box))
          (& (ast.ast-node-get nested-else-box)))]
      [_ (lint-guard-ladder-branch? else-branch)])))

(define (lint-if-ladder-value?
  [then-branch : (& ast.AstExpr)]
  [else-branch : (& ast.AstExpr)]) : bool
  (and
    (lint-value-ladder-branch? then-branch)
    (match else-branch
      [(Spanned inner-box _)
        (lint-if-ladder-value? then-branch (& (ast.ast-node-get inner-box)))]
      [(If _ nested-then-box nested-else-box)
        (lint-if-ladder-value?
          (& (ast.ast-node-get nested-then-box))
          (& (ast.ast-node-get nested-else-box)))]
      [_ (lint-value-ladder-branch? else-branch)])))

(define (lint-if-ladder-message
  [then-branch : (& ast.AstExpr)]
  [else-branch : (& ast.AstExpr)]) : String
  (cond
    [(lint-if-ladder-guard? then-branch else-branch)
      (lint-rule-nested-if-ladder-guard-message)]
    [(lint-if-ladder-value? then-branch else-branch)
      (lint-rule-nested-if-ladder-value-message)]
    [else (lint-rule-nested-if-ladder-message)]))

;: Sentinel span for a finding whose AST node carried no source location (a
;: synthesized or in-memory expression). Parsed ladders carry the span from
;: their `AstExpr.Spanned` wrapper instead.
(define (lint-no-span) : ast.AstSourceSpan
  (ast.ast-source-span 0 0 0 0))

;: Build the nested-`if`-ladder finding for a ladder of `depth` arms whose head
;: is at `span`.
(define (lint-ladder-finding
  [then-branch : (& ast.AstExpr)]
  [else-branch : (& ast.AstExpr)]
  [depth : i64]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-if-ladder-message then-branch else-branch)
    (lint-rule-nested-if-ladder-id)
    depth
    span
    (lint-fix-unproven)))

(define (lint-nested-let-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-nested-let-id))
    (lint-rule-nested-let-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-single-begin-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-single-begin-id))
    (lint-rule-single-begin-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-return-path-chain-finding
  [depth : i64]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-return-path-chain-id))
    (lint-rule-return-path-chain-id)
    depth
    span
    (lint-fix-unproven)))

(define (lint-unit-if-guard-finding
  [then-unit : bool]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (if then-unit
      "unit guard if: unit then-branch; prefer when/unless"
      "unit guard if: unit else-branch; prefer when/unless")
    (lint-rule-unit-if-guard-id)
    1
    span
    (lint-fix-unproven)))

(define (lint-no-effect-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-no-effect-id))
    (lint-rule-no-effect-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-unreachable-code-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-unreachable-code-id))
    (lint-rule-unreachable-code-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-redundant-divergence-padding-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-redundant-divergence-padding-id))
    (lint-rule-redundant-divergence-padding-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-dead-code-finding [name : (& str)] [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy name)
    (str_cat.str-cat
      "dead code: top-level declaration "
      (string.copy name)
      " is unreachable from package entry/test roots")
    (lint-rule-dead-code-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-unused-assignment-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy name)
    (str_cat.str-cat
      "unused assignment: value assigned to "
      (string.copy name)
      " is overwritten before it is read")
    (lint-rule-unused-assignment-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-copy-on-update-struct-finding
  [name : (& str)]
  [field : String]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy name)
    (str_cat.str-cat
      "copy-on-update struct mutation: "
      (string.copy name)
      " rebuilds the same struct to change field "
      field
      "; use in-place field assignment")
    (lint-rule-copy-on-update-struct-id)
    1
    span
    (lint-fix-unproven)))

(define (lint-single-element-array-cell-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy name)
    (str_cat.str-cat
      "single-element array scalar cell: "
      (string.copy name)
      " is only read or written at index 0; prefer Box T, &mut, or returning the updated value")
    (lint-rule-single-element-array-cell-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-prefer-dynamic-array-literal-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy name)
    (str_cat.str-cat
      "hand-filled private dynamic buffer: "
      (string.copy name)
      " is initialized by consecutive array-set! calls; prefer (__tl_make-array v0 v1 ...)")
    (lint-rule-prefer-dynamic-array-literal-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-unused-variable-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy name)
    (str_cat.str-cat "unused variable: " (string.copy name) " is never used")
    (lint-rule-unused-variable-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-unused-unsafe-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-unused-unsafe-id))
    (lint-rule-unused-unsafe-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-raw-arena-op-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-message (lint-rule-raw-arena-op-id))
    (lint-rule-raw-arena-op-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-redundant-function-name-finding
  [module-name : String]
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (let
    [module-len : i64 (string.string-length module-name)]
    [name-len : i64 (string.string-length name)]
    [short-name : String
      (if (> name-len (+ module-len 1))
        (string.substring name (+ module-len 1) (- name-len (+ module-len 1)))
        (string.copy name))]
    (lint-finding-new
      (string.copy name)
      (str_cat.str-cat
        "redundant function name: "
        (string.copy name)
        " repeats module prefix "
        module-name
        "; use "
        short-name)
      (lint-rule-redundant-function-name-id)
      0
      span
      (lint-fix-unproven))))

(define (lint-name-case-ascii-lower? [c : char]) : bool
  (and (>= c 'a') (<= c 'z')))

(define (lint-name-case-ascii-upper? [c : char]) : bool
  (and (>= c 'A') (<= c 'Z')))

(define (lint-name-case-ascii-letter? [c : char]) : bool
  (or (lint-name-case-ascii-lower? c) (lint-name-case-ascii-upper? c)))

(define (lint-name-case-ascii-digit? [c : char]) : bool
  (and (>= c '0') (<= c '9')))

(define (lint-name-case-has-ascii-letter? [name : (& name str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    [index : i64 0]
    [found : bool false]
    (while (and (< index n) (not found))
      (if (lint-name-case-ascii-letter? (string.string-ref name index))
        (set! found true)
        (+= index 1)))
    found))

(define (lint-name-case-terminal-suffix-start [name : (& name str)]) : i64
  (let
    [n : i64 (string.string-length name)]
    (if (= n 0)
      0
      (let
        [last : char (string.string-ref name (- n 1))]
        (if (or (= last '?') (= last '!'))
          (- n 1)
          n)))))

(define (lint-name-case-kebab-range?
  [name : (& name str)]
  [start : i64]
  [end : i64]) : bool
  (let
    [index : i64 start]
    [segment-start : bool true]
    [ok : bool (< start end)]
    (while (and ok (< index end))
      (let
        [c : char (string.string-ref name index)]
        (cond
          [(lint-name-case-ascii-lower? c)
            (set! segment-start false)
            (+= index 1)]
          [(lint-name-case-ascii-digit? c)
            (if (= index start)
              (set! ok false)
              (begin
                (set! segment-start false)
                (+= index 1)))]
          [(= c '-')
            (if segment-start
              (set! ok false)
              (begin
                (set! segment-start true)
                (if (and
                  (< (+ index 1) end)
                  (= (string.string-ref name (+ index 1)) '>'))
                  (+= index 2)
                  (+= index 1))))]
          [else (set! ok false)])))
    (and ok (not segment-start))))

;: True for project kebab-case. Predicate/mutator suffixes and the `->`
;: conversion separator are accepted. Names without ASCII letters are operator
;: spellings and are exempt.
(define (lint-name-case-kebab? [name : String]) : bool
  (if (not (lint-name-case-has-ascii-letter? name))
    true
    (lint-name-case-kebab-range?
      name
      0
      (lint-name-case-terminal-suffix-start name))))

;: Local names use kebab-case and may carry exactly one intentional-unused `_`
;: prefix. The wildcard `_` is not a named binding and is accepted here.
(define (lint-name-case-local-kebab? [name : String]) : bool
  (if (string.eq name "_")
    true
    (if (not (lint-name-case-has-ascii-letter? name))
      true
      (let
        [n : i64 (string.string-length name)]
        [start : i64
          (if (and (> n 0) (= (string.string-ref name 0) '_'))
            1
            0)]
        (lint-name-case-kebab-range?
          name
          start
          (lint-name-case-terminal-suffix-start name))))))

;: Struct and enum names use uppercase-initial CamelCase. Acronym runs remain
;: valid; separators and non-ASCII alphanumerics are rejected.
(define (lint-name-case-upper-camel? [name : String]) : bool
  (if (not (lint-name-case-has-ascii-letter? name))
    true
    (let
      [n : i64 (string.string-length name)]
      [index : i64 1]
      [ok : bool
        (and (> n 0) (lint-name-case-ascii-upper? (string.string-ref name 0)))]
      (while (and ok (< index n))
        (let
          [c : char (string.string-ref name index)]
          (if (or
            (lint-name-case-ascii-letter? c)
            (lint-name-case-ascii-digit? c))
            (+= index 1)
            (set! ok false))))
      ok)))

;: One-letter type operands conventionally use an uppercase type variable.
;: Descriptive operands continue to use normal local kebab-case.
(define (lint-name-case-type-operand? [name : String]) : bool
  (let
    [n : i64 (string.string-length name)]
    [start : i64
      (if (and (> n 1) (= (string.string-ref name 0) '_'))
        1
        0)]
    [body-len : i64 (- n start)]
    (or
      (lint-name-case-local-kebab? (string.copy name))
      (and
        (= body-len 1)
        (lint-name-case-ascii-upper? (string.string-ref name start))))))

;: Dotted symbols in match patterns are qualified nullary variants, not local
;: binders. The parser intentionally leaves that distinction to typechecking.
(define (lint-name-case-qualified-symbol? [name : (& name str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    [index : i64 0]
    [found : bool false]
    (while (and (< index n) (not found))
      (if (= (string.string-ref name index) '.')
        (set! found true)
        (+= index 1)))
    found))

(define (lint-name-case-lower-char-string [c : char]) : String
  (if (lint-name-case-ascii-upper? c)
    (string.substring
      "abcdefghijklmnopqrstuvwxyz"
      (- (cast c : i64) (cast 'A' : i64))
      1)
    (string.substring
      "abcdefghijklmnopqrstuvwxyz"
      (- (cast c : i64) (cast 'a' : i64))
      1)))

(define (lint-name-case-upper-char-string [c : char]) : String
  (if (lint-name-case-ascii-lower? c)
    (string.substring
      "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
      (- (cast c : i64) (cast 'a' : i64))
      1)
    (string.substring
      "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
      (- (cast c : i64) (cast 'A' : i64))
      1)))

(define (lint-name-case-lower-suggestion-from
  [name : (& name str)]
  [index : i64]
  [end : i64]
  [out : String]
  [at-word-start : bool]) : String
  (if (>= index end)
    out
    (let
      [c : char (string.string-ref name index)]
      (cond
        [(lint-name-case-ascii-lower? c)
          (lint-name-case-lower-suggestion-from
            name
            (+ index 1)
            end
            (str_cat.str-cat out (string.substring name index 1))
            false)]
        [(lint-name-case-ascii-upper? c)
          (let
            [prefix : String
              (if (or at-word-start (string.eq out ""))
                out
                (str_cat.str-cat out "-"))]
            [lower : String (lint-name-case-lower-char-string c)]
            (lint-name-case-lower-suggestion-from
              name
              (+ index 1)
              end
              (str_cat.str-cat prefix lower)
              false))]
        [(lint-name-case-ascii-digit? c)
          (if at-word-start
            ""
            (lint-name-case-lower-suggestion-from
              name
              (+ index 1)
              end
              (str_cat.str-cat out (string.substring name index 1))
              false))]
        [(or (= c '_') (= c '-'))
          (if (and
            (= c '-')
            (< (+ index 1) end)
            (= (string.string-ref name (+ index 1)) '>'))
            (if at-word-start
              ""
              (lint-name-case-lower-suggestion-from
                name
                (+ index 2)
                end
                (str_cat.str-cat out "->")
                true))
            (lint-name-case-lower-suggestion-from
              name
              (+ index 1)
              end
              (if at-word-start
                out
                (str_cat.str-cat out "-"))
              true))]
        [else ""]))))

(define (lint-name-case-kebab-suggestion [name : String] [allow-unused : bool]) : String
  (let
    [n : i64 (string.string-length name)]
    [unused : bool
      (and allow-unused (> n 1) (= (string.string-ref name 0) '_'))]
    [start : i64
      (if unused
        1
        0)]
    [end : i64 (lint-name-case-terminal-suffix-start name)]
    [body : String
      (lint-name-case-lower-suggestion-from name start end "" true)]
    [suffix : String
      (if (< end n)
        (string.substring name end 1)
        "")]
    (if (string.eq body "")
      ""
      (let
        [with-unused : String
          (if unused
            (str_cat.str-cat "_" body)
            body)]
        (str_cat.str-cat with-unused suffix)))))

(define (lint-name-case-upper-camel-suggestion-from
  [name : (& name str)]
  [index : i64]
  [out : String]
  [capitalize : bool]) : String
  (if (>= index (string.string-length name))
    out
    (let
      [c : char (string.string-ref name index)]
      (cond
        [(lint-name-case-ascii-letter? c)
          (let
            [piece : String
              (if capitalize
                (lint-name-case-upper-char-string c)
                (string.substring name index 1))]
            (lint-name-case-upper-camel-suggestion-from
              name
              (+ index 1)
              (str_cat.str-cat out piece)
              false))]
        [(lint-name-case-ascii-digit? c)
          (if (string.eq out "")
            ""
            (lint-name-case-upper-camel-suggestion-from
              name
              (+ index 1)
              (str_cat.str-cat out (string.substring name index 1))
              false))]
        [(or (= c '-') (= c '_'))
          (lint-name-case-upper-camel-suggestion-from name (+ index 1) out true)]
        [else ""]))))

(define (lint-name-case-upper-camel-suggestion [name : String]) : String
  (lint-name-case-upper-camel-suggestion-from name 0 "" true))

(define (lint-name-case-message
  [base : String]
  [name : (& str)]
  [suggested : String]) : String
  (let
    [suffix : String
      (if (string.eq suggested "")
        "`"
        (let
          [closed : String (str_cat.str-cat suggested "`")]
          (str_cat.str-cat "`; consider `" closed)))]
    [with-name : String (str_cat.str-cat (string.copy name) suffix)]
    [detail : String (str_cat.str-cat ": `" with-name)]
    (str_cat.str-cat base detail)))

(define (lint-name-case-finding
  [name : (& str)]
  [rule-id : String]
  [suggested : String]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy name)
    (lint-name-case-message (lint-rule-message rule-id) name suggested)
    rule-id
    0
    span
    (lint-fix-unproven)))

(define (lint-global-name-case-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-name-case-finding
    name
    (lint-rule-global-name-case-id)
    (lint-name-case-kebab-suggestion (string.copy name) false)
    span))

(define (lint-function-name-case-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-name-case-finding
    name
    (lint-rule-function-name-case-id)
    (lint-name-case-kebab-suggestion (string.copy name) false)
    span))

(define (lint-local-name-case-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-name-case-finding
    name
    (lint-rule-local-name-case-id)
    (lint-name-case-kebab-suggestion (string.copy name) true)
    span))

(define (lint-type-name-case-finding
  [name : (& str)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-name-case-finding
    name
    (lint-rule-type-name-case-id)
    (lint-name-case-upper-camel-suggestion (string.copy name))
    span))

(define (lint-no-effect-span-id [id : i64]) : ast.AstSourceSpan
  (match (ast.ast-expr-view-span id)
    [(No) (lint-no-span)]
    [(Some span) span]))

(define (lint-terminal-callee-name? [text : (& str)]) : bool
  (or
    (string.eq text "panic")
    (string.eq text "error")
    (string.eq text "io.panic")
    (string.eq text "io.error")
    (string.eq text "stdlib.io.panic")
    (string.eq text "stdlib.io.error")
    (string.eq text "stdlib/io.panic")
    (string.eq text "stdlib/io.error")))

(define (lint-terminal-callee? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _)
      (lint-terminal-callee? (& (ast.ast-node-get inner-box)))]
    [(Var name) (lint-terminal-callee-name? (ci.intern-str name))]
    [_ false]))

(define (lint-terminal-expr? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(or (Spanned inner-box _) (Ann inner-box _) (Cast inner-box _))
      (lint-terminal-expr? (& (ast.ast-node-get inner-box)))]
    [(Return _) true]
    [_ (lint-diverging-call-expr? expr)]))

(define (lint-diverging-call-expr? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(or (Spanned inner-box _) (Ann inner-box _) (Cast inner-box _))
      (lint-diverging-call-expr? (& (ast.ast-node-get inner-box)))]
    [(Call func-box _) (lint-terminal-callee? (& (ast.ast-node-get func-box)))]
    [_ false]))

(define (lint-add-redundant-divergence-padding
  [head-id : i64]
  [more? : bool]
  [acc : LintFindings]) : LintFindings
  (if (and more? (lint-diverging-call-expr? (& (ast.ast-node-get head-id))))
    (lint-findings-add
      (lint-redundant-divergence-padding-finding
        (lint-no-effect-span-id head-id))
      acc)
    acc))

(define (lint-no-effect-pure-binop? [op : (& ast.AstBinOp)]) : bool
  (match op
    ;; These operators can intentionally trap, so keep the syntactic rule
    ;; conservative until typed/effect metadata can prove safety.
    [(or (Div) (Mod) (Shl) (Shr)) false]
    [_ true]))

(define (lint-no-effect-pure-expr? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(or (Spanned inner-box _) (Unary _ inner-box) (Ann inner-box _)
         (Cast inner-box _))
      (lint-no-effect-pure-expr? (& (ast.ast-node-get inner-box)))]
    [(Literal (Unit)) false]
    [(or (Literal _) (Var _) (TypeLiteral _) (PtrNull _)) true]
    [(Binary op left-box right-box)
      (and
        (lint-no-effect-pure-binop? op)
        (lint-no-effect-pure-expr? (& (ast.ast-node-get left-box)))
        (lint-no-effect-pure-expr? (& (ast.ast-node-get right-box))))]
    [_ false]))

(define (lint-deprecated-string-concat-name? [name : (& name str)]) : bool
  (or
    (string.eq name "string-append")
    (string.eq name "string.append")
    (string.eq name "string-concat")
    (string.eq name "string.concat")
    (string.eq name "string.concat3")
    (string.eq name "string.concat4")
    (string.eq name "string.concat5")))

(define (lint-deprecated-string-concat-loop-form? [name : (& name str)]) : bool
  (or
    (string.eq name "while")
    (string.eq name "foreach")
    (string.eq name "foreach-active")
    (string.eq name "spmd-reduce")
    (string.eq name "spmd-scan")
    (string.eq name "spmd-shuffle")))

(define (lint-deprecated-string-concat-depth [in-loop : bool] [in-chain : bool]) : i64
  (if in-loop
    2
    (if in-chain
      1
      0)))

(define (lint-deprecated-string-concat-finding
  [in-loop : bool]
  [in-chain : bool]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (if in-loop
      "deprecated string concatenation in loop: use text_buf for incremental building"
      (if in-chain
        "deprecated string concatenation chain: use one str-cat call for fixed arity"
        (lint-rule-message (lint-rule-deprecated-string-concat-id))))
    (lint-rule-deprecated-string-concat-id)
    (lint-deprecated-string-concat-depth in-loop in-chain)
    span
    (lint-fix-unproven)))

(define (lint-and-or-op-name [name : (& str)]) : String
  (if (or
    (string.eq name "and")
    (string.eq name "core/and")
    (string.eq name "core.and")
    (string.eq name "stdlib.core_macros.and"))
    "and"
    (if (or
      (string.eq name "or")
      (string.eq name "core/or")
      (string.eq name "core.or")
      (string.eq name "stdlib.core_macros.or"))
      "or"
      "")))

(define (lint-and-or-func-op [func : (& ast.AstExpr)]) : String
  (match func
    [(Spanned inner-box _)
      (lint-and-or-func-op (& (ast.ast-node-get inner-box)))]
    [(Var name) (lint-and-or-op-name (ci.intern-str name))]
    [_ ""]))

(define (lint-transitional-core-macro-bare-name [name : (& name str)]) : String
  (cond
    [(string.eq name "core.when") "when"]
    [(string.eq name "core.unless") "unless"]
    [(string.eq name "core.and") "and"]
    [(string.eq name "core.or") "or"]
    [(string.eq name "core.cond") "cond"]
    [else ""]))

(define (lint-transitional-core-macro-qualified-name [func : (& ast.AstExpr)]) : String
  (match func
    [(Spanned inner-box _)
      (lint-transitional-core-macro-qualified-name
        (& (ast.ast-node-get inner-box)))]
    [(Var name)
      (let
        [text : String (ci.intern-str name)]
        (if (string.eq (lint-transitional-core-macro-bare-name text) "")
          ""
          text))]
    [_ ""]))

(define (lint-transitional-core-macro-finding
  [qualified : String]
  [bare : String]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (str_cat.str-cat
      "transitional core macro qualifier: use "
      bare
      " instead of "
      qualified)
    (lint-rule-transitional-core-macro-qualifier-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-transitional-core-macro-add
  [func : (& ast.AstExpr)]
  [span : ast.AstSourceSpan]
  [acc : LintFindings]) : LintFindings
  (let
    [qualified : String (lint-transitional-core-macro-qualified-name func)]
    [bare : String (lint-transitional-core-macro-bare-name qualified)]
    (if (string.eq bare "")
      acc
      (lint-findings-add
        (lint-transitional-core-macro-finding qualified bare span)
        acc))))

(define (lint-str-cat-func? [func : (& ast.AstExpr)]) : bool
  (match func
    [(Spanned inner-box _)
      (lint-str-cat-func? (& (ast.ast-node-get inner-box)))]
    [(Var name) (string.eq (ci.intern-str name) "str-cat")]
    [_ false]))

(define (lint-literal-render [lit : ast.AstLiteral]) : String
  (match lit
    [(Int value text)
      (if (> (string.string-length text) 0)
        text
        (string.int->string value))]
    [(Float value) value]
    [(Bool value)
      (if value
        "true"
        "false")]
    [(String string-id) (str_cat.str-cat "\"" (ci.intern-str string-id) "\"")]
    [(Unit) "unit"]
    [_ "<expr>"]))

(define (lint-bin-op-render [op : (& ast.AstBinOp)]) : String
  (match op
    [(Add) "+"]
    [(Sub) "-"]
    [(Mul) "*"]
    [(Div) "/"]
    [(Mod) "%"]
    [(Eq) "="]
    [(Ne) "!="]
    [(Lt) "<"]
    [(Le) "<="]
    [(Gt) ">"]
    [(Ge) ">="]
    [(And) "and"]
    [(Or) "or"]
    [(BitAnd) "bit-and"]
    [(BitOr) "bit-or"]
    [(BitXor) "bit-xor"]
    [(Shl) "shl"]
    [(Shr) "shr"]))

(define (lint-un-op-render [op : (& ast.AstUnOp)]) : String
  (match op
    [(Neg) "-"]
    [(Not) "not"]
    [(BitNot) "bit-not"]))

(define (lint-render-args-join [head : String] [tail : String]) : String
  (if (string.eq tail "")
    head
    (str_cat.str-cat head " " tail)))

(define (lint-expr-list-render-at [exprs : (& ast.AstExprList)] [index : i64]) : String
  (if (>= index exprs.len)
    ""
    (lint-render-args-join
      (lint-expr-render
        (& (ast.ast-node-get (ast.ast-expr-list-get exprs index 0))))
      (lint-expr-list-render-at exprs (+ index 1)))))

(define (lint-parenthesized-call-render [callee : String] [args : String]) : String
  (if (string.eq args "")
    (str_cat.str-cat "(" callee ")")
    (str_cat.str-cat "(" callee " " args ")")))

(define (lint-expr-render [expr : (& ast.AstExpr)]) : String
  (match expr
    [(Spanned inner-box _) (lint-expr-render (& (ast.ast-node-get inner-box)))]
    [(Var name) (ci.intern-str name)]
    [(Literal lit) (lint-literal-render (ast.clone-ast-literal lit))]
    [(Call func-box args)
      (lint-parenthesized-call-render
        (lint-expr-render (& (ast.ast-node-get func-box)))
        (lint-expr-list-render-at args 0))]
    [(Binary op left-box right-box)
      (lint-parenthesized-call-render
        (lint-bin-op-render op)
        (lint-render-args-join
          (lint-expr-render (& (ast.ast-node-get left-box)))
          (lint-expr-render (& (ast.ast-node-get right-box)))))]
    [(Unary op inner-box)
      (lint-parenthesized-call-render
        (lint-un-op-render op)
        (lint-expr-render (& (ast.ast-node-get inner-box))))]
    [_ "<expr>"]))

(define (lint-and-or-call-kind? [op : (& str)] [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _)
      (lint-and-or-call-kind? op (& (ast.ast-node-get inner-box)))]
    [(Call func-box _)
      (string.eq (lint-and-or-func-op (& (ast.ast-node-get func-box))) op)]
    [_ false]))

(define (lint-and-or-args-have-kind?
  [op : (& str)]
  [args : (& ast.AstExprList)]) : bool
  (for [index (iterator.range 0 args.len)]
    (when
      (lint-and-or-call-kind?
        op
        (& (ast.ast-node-get (ast.ast-expr-list-get args index 0))))
      (return true)))
  false)

(define (lint-str-cat-call? [expr : (& ast.AstExpr)]) : bool
  (match expr
    [(Spanned inner-box _)
      (lint-str-cat-call? (& (ast.ast-node-get inner-box)))]
    [(Call func-box _) (lint-str-cat-func? (& (ast.ast-node-get func-box)))]
    [_ false]))

(define (lint-str-cat-args-have-nested? [args : (& ast.AstExprList)]) : bool
  (for [index (iterator.range 0 args.len)]
    (when
      (lint-str-cat-call?
        (& (ast.ast-node-get (ast.ast-expr-list-get args index 0))))
      (return true)))
  false)

(define (lint-cascading-and-or-flat-arg-render
  [op : (& str)]
  [expr : (& ast.AstExpr)]) : String
  (match expr
    [(Spanned inner-box _)
      (lint-cascading-and-or-flat-arg-render
        op
        (& (ast.ast-node-get inner-box)))]
    [(Call func-box args)
      (if (string.eq (lint-and-or-func-op (& (ast.ast-node-get func-box))) op)
        (lint-cascading-and-or-flat-args-render-at op args 0)
        (lint-expr-render expr))]
    [_ (lint-expr-render expr)]))

(define (lint-cascading-and-or-flat-args-render-at
  [op : (& str)]
  [args : (& ast.AstExprList)]
  [index : i64]) : String
  (if (>= index args.len)
    ""
    (lint-render-args-join
      (lint-cascading-and-or-flat-arg-render
        op
        (& (ast.ast-node-get (ast.ast-expr-list-get args index 0))))
      (lint-cascading-and-or-flat-args-render-at op args (+ index 1)))))

(define (lint-cascading-and-or-flat-arg-count
  [op : (& str)]
  [expr : (& ast.AstExpr)]) : i64
  (match expr
    [(Spanned inner-box _)
      (lint-cascading-and-or-flat-arg-count op (& (ast.ast-node-get inner-box)))]
    [(Call func-box args)
      (if (string.eq (lint-and-or-func-op (& (ast.ast-node-get func-box))) op)
        (lint-cascading-and-or-flat-arg-count-list op args)
        1)]
    [_ 1]))

(define (lint-cascading-and-or-flat-arg-count-list
  [op : (& str)]
  [args : (& ast.AstExprList)]) : i64
  (let
    [total : i64 0]
    (for [index (iterator.range 0 args.len)]
      (set!
        total
        (+
          total
          (lint-cascading-and-or-flat-arg-count
            op
            (& (ast.ast-node-get (ast.ast-expr-list-get args index 0)))))))
    total))

(define (lint-cascading-and-or-finding
  [op : (& str)]
  [callee : String]
  [args : (& ast.AstExprList)]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (str_cat.str-cat
      "cascading "
      (string.copy op)
      ": prefer flat n-ary form "
      (lint-parenthesized-call-render
        callee
        (lint-cascading-and-or-flat-args-render-at op args 0)))
    (lint-rule-cascading-and-or-id)
    (lint-cascading-and-or-flat-arg-count-list op args)
    span
    (lint-fix-unproven)))

(define (lint-nested-str-cat-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-nested-str-cat-message)
    (lint-rule-nested-str-cat-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-deprecated-string-concat-token-span
  [tok : (& tok token.SpannedToken)]
  [name : (& str)]) : ast.AstSourceSpan
  (ast.ast-source-span
    (token.spanned-token-line tok)
    (token.spanned-token-col tok)
    (token.spanned-token-line tok)
    (+ (token.spanned-token-col tok) (string.string-length name))))

(define (lint-deprecated-string-concat-scan
  [source : (& str)]
  [acc : LintFindings]) : LintFindings
  (match (lexer.spanned-result source)
    [(Err _) acc]
    [(Ok toks)
      (let
        [i : i64 0]
        [done : bool false]
        [depth : i64 0]
        [loop-depth : i64 0]
        [concat-depth : i64 0]
        [stack-cap : i64 (+ (string.string-length source) 2)]
        [loop-stack : (__tl_dyn-array bool) (__tl_make-array bool stack-cap)]
        [concat-stack : (__tl_dyn-array bool) (__tl_make-array bool stack-cap)]
        [findings : LintFindings acc]
        (while (not done)
          (let
            [tag : i64 (lint-token-tag-at (& toks) i)]
            (cond
              [(= tag (token.tag-end)) (set! done true)]
              [(= tag (token.tag-lparen))
                (let
                  [name : String (lint-token-name-at (& toks) (+ i 1))]
                  [is-loop : bool
                    (lint-deprecated-string-concat-loop-form? name)]
                  [is-concat : bool (lint-deprecated-string-concat-name? name)]
                  (+= depth 1)
                  (set! (array-ref loop-stack depth) is-loop)
                  (set! (array-ref concat-stack depth) is-concat)
                  (if is-concat
                    (set!
                      findings
                      (lint-findings-add
                        (lint-deprecated-string-concat-finding
                          (> loop-depth 0)
                          (> concat-depth 0)
                          (lint-deprecated-string-concat-token-span
                            (& (array-ref toks (+ i 1)))
                            name))
                        findings))
                    unit)
                  (if is-loop
                    (+= loop-depth 1)
                    unit)
                  (if is-concat
                    (+= concat-depth 1)
                    unit))]
              [(= tag (token.tag-rparen))
                (when
                  (> depth 0)
                  (when (array-ref loop-stack depth) (-= loop-depth 1))
                  (when (array-ref concat-stack depth) (-= concat-depth 1))
                  (-= depth 1))]
              [else unit]))
          (+= i 1))
        findings)]))

;; ---- redundant-begin ----
;;
;; A `(begin ...)` of two or more forms written directly in a position that
;; already evaluates a body sequence (a let/define/lambda/while/... body, or a
;; match or cond arm body) can be spliced into that sequence. The rule reads
;; the token stream, so it sees exactly the source forms: a body sequence the
;; parser builds is never mistaken for a written `begin`. A begin under a quote
;; or directly behind a reader prefix, one with a bracket form or a `(cfg ...)`
;; form, and one projected with `.field` stay as written. A cfg form makes the
;; body depend on the configuration: spliced into a `let`, the body can shrink
;; to a lone `let` once cfg drops the rest, which `nested-let` rejects.
;;
;; `when`, `unless` and `while` check every body form as `unit`, while `begin`
;; discards its non-final values, and this rule has no types. Under them it
;; only reports a begin whose forms the splice exposes to that check (every
;; form but the last, through nested begins that may be spliced too) are
;; syntactically unit: `set!`, `while`, `when`, `unless`, `for`, `unit`, and
;; `begin`/`let`/`unsafe`/`if` ending in those. Every other body position here
;; (let, define, lambda, unsafe, for, in-arena, with-arena, with-escape,
;; with-scratch, with, test, defmacro, match and cond arms) discards non-final
;; values like `begin` does, so a splice there never meets a unit check.
;: Child position from which a form headed by `head` evaluates a body
;: sequence, or -1. `nested` is false for a top-level form, where `unsafe` and
;: `begin` wrap declarations and where alone `(test name body...)` is a test
;: rather than a call; `function` says whether a `define` declares a function.
(define (lint-redundant-begin-body-start
  [head : (& head str)]
  [nested : bool]
  [function : bool]) : i64
  (cond
    [(or
        (string.eq head "let")
        (string.eq head "for")
        (string.eq head "with-scratch"))
      1]
    [(or (string.eq head "unsafe") (string.eq head "begin"))
      (if nested
        1
        -1)]
    [(or
        (string.eq head "while")
        (string.eq head "when")
        (string.eq head "unless")
        (string.eq head "lambda")
        (string.eq head "in-arena")
        (string.eq head "with-arena")
        (string.eq head "with-escape")
        (string.eq head "with"))
      2]
    [(string.eq head "test")
      (if nested
        -1
        2)]
    [(string.eq head "define")
      (if function
        2
        -1)]
    [(string.eq head "defmacro") 4]
    [else -1]))

(define (lint-redundant-begin-unit-guard? [head : (& head str)]) : bool
  (or
    (string.eq head "when")
    (string.eq head "unless")
    (string.eq head "while")))

(define (lint-token-tag-at
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [index : i64]) : i64
  (token.tag-ref (token.spanned-token-token-ref (& (array-ref toks index)))))

(define (lint-token-name-at
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [index : i64]) : String
  (if (= (lint-token-tag-at toks index) (token.tag-sym))
    (ci.intern-id-str
      (token.sym-id (token.spanned-token-token-ref (& (array-ref toks index)))))
    ""))

(define (lint-token-line-at
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [index : i64]) : i64
  (token.spanned-token-line (& (array-ref toks index))))

(define (lint-token-col-at
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [index : i64]) : i64
  (token.spanned-token-col (& (array-ref toks index))))

(define (lint-token-prefix-tag? [tag : i64]) : bool
  (or
    (= tag (token.tag-quote))
    (= tag (token.tag-backtick))
    (= tag (token.tag-comma))
    (= tag (token.tag-comma-at))))

;; Mark the 1-based lines of every top-level form that holds a `(cfg ...)`
;; form, read from the file's tokens: the parsed program keeps only the
;; selected branch of a `cfg` form and no trace of the form itself, so an edit
;; there is checked for one target only.
(define (lint-cfg-lines [source : (& source str)]) : (__tl_dyn-array bool)
  (let
    [lines : (__tl_dyn-array bool)
      (__tl_make-array
        bool
        (+ (array-length (source_text.source-text-line-starts source)) 2))]
    (when
      (string.contains source "(cfg")
      (match (lexer.spanned-result source)
        [(Ok toks)
          (let
            [depth : i64 0]
            [first : i64 0]
            [cfg? : bool false]
            [index : i64 0]
            (while (and
              (< index (array-length toks))
              (!= (lint-token-tag-at (& toks) index) (token.tag-end)))
              (let
                [tag : i64 (lint-token-tag-at (& toks) index)]
                (cond
                  [(lint-token-open-tag? tag)
                    (when
                      (= depth 0)
                      (set! first (lint-token-line-at (& toks) index))
                      (set! cfg? false))
                    (when
                      (and
                        (= tag (token.tag-lparen))
                        (string.eq
                          (lint-token-name-at (& toks) (+ index 1))
                          "cfg"))
                      (set! cfg? true))
                    (+= depth 1)]
                  [(and (lint-token-close-tag? tag) (> depth 0))
                    (-= depth 1)
                    (when
                      (and (= depth 0) cfg?)
                      (for [line
                        (iterator.range
                          first
                          (+ (lint-token-line-at (& toks) index) 1))]
                        (when
                          (and (>= line 0) (< line (array-length lines)))
                          (set! (array-ref lines line) true))))]
                  [else unit]))
              (+= index 1)))]
        [(Err _) unit]))
    lines))

(define (lint-token-open-tag? [tag : i64]) : bool
  (or (= tag (token.tag-lparen)) (= tag (token.tag-lbracket))))

(define (lint-token-close-tag? [tag : i64]) : bool
  (or (= tag (token.tag-rparen)) (= tag (token.tag-rbracket))))

;: Matching close token of every open token, or -1 when it has none.
(define (lint-token-close-indexes
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [count : i64]) : (__tl_dyn-array i64)
  (let
    [close-of : (__tl_dyn-array i64) (__tl_make-array i64 (+ count 1))]
    [stack : (__tl_dyn-array i64) (__tl_make-array i64 (+ count 1))]
    [depth : i64 0]
    (for [index (iterator.range 0 (+ count 1))]
      (let
        [tag : i64 (lint-token-tag-at toks index)]
        (set! (array-ref close-of index) -1)
        (cond
          [(lint-token-open-tag? tag)
            (set! (array-ref stack depth) index)
            (+= depth 1)]
          [(and (lint-token-close-tag? tag) (> depth 0))
            (-= depth 1)
            (set! (array-ref close-of (array-ref stack depth)) index)]
          [else unit])))
    close-of))

;: Index just past the form at `index`, reader prefixes included.
(define (lint-token-form-end
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [close-of : (& close-of (__tl_dyn-array i64))]
  [index : i64]) : i64
  (let
    [at : i64 index]
    (while (lint-token-prefix-tag? (lint-token-tag-at toks at))
      (+= at 1))
    (cond
      [(and
          (lint-token-open-tag? (lint-token-tag-at toks at))
          (>= (array-ref close-of at) 0))
        (+ (array-ref close-of at) 1)]
      [(= (lint-token-tag-at toks at) (token.tag-end)) at]
      [else (+ at 1)])))

;: Start of the last child form of the list opened at `open`, or -1 when the
;: list has no form after its head.
(define (lint-token-last-child
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [close-of : (& close-of (__tl_dyn-array i64))]
  [open : i64]) : i64
  (let
    [close : i64 (array-ref close-of open)]
    [at : i64 (lint-token-form-end toks close-of (+ open 1))]
    [last : i64 -1]
    (while (< at close)
      (set! last at)
      (set! at (lint-token-form-end toks close-of at)))
    last))

(define (lint-token-paren-head
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [index : i64]) : String
  (if (= (lint-token-tag-at toks index) (token.tag-lparen))
    (lint-token-name-at toks (+ index 1))
    ""))

;: Whether the form at `index` is syntactically unit-valued.
(define (lint-redundant-begin-unit-form?
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [close-of : (& close-of (__tl_dyn-array i64))]
  [index : i64]) : bool
  (let
    [head : String (lint-token-paren-head toks index)]
    (cond
      [(= (lint-token-tag-at toks index) (token.tag-sym))
        (string.eq (lint-token-name-at toks index) "unit")]
      [(or
          (string.eq head "set!")
          (string.eq head "while")
          (string.eq head "when")
          (string.eq head "unless")
          (string.eq head "for"))
        true]
      [(or
          (string.eq head "begin")
          (string.eq head "let")
          (string.eq head "unsafe"))
        (let
          [last : i64 (lint-token-last-child toks close-of index)]
          (and (>= last 0) (lint-redundant-begin-unit-form? toks close-of last)))]
      [(string.eq head "if")
        (let
          [then-at : i64 (lint-token-form-end toks close-of (+ index 2))]
          [else-at : i64 (lint-token-form-end toks close-of then-at)]
          (and
            (=
              (lint-token-form-end toks close-of else-at)
              (array-ref close-of index))
            (lint-redundant-begin-unit-form? toks close-of then-at)
            (lint-redundant-begin-unit-form? toks close-of else-at)))]
      [else false])))

;: Under `when`/`unless`/`while`, splicing the begin at `open` (and any begin nested
;: directly in it) exposes its forms to the unit check: every form except the
;: very last must be syntactically unit, and none may carry a reader prefix.
(define (lint-redundant-begin-unit-safe?
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [close-of : (& close-of (__tl_dyn-array i64))]
  [open : i64]
  [final : bool]) : bool
  (let
    [close : i64 (array-ref close-of open)]
    [at : i64 (lint-token-form-end toks close-of (+ open 1))]
    [ok : bool true]
    (while (and ok (< at close))
      (let
        [next : i64 (lint-token-form-end toks close-of at)]
        [last : bool (and final (= next close))]
        (set!
          ok
          (cond
            [(lint-token-prefix-tag? (lint-token-tag-at toks at)) false]
            [(string.eq (lint-token-paren-head toks at) "begin")
              (lint-redundant-begin-unit-safe? toks close-of at last)]
            [last true]
            [else (lint-redundant-begin-unit-form? toks close-of at)]))
        (set! at next)))
    ok))

;: Whether the begin opened at `open` has at least two forms and no bracket
;: or `(cfg ...)` form among them.
(define (lint-redundant-begin-spliceable?
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [close-of : (& close-of (__tl_dyn-array i64))]
  [open : i64]) : bool
  (let
    [close : i64 (array-ref close-of open)]
    [at : i64 (lint-token-form-end toks close-of (+ open 1))]
    [count : i64 0]
    [ok : bool true]
    (while (and ok (< at close))
      (when
        (or
          (= (lint-token-tag-at toks at) (token.tag-lbracket))
          (string.eq (lint-token-paren-head toks at) "cfg"))
        (set! ok false))
      (+= count 1)
      (set! at (lint-token-form-end toks close-of at)))
    (and ok (>= count 2))))

;: A `.field` projection written directly after the close token at `close`.
(define (lint-token-projected?
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [close : i64]) : bool
  (let
    [name : String (lint-token-name-at toks (+ close 1))]
    (and
      (> (string.string-length name) 0)
      (= (string.string-ref name 0) '.')
      (= (lint-token-line-at toks (+ close 1)) (lint-token-line-at toks close))
      (=
        (lint-token-col-at toks (+ close 1))
        (+ (lint-token-col-at toks close) 1)))))

(define (lint-redundant-begin-delete
  [start-line : i64]
  [start-col : i64]
  [end-line : i64]
  [end-col : i64]) : cdiag.CompilerDiagnosticTextEdit
  (cdiag.compiler-diagnostic-text-edit-new
    (cdiag.CompilerDiagnosticSpan "" start-line start-col end-line end-col)
    ""))

;: The machine-applicable fix deletes the matching `)` and `(begin` with the
;: blanks after it, or the whole line when `(begin` stands alone on it.
;: Re-indenting the result is left to `fmt`.
(define (lint-redundant-begin-finding
  [source : (& source str)]
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [open : i64]
  [close : i64]) : LintFinding
  (let
    [line : i64 (lint-token-line-at toks open)]
    [col : i64 (lint-token-col-at toks open)]
    [head-line : i64 (lint-token-line-at toks (+ open 1))]
    [head-end : i64 (+ (lint-token-col-at toks (+ open 1)) 5)]
    [source-len : i64 (string.string-length source)]
    [line-start : i64 (source_text.source-text-line-start line-starts line)]
    [after : i64
      (+
        (source_text.source-text-line-start line-starts head-line)
        (- head-end 1))]
    [blank-end : i64 after]
    [close-line : i64 (lint-token-line-at toks close)]
    [close-col : i64 (lint-token-col-at toks close)]
    [edits : (__tl_dyn-array cdiag.CompilerDiagnosticTextEdit)
      (__tl_make-array cdiag.CompilerDiagnosticTextEdit 2)]
    (while (and
      (< blank-end source-len)
      (or
        (= (string.string-ref source blank-end) ' ')
        (= (string.string-ref source blank-end) '\t')))
      (+= blank-end 1))
    (set!
      (array-ref edits 0)
      (if (and
        (= line head-line)
        (lint-source-blank-range? source line-start (+ line-start (- col 1)))
        (< blank-end source-len)
        (or
          (= (string.string-ref source blank-end) '\n')
          (and
            (= (string.string-ref source blank-end) '\r')
            (< (+ blank-end 1) source-len)
            (= (string.string-ref source (+ blank-end 1)) '\n'))))
        (lint-redundant-begin-delete line 1 (+ line 1) 1)
        (lint-redundant-begin-delete
          line
          col
          head-line
          (+ head-end (- blank-end after)))))
    (set!
      (array-ref edits 1)
      (lint-redundant-begin-delete
        close-line
        close-col
        close-line
        (+ close-col 1)))
    (lint-finding-new
      ""
      (lint-rule-redundant-begin-message)
      (lint-rule-redundant-begin-id)
      0
      (ast.ast-source-span line col head-line head-end)
      (LintFixAvailable
        (cdiag.compiler-diagnostic-fix-new
          "splice the begin forms into the enclosing body"
          CompilerDiagnosticMachineApplicable
          (cdiag.CompilerDiagnosticTextEditSeq edits 2))))))

(define (lint-source-blank-range?
  [source : (& source str)]
  [start : i64]
  [end : i64]) : bool
  (let
    [at : i64 start]
    (while (and
      (< at end)
      (or
        (= (string.string-ref source at) ' ')
        (= (string.string-ref source at) '\t')))
      (+= at 1))
    (>= at end)))

;: Whether the begin opened at `open`, child `position` of the frame at
;: `depth`, sits in a body sequence that it can be spliced into.
(define (lint-redundant-begin-context?
  [toks : (& toks (__tl_dyn-array token.SpannedToken))]
  [close-of : (& close-of (__tl_dyn-array i64))]
  [open : i64]
  [position : i64]
  [depth : i64]
  [frame-open : (& frame-open (__tl_dyn-array i64))]
  [frame-head : (& frame-head (__tl_dyn-array String))]
  [frame-position : (& frame-position (__tl_dyn-array i64))]) : bool
  (let
    [parent : i64 (array-ref frame-open depth)]
    (and
      (lint-redundant-begin-spliceable? toks close-of open)
      (not (lint-token-projected? toks (array-ref close-of open)))
      (if (= (lint-token-tag-at toks parent) (token.tag-lbracket))
        (let
          [arm-of : String
            (if (> depth 1)
              (string.copy (& (array-ref frame-head (- depth 1))))
              "")]
          [arm-position : i64 (array-ref frame-position depth)]
          (and
            (>= position 1)
            (or
              (and (string.eq arm-of "match") (>= arm-position 2))
              (and (string.eq arm-of "cond") (>= arm-position 1)))))
        (let
          [head : String (string.copy (& (array-ref frame-head depth)))]
          [start : i64
            (lint-redundant-begin-body-start
              (& head)
              (> depth 1)
              (= (lint-token-tag-at toks (+ parent 2)) (token.tag-lparen)))]
          (and
            (>= start 0)
            (>= position start)
            (or
              (not (lint-redundant-begin-unit-guard? (& head)))
              (lint-redundant-begin-unit-safe? toks close-of open true))))))))

;: Report every redundant `(begin ...)` in `source`, as described above.
(define (lint-redundant-begin-scan [source : (& str)] [acc : LintFindings]) : LintFindings
  (match (lexer.spanned-result source)
    [(Err _) acc]
    [(Ok toks)
      (let
        [count : i64 0]
        (while (!= (lint-token-tag-at (& toks) count) (token.tag-end))
          (+= count 1))
        (let
          [close-of : (__tl_dyn-array i64)
            (lint-token-close-indexes (& toks) count)]
          [line-starts : (__tl_dyn-array i64)
            (source_text.source-text-line-starts source)]
          [frames : i64 (+ count 2)]
          ;; Open frames: the open token, its head name, the children seen
          ;; so far, its child position in the enclosing frame, and whether
          ;; it is quoted data. Frame 0 is the top level.
          [frame-open : (__tl_dyn-array i64) (__tl_make-array i64 frames)]
          [frame-head : (__tl_dyn-array String) (__tl_make-array String frames)]
          [frame-count : (__tl_dyn-array i64) (__tl_make-array i64 frames)]
          [frame-position : (__tl_dyn-array i64) (__tl_make-array i64 frames)]
          [frame-quoted : (__tl_dyn-array bool) (__tl_make-array bool frames)]
          [depth : i64 0]
          [prefix : i64 0]
          [findings : LintFindings acc]
          (set! (array-ref frame-open 0) -1)
          (set! (array-ref frame-head 0) "")
          (set! (array-ref frame-count 0) 0)
          (set! (array-ref frame-position 0) 0)
          (set! (array-ref frame-quoted 0) false)
          (for [index (iterator.range 0 count)]
            (let
              [tag : i64 (lint-token-tag-at (& toks) index)]
              (cond
                [(lint-token-prefix-tag? tag) (set! prefix tag)]
                [(and
                    (lint-token-open-tag? tag)
                    (>= (array-ref close-of index) 0))
                  (let
                    [position : i64 (array-ref frame-count depth)]
                    [head : String (lint-token-paren-head (& toks) index)]
                    [quoted : bool
                      (or
                        (array-ref frame-quoted depth)
                        (= prefix (token.tag-quote))
                        (string.eq head "quote"))]
                    (set! (array-ref frame-count depth) (+ position 1))
                    (when
                      (and
                        (string.eq head "begin")
                        (not quoted)
                        (= prefix 0)
                        (> depth 0)
                        (lint-redundant-begin-context?
                          (& toks)
                          (& close-of)
                          index
                          position
                          depth
                          (& frame-open)
                          (& frame-head)
                          (& frame-position)))
                      (set!
                        findings
                        (lint-findings-add
                          (lint-redundant-begin-finding
                            source
                            (& line-starts)
                            (& toks)
                            index
                            (array-ref close-of index))
                          findings)))
                    (+= depth 1)
                    (set! (array-ref frame-open depth) index)
                    (set! (array-ref frame-head depth) head)
                    (set! (array-ref frame-count depth) 0)
                    (set! (array-ref frame-position depth) position)
                    (set! (array-ref frame-quoted depth) quoted)
                    (set! prefix 0))]
                [(lint-token-close-tag? tag) (when (> depth 0) (-= depth 1))]
                [else
                  (set!
                    (array-ref frame-count depth)
                    (+ (array-ref frame-count depth) 1))
                  (set! prefix 0)])))
          findings))]))

(define (lint-name-qualified-by-separator?
  [name : (& name str)]
  [qualifier : (& qualifier str)]
  [separator : char]) : bool
  (let
    [name-len : i64 (string.string-length name)]
    [qualifier-len : i64 (string.string-length qualifier)]
    (cond
      [(<= qualifier-len 0) false]
      [(<= name-len qualifier-len) false]
      [(not (source_text.starts-with? name qualifier)) false]
      [else (= (string.string-ref name qualifier-len) separator)])))

(define (lint-name-qualified-by?
  [name : (& name str)]
  [qualifier : (& qualifier str)]) : bool
  (if (lint-name-qualified-by-separator? name qualifier '.')
    true
    (lint-name-qualified-by-separator? name qualifier '/')))

;; The import the unused-import rule looks for. A reference uses it when it
;; is qualified by the import's alias or by its full module name. A selected
;; item (`bare`) is bound unqualified, so a bare reference to its alias is a
;; use too; a module alias is never a value, so its bare spelling is not.
(defstruct LintImportRef
  (alias String)
  (module-name String)
  (bare bool))

(define (lint-name-uses-import?
  [name : (& str)]
  [import-ref : (& import-ref LintImportRef)]) : bool
  (or
    (and import-ref.bare (string.eq name import-ref.alias))
    (lint-name-qualified-by? name import-ref.alias)
    (lint-name-qualified-by? name import-ref.module-name)))

(define (lint-name-id-uses-import?
  [name : i64]
  [import-ref : (& import-ref LintImportRef)]) : bool
  (lint-name-uses-import? (ci.intern-str name) import-ref))

(define (lint-expr-list-has-call? [exprs : (& exprs ast.AstExprList)]) : bool
  (let
    [found : bool false]
    (for [index (iterator.range 0 exprs.len)]
      (when
        (lint-expr-has-call? (ast.ast-expr-list-get exprs index -1))
        (set! found true)
        (break)))
    found))

(define (lint-expr-has-call? [node-id : i64]) : bool
  (if (< node-id 0)
    false
    (let
      [expr : ast.AstExpr (ast.ast-node-get node-id)]
      (match expr
        [(Call _ _) true]
        [_
          (let
            [children : ast.AstExprList (ast.ast-expr-child-ids expr)]
            (lint-expr-list-has-call? (& children)))]))))

(define (lint-expr-list-requires-enclosing-unsafe?
  [exprs : (& exprs ast.AstExprList)]) : bool
  (__tl-project-field
    (lint-unsafe-scan-expr-list
      exprs
      (&mut (LintUnsafeScope (lint-name-set-empty) false)))
    requires))

;; Unsafe operations with expression children; ProgramArgv and ProgramEnvp
;; also need an enclosing unsafe block but have none.
(define (lint-expr-unsafe-operation? [expr : (& expr ast.AstExpr)]) : bool
  (match expr
    [(or (PtrAddrOf _) (PtrRead _) (PtrWrite _ _) (PtrOffset _ _) (PtrCast _ _)
         (PtrToInt _) (IntToPtr _ _) (StringData _) (StringFromBytes _ _)
         (ArrayData _) (Syscall _))
      true]
    [_ false]))

;; --- Referenced names ---
;; The names that declarations, types and expressions reference, in walk order
;; and with repeats: nominal type names, variant patterns, variables, `set!`
;; targets, and the cleanup functions, dispatch variants and extern argument
;; types of declarations. The unused-import rule asks whether any name in a
;; file is qualified by an import. The dead-code scan (lint_driver_core)
;; resolves them to declarations and, with `dead-code?`, also counts variant
;; definition names, struct field names and the for-owned step slots.
(defstruct LintNames
  (ids (__tl_dyn-array i64))
  (len i64)
  (dead-code? bool))

(define (lint-names-empty [dead-code? : bool]) : LintNames
  (LintNames (__tl_make-array i64 0) 0 dead-code?))

(define (lint-names-add [names : LintNames] [name : i64]) : LintNames
  (let
    [dead-code? : bool names.dead-code?]
    [n : i64 names.len]
    [ids : (__tl_dyn-array i64) names.ids]
    (if (< n (array-length ids))
      unit
      (let
        [bigger : (__tl_dyn-array i64)
          (__tl_make-array i64 (lint-grown-capacity (array-length ids)))]
        (for [index (iterator.range 0 n)]
          (set! (array-ref bigger index) (array-ref ids index)))
        (set! ids bigger)))
    (set! (array-ref ids n) name)
    (LintNames ids (+ n 1) dead-code?)))

(define (lint-names-use-import?
  [names : (& names LintNames)]
  [import-ref : (& import-ref LintImportRef)]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index names.len))
      (set!
        found
        (lint-name-id-uses-import? (array-ref names.ids index) import-ref))
      (+= index 1))
    found))

(define (lint-maybe-type-names
  [maybe-ty : (& maybe-ty ast.AstMaybeType)]
  [names : LintNames]) : LintNames
  (match maybe-ty
    [(No) names]
    [(Some ty) (lint-type-names ty names)]))

(define (lint-type-list-names
  [types : (& types ast.AstTypeList)]
  [names : LintNames]) : LintNames
  (lint-type-list-names-at types names 0))

(define (lint-type-list-names-at
  [types : (& types ast.AstTypeList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index (ast.ast-type-list-len types))
    names
    (lint-type-list-names-at
      types
      (lint-type-id-names
        (ast.ast-type-list-get types index (ast.ast-type-id-fallback))
        names)
      (+ index 1))))

(define (lint-type-id-names [ty : i64] [names : LintNames]) : LintNames
  (lint-type-names (& (ast.ty-node-get ty)) names))

(define (lint-type-names [ty : (& ty ast.AstType)] [names : LintNames]) : LintNames
  (match ty
    [(or (I64) (I32) (I16) (I8) (U64) (U32) (U16) (U8) (F64) (F32) (Bool) (Char)
         (String) (Str) (Bytes) (Unit) (Never) (Expr) (ExprList))
      names]
    [(Func args ret)
      (lint-type-id-names
        ret
        (lint-type-list-names (& (ast.ty-node-type-list args)) names))]
    [(Tuple items)
      (lint-type-list-names (& (ast.ty-node-type-list items)) names)]
    [(or (Enum name) (EnumArgs name _) (Struct name) (StructArgs name _)
         (Var name) (VarArgs name _))
      (lint-names-add names name)]
    [(or (CFunc inner _) (Array inner _) (DynArray inner) (Slice inner)
         (Box inner) (Region _ inner) (Invalidate _ inner) (Ref _ inner)
         (MutRef _ inner) (Ptr inner) (MutPtr inner))
      (lint-type-id-names inner names)]))

(define (lint-param-list-names
  [params : (& params ast.AstParamList)]
  [names : LintNames]) : LintNames
  (lint-param-list-names-at params names 0))

(define (lint-param-list-names-at
  [params : (& params ast.AstParamList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index (ast.ast-param-list-len params))
    names
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param _ ty _)
        (lint-param-list-names-at params (lint-type-names ty names) (+ index 1))])))

(define (lint-macro-param-list-names
  [params : (& params ast.AstMacroParamList)]
  [names : LintNames]) : LintNames
  (lint-macro-param-list-names-at params names 0))

(define (lint-macro-param-list-names-at
  [params : (& params ast.AstMacroParamList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index (ast.ast-macro-param-list-len params))
    names
    (match (ast.ast-macro-param-list-get
      params
      index
      (ast.ast-macro-param-fallback))
      [(Param _ ty _ _)
        (lint-macro-param-list-names-at
          params
          (lint-type-names ty names)
          (+ index 1))])))

(define (lint-pattern-list-names
  [patterns : ast.AstPatternList]
  [names : LintNames]) : LintNames
  (lint-pattern-list-names-at (& patterns) names 0))

(define (lint-pattern-list-names-at
  [patterns : (& patterns ast.AstPatternList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index patterns.len)
    names
    (lint-pattern-list-names-at
      patterns
      (lint-pattern-names
        (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback))
        names)
      (+ index 1))))

(define (lint-pattern-names [pattern : ast.AstPattern] [names : LintNames]) : LintNames
  (match pattern
    [(or (Or items) (Fields items) (Field _ items) (Tuple items) (Array items)
         (Slice items _))
      (lint-pattern-list-names (deref items) names)]
    [(Var _ maybe-ty) (lint-maybe-type-names maybe-ty names)]
    [(Variant name items)
      (lint-pattern-list-names (deref items) (lint-names-add names name))]
    [(or (Wildcard) (Binding _) (Literal _)) names]))

(define (lint-expr-list-names [exprs : ast.AstExprList] [names : LintNames]) : LintNames
  (lint-expr-list-names-from (& exprs) names 0))

(define (lint-expr-list-names-from
  [exprs : (& exprs ast.AstExprList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index exprs.len)
    names
    (lint-expr-list-names-from
      exprs
      (lint-expr-names (ast.ast-expr-list-get exprs index 0) names)
      (+ index 1))))

(define (lint-expr-child-list-names-from
  [children : (& children ast.AstExprChildList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index children.len)
    names
    (lint-expr-child-list-names-from
      children
      (match (ast.ast-expr-child-list-get
        children
        index
        (ast.ast-expr-child-fallback))
        [(Expr id) (lint-expr-names id names)]
        [(TypeId id) (lint-type-id-names id names)]
        [(Type ty) (lint-type-names ty names)]
        [(Pattern pattern) (lint-pattern-names pattern names)])
      (+ index 1))))

(define (lint-expr-children-names [expr : ast.AstExpr] [names : LintNames]) : LintNames
  (let
    [children : ast.AstExprChildList (ast.ast-expr-children expr)]
    (lint-expr-child-list-names-from (& children) names 0)))

(define (lint-expr-names [expr-id : i64] [names : LintNames]) : LintNames
  ;; The arms below collect names, fields and the for-owned slots; every other
  ;; variant's children are collected through the AstExpr child list.
  (match (ast.ast-node-get expr-id)
    [(Var name) (lint-names-add names name)]
    [(ForOwnedState payload)
      (lint-expr-names
        (ast.ast-for-owned-state-body (& payload))
        (lint-expr-names (ast.ast-for-owned-state-source (& payload)) names))]
    [(ForOwnedStep payload)
      (let
        [dead-code? : bool names.dead-code?]
        [expected-type : i64 (ast.ast-for-owned-step-expected-type (& payload))]
        [before : LintNames
          (if dead-code?
            (lint-expr-names
              (ast.ast-for-owned-step-index-name (& payload))
              (lint-expr-names
                (ast.ast-for-owned-step-source-name (& payload))
                names))
            names)]
        [typed : LintNames
          (if (>= expected-type 0)
            (lint-expr-names expected-type before)
            before)]
        (lint-expr-names
          (ast.ast-for-owned-step-body (& payload))
          (if dead-code?
            (lint-expr-names
              (ast.ast-for-owned-step-done-name (& payload))
              typed)
            typed)))]
    [(Set target value) (lint-expr-names value (lint-names-add names target))]
    [(StructGet _ field)
      (let
        [dead-code? : bool names.dead-code?]
        [with-children : LintNames
          (lint-expr-children-names (ast.ast-node-get expr-id) names)]
        (if dead-code?
          (lint-names-add with-children field)
          with-children))]
    [(StructSet receiver field value)
      (let
        [dead-code? : bool names.dead-code?]
        [with-receiver : LintNames (lint-expr-names receiver names)]
        (lint-expr-names
          value
          (if dead-code?
            (lint-names-add with-receiver field)
            with-receiver)))]
    [_ (lint-expr-children-names (ast.ast-node-get expr-id) names)]))

(define (lint-extern-abi-names
  [abi : (& abi ast.AstExternAbi)]
  [names : LintNames]) : LintNames
  (match abi
    [(CVarargsTyped tail-ty) (lint-type-names tail-ty names)]
    [(or (C) (CVarargsOpen) (TypeLisp)) names]))

(define (lint-extern-metadata-names
  [meta : (& meta ast.AstExternMetadata)]
  [names : LintNames]) : LintNames
  (match meta
    [(Metadata abi _ _ _ _) (lint-extern-abi-names abi names)]))

(define (lint-cleanup-name [name : ci.InternSyntaxId] [names : LintNames]) : LintNames
  (lint-names-add names (ci.intern-syntax-id-value name)))

(define (lint-field-cleanup-names
  [cleanup : ast.AstFieldCleanup]
  [names : LintNames]) : LintNames
  (match cleanup
    [(Fn name) (lint-cleanup-name name names)]
    [(or (No) (Owned)) names]))

(define (lint-field-def-list-names
  [fields : (& fields ast.AstFieldDefList)]
  [names : LintNames]) : LintNames
  (lint-field-def-list-names-at fields names 0))

(define (lint-field-def-list-names-at
  [fields : (& fields ast.AstFieldDefList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index fields.len)
    names
    (match (ast.ast-field-def-list-get
      fields
      index
      (ast.ast-field-def-fallback))
      [(Def _ ty cleanup _)
        (lint-field-def-list-names-at
          fields
          (lint-field-cleanup-names cleanup (lint-type-names ty names))
          (+ index 1))])))

(define (lint-struct-cleanup-names
  [cleanup : (& cleanup ast.AstStructCleanup)]
  [names : LintNames]) : LintNames
  (match cleanup
    [(No) names]
    [(Fn name) (lint-cleanup-name name names)]))

(define (lint-enum-cleanup-names
  [cleanup : (& cleanup ast.AstEnumCleanup)]
  [names : LintNames]) : LintNames
  (match cleanup
    [(No) names]
    [(Fn name) (lint-cleanup-name name names)]))

(define (lint-variant-payload-cleanup-list-names-at
  [items : (& items ast.AstVariantPayloadCleanupList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index items.len)
    names
    (lint-variant-payload-cleanup-list-names-at
      items
      (match (ast.ast-variant-payload-cleanup-list-get
        items
        index
        (ast.ast-variant-payload-cleanup-fallback))
        [(Fn name) (lint-cleanup-name name names)]
        [(or (No) (Owned)) names])
      (+ index 1))))

(define (lint-variant-def-list-names
  [variants : (& variants ast.AstVariantDefList)]
  [names : LintNames]) : LintNames
  (lint-variant-def-list-names-at variants names 0))

(define (lint-variant-def-list-names-at
  [variants : (& variants ast.AstVariantDefList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index variants.len)
    names
    (match (ast.ast-variant-def-list-get
      variants
      index
      (ast.ast-variant-def-fallback))
      [(Def name payloads cleanups)
        (let
          [named : LintNames
            (if names.dead-code?
              (lint-names-add names name)
              names)]
          (lint-variant-def-list-names-at
            variants
            (lint-variant-payload-cleanup-list-names-at
              (& cleanups)
              (lint-type-list-names payloads named)
              0)
            (+ index 1)))])))

(define (lint-dispatch-variant-list-names-from
  [variants : (& variants ast.AstDispatchVariantList)]
  [names : LintNames]
  [index : i64]) : LintNames
  (if (>= index variants.len)
    names
    (match (ast.ast-dispatch-variant-list-get
      variants
      index
      (ast.ast-dispatch-variant-fallback))
      [(Variant _ name)
        (lint-dispatch-variant-list-names-from
          variants
          (lint-names-add names name)
          (+ index 1))])))

(define (lint-generated-meta-names
  [meta : ast.AstGeneratedDeclMeta]
  [names : LintNames]) : LintNames
  (match meta
    [(No) names]
    [(Some _ _ args _) (lint-expr-list-names args names)]))

;; The names a declaration's own parts reference, without its generated-decl
;; metadata; a module body or `unsafe` declaration contributes its members'.
(define (lint-decl-names [decl : (& decl ast.AstDecl)] [names : LintNames]) : LintNames
  (match decl
    [(or (Module _) (IncludeStr _ _) (IncludeStrComptime _ _)
         (IncludeStrLzss _ _) (IncludeBin _ _))
      names]
    [(ModuleBody _ body) (lint-decl-list-names body names)]
    [(Def _ _ maybe-ty body)
      (lint-expr-names body (lint-maybe-type-names maybe-ty names))]
    [(DefFn _ _ params ret body _)
      (lint-expr-names
        body
        (lint-type-names ret (lint-param-list-names params names)))]
    [(DefMacro _ _ params ret body)
      (lint-expr-names
        body
        (lint-type-names ret (lint-macro-param-list-names params names)))]
    [(Extern _ _ _ meta ty)
      (lint-type-names ty (lint-extern-metadata-names meta names))]
    [(or (DefEnum _ _ cleanup variants)
         (DefEnumLifetimes _ _ _ cleanup variants))
      (lint-variant-def-list-names
        variants
        (lint-enum-cleanup-names cleanup names))]
    [(or (DefStruct _ _ _ cleanup fields)
         (DefStructLifetimes _ _ _ _ cleanup fields))
      (lint-field-def-list-names
        fields
        (lint-struct-cleanup-names cleanup names))]
    [(or (Import _ (Spec (Macro call-expr _) _ _ _ _))
         (Import _ (Spec (MacroDecls call-expr _) _ _ _ _))
         (Test _ call-expr _ _))
      (lint-expr-names call-expr names)]
    [(Import _ _) names]
    [(DefDispatch _ _ variants)
      (lint-dispatch-variant-list-names-from variants names 0)]
    [(Unsafe inner) (lint-decl-names-with-meta inner names)]))

(define (lint-decl-names-with-meta
  [decl : (& decl ast.AstDecl)]
  [names : LintNames]) : LintNames
  (let
    [with-meta : LintNames
      (lint-generated-meta-names (ast.ast-decl-generated-meta decl) names)]
    (lint-decl-names decl with-meta)))

(define (lint-decl-list-names
  [decls : (& decls ast.AstDeclList)]
  [names : LintNames]) : LintNames
  (let
    [out : LintNames names]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (set!
        out
        (lint-decl-names-with-meta
          (ast.ast-decl-list-ref-borrowed decls index)
          out)))
    out))

(define (lint-program-has-unused-unsafe-candidate?
  [program : (& program ast.AstProgram)]) : bool
  (lint-unsafe-program-has-candidate? program))

(defstruct LintUnusedUnsafeExactName
  (name String)
  (requires-unsafe bool))

;; Append-only classifier tables. Both are single-owner globals reset once per
;; lint run, so a capacity-doubling append keeps every push O(1) amortized and
;; every lookup a contiguous scan.
(defstruct LintUnusedUnsafeExactNames
  (slots (__tl_dyn-array LintUnusedUnsafeExactName))
  (len i64))

(defenum LintUnusedUnsafeExactLookup
  (Unknown)
  (Safe)
  (RequiresUnsafe))

(defstruct LintUnusedUnsafeUnknownRoots
  (slots (__tl_dyn-array String))
  (len i64))

(define (lint-unused-unsafe-exact-names-empty) : LintUnusedUnsafeExactNames
  (LintUnusedUnsafeExactNames (__tl_make-array LintUnusedUnsafeExactName 0) 0))

(define (lint-unused-unsafe-unknown-roots-empty) : LintUnusedUnsafeUnknownRoots
  (LintUnusedUnsafeUnknownRoots (__tl_make-array String 0) 0))

(define lint-unused-unsafe-exact-names : LintUnusedUnsafeExactNames
  (lint-unused-unsafe-exact-names-empty))
(define lint-unused-unsafe-unknown-roots : LintUnusedUnsafeUnknownRoots
  (lint-unused-unsafe-unknown-roots-empty))
(define lint-unused-unsafe-classifier-enabled : bool
  false)
(define lint-unused-unsafe-classified-required-count : i64
  0)
(define lint-unused-unsafe-classified-unused-count : i64
  0)
(define lint-unused-unsafe-classified-unknown-count : i64
  0)

(defstruct LintUnusedUnsafeBlock
  (span ast.AstSourceSpan)
  (required bool)
  (unknown bool))

;; Strict push/mark-top/pop stack of the enclosing unsafe blocks: one global
;; owner, so the backing array is reused across sibling blocks.
(defstruct LintUnusedUnsafeBlockStack
  (slots (__tl_dyn-array LintUnusedUnsafeBlock))
  (len i64))

(define (lint-unused-unsafe-block-stack-empty) : LintUnusedUnsafeBlockStack
  (LintUnusedUnsafeBlockStack (__tl_make-array LintUnusedUnsafeBlock 0) 0))

(define lint-unused-unsafe-block-stack : LintUnusedUnsafeBlockStack
  (lint-unused-unsafe-block-stack-empty))

(define (lint-unused-unsafe-classifier-reset!) : unit
  (set! lint-unused-unsafe-exact-names (lint-unused-unsafe-exact-names-empty))
  (set!
    lint-unused-unsafe-unknown-roots
    (lint-unused-unsafe-unknown-roots-empty))
  (set! lint-unused-unsafe-classified-required-count 0)
  (set! lint-unused-unsafe-classified-unused-count 0)
  (set! lint-unused-unsafe-classified-unknown-count 0)
  (set! lint-unused-unsafe-block-stack (lint-unused-unsafe-block-stack-empty))
  (set! lint-unused-unsafe-classifier-enabled false))

(define (lint-unused-unsafe-classifier-enable!) : unit
  (set! lint-unused-unsafe-classifier-enabled true))

(define (lint-unused-unsafe-classifier-disable!) : unit
  (set! lint-unused-unsafe-classifier-enabled false))

;; Doubling growth for the append-only tables below: `len` is the live element
;; count and the array keeps spare capacity between appends.
(define (lint-grown-capacity [cap : i64]) : i64
  (if (< cap 4)
    4
    (* cap 2)))

(define (lint-unused-unsafe-classifier-add-exact-name!
  [name : (& str)]
  [requires-unsafe : bool]) : unit
  (let
    [n : i64 (__tl-project-field lint-unused-unsafe-exact-names len)]
    (if (<
      n
      (array-length (__tl-project-field lint-unused-unsafe-exact-names slots)))
      (begin
        (set!
          (array-ref
            (__tl-project-field lint-unused-unsafe-exact-names slots)
            n)
          (LintUnusedUnsafeExactName (string.copy name) requires-unsafe))
        (__tl-project-set-field lint-unused-unsafe-exact-names len (+ n 1)))
      (let
        [bigger : (__tl_dyn-array LintUnusedUnsafeExactName)
          (__tl_make-array
            LintUnusedUnsafeExactName
            (lint-grown-capacity
              (array-length
                (__tl-project-field lint-unused-unsafe-exact-names slots))))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view
              (__tl-project-field lint-unused-unsafe-exact-names slots)
              index)))
        (set!
          (array-ref bigger n)
          (LintUnusedUnsafeExactName (string.copy name) requires-unsafe))
        (set!
          lint-unused-unsafe-exact-names
          (LintUnusedUnsafeExactNames bigger (+ n 1)))))))

(define (lint-unused-unsafe-classifier-add-unknown-root! [name : String]) : unit
  (let
    [n : i64 (__tl-project-field lint-unused-unsafe-unknown-roots len)]
    (if (<
      n
      (array-length (__tl-project-field lint-unused-unsafe-unknown-roots slots)))
      (begin
        (set!
          (array-ref
            (__tl-project-field lint-unused-unsafe-unknown-roots slots)
            n)
          name)
        (__tl-project-set-field lint-unused-unsafe-unknown-roots len (+ n 1)))
      (let
        [bigger : (__tl_dyn-array String)
          (__tl_make-array
            String
            (lint-grown-capacity
              (array-length
                (__tl-project-field lint-unused-unsafe-unknown-roots slots))))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view
              (__tl-project-field lint-unused-unsafe-unknown-roots slots)
              index)))
        (set! (array-ref bigger n) name)
        (set!
          lint-unused-unsafe-unknown-roots
          (LintUnusedUnsafeUnknownRoots bigger (+ n 1)))))))

(define (lint-unused-unsafe-classifier-unknown-count) : i64
  lint-unused-unsafe-classified-unknown-count)

(define (lint-unused-unsafe-classifier-required-count) : i64
  lint-unused-unsafe-classified-required-count)

(define (lint-unused-unsafe-classifier-unused-count) : i64
  lint-unused-unsafe-classified-unused-count)

(define (lint-unused-unsafe-block-push!
  [span : ast.AstSourceSpan]
  [required : bool]) : unit
  (if lint-unused-unsafe-classifier-enabled
    (let
      [n : i64 (__tl-project-field lint-unused-unsafe-block-stack len)]
      (if (<
        n
        (array-length (__tl-project-field lint-unused-unsafe-block-stack slots)))
        (begin
          (set!
            (array-ref
              (__tl-project-field lint-unused-unsafe-block-stack slots)
              n)
            (LintUnusedUnsafeBlock span required false))
          (__tl-project-set-field lint-unused-unsafe-block-stack len (+ n 1)))
        (let
          [bigger : (__tl_dyn-array LintUnusedUnsafeBlock)
            (__tl_make-array
              LintUnusedUnsafeBlock
              (lint-grown-capacity
                (array-length
                  (__tl-project-field lint-unused-unsafe-block-stack slots))))]
          (for [index (iterator.range 0 n)]
            (set!
              (array-ref bigger index)
              (array-ref
                (__tl-project-field lint-unused-unsafe-block-stack slots)
                index)))
          (set!
            (array-ref bigger n)
            (LintUnusedUnsafeBlock span required false))
          (set!
            lint-unused-unsafe-block-stack
            (LintUnusedUnsafeBlockStack bigger (+ n 1))))))
    unit))

(define (lint-unused-unsafe-block-top-index) : i64
  (- (__tl-project-field lint-unused-unsafe-block-stack len) 1))

(define (lint-unused-unsafe-block-mark-required!) : unit
  (if lint-unused-unsafe-classifier-enabled
    (let
      [top : i64 (lint-unused-unsafe-block-top-index)]
      (if (< top 0)
        unit
        (set!
          (array-ref
            (__tl-project-field lint-unused-unsafe-block-stack slots)
            top)
          (LintUnusedUnsafeBlock
            (__tl-project-field
              (array-ref
                (__tl-project-field lint-unused-unsafe-block-stack slots)
                top)
              span)
            true
            false))))
    unit))

(define (lint-unused-unsafe-block-mark-unknown!) : unit
  (if lint-unused-unsafe-classifier-enabled
    (let
      [top : i64 (lint-unused-unsafe-block-top-index)]
      (if (< top 0)
        unit
        (if (__tl-project-field
          (array-ref
            (__tl-project-field lint-unused-unsafe-block-stack slots)
            top)
          required)
          unit
          (set!
            (array-ref
              (__tl-project-field lint-unused-unsafe-block-stack slots)
              top)
            (LintUnusedUnsafeBlock
              (__tl-project-field
                (array-ref
                  (__tl-project-field lint-unused-unsafe-block-stack slots)
                  top)
                span)
              false
              true)))))
    unit))

(define (lint-unused-unsafe-block-pop-findings [findings : LintFindings]) : LintFindings
  (if (not lint-unused-unsafe-classifier-enabled)
    findings
    (let
      [top : i64 (lint-unused-unsafe-block-top-index)]
      (if (< top 0)
        findings
        (begin
          (__tl-project-set-field lint-unused-unsafe-block-stack len top)
          (if (__tl-project-field
            (array-ref
              (__tl-project-field lint-unused-unsafe-block-stack slots)
              top)
            required)
            (begin
              (+= lint-unused-unsafe-classified-required-count 1)
              findings)
            (if (__tl-project-field
              (array-ref
                (__tl-project-field lint-unused-unsafe-block-stack slots)
                top)
              unknown)
              (begin
                (+= lint-unused-unsafe-classified-unknown-count 1)
                findings)
              (begin
                (+= lint-unused-unsafe-classified-unused-count 1)
                (lint-findings-add
                  (lint-unused-unsafe-finding
                    (__tl-project-field
                      (array-ref
                        (__tl-project-field
                          lint-unused-unsafe-block-stack
                          slots)
                        top)
                      span))
                  findings)))))))))

(define (lint-underscore-prefixed? [name : (& str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    (if (<= n 0)
      false
      (= (string.string-ref name 0) '_'))))

;; A wildcard import binds every item of its module unqualified, and the
;; importing file alone does not say which of its bare names those are, so
;; the unused-import rule cannot attribute a use to it.
(define (lint-import-kind-lintable?
  [kind : ast.AstImportKind]
  [_ : ast.AstMaybeModuleName]) : bool
  (match kind
    [(or (Module) (ModuleItem _)) true]
    [(or (ModuleAll) (Macro _ _) (MacroDecls _ _)) false]))

(define (lint-stdlib-string-module-name? [module-name : String]) : bool
  (or
    (string.eq module-name "stdlib.string")
    (string.eq module-name "stdlib/string")
    (string.eq module-name "stdlib/string.tl")
    (string.eq module-name "string")
    (string.eq module-name "string.tl")
    (source_text.ends-with? module-name "/stdlib/string.tl")
    (source_text.ends-with? module-name "\\stdlib\\string.tl")
    (source_text.ends-with? module-name "\\stdlib/string.tl")
    (source_text.ends-with? module-name "/stdlib\\string.tl")))

;; `subject` names what was imported: `module alias a`, `item x`, or
;; `item x as a` when a selected item is renamed.
(define (lint-unused-import-finding
  [module-name : String]
  [subject : String]
  [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    (string.copy (& subject))
    (str_cat.str-cat
      "unused import: "
      subject
      " from "
      module-name
      " is never referenced")
    (lint-rule-unused-import-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-redundant-import-alias-finding [span : ast.AstSourceSpan]) : LintFinding
  (lint-finding-new
    ""
    (lint-rule-redundant-import-alias-message)
    (lint-rule-redundant-import-alias-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-module-default-alias [module-name : String]) : String
  (let
    [n : i64 (string.string-length module-name)]
    [start : i64 0]
    (for [i (iterator.range 0 n)]
      (if (or
        (= (string.string-ref module-name i) '.')
        (= (string.string-ref module-name i) '/'))
        (set! start (+ i 1))
        unit))
    (string.substring module-name start (- n start))))

(define (lint-source-span-end-index
  [source : (& source str)]
  [span : ast.AstSourceSpan]) : i64
  (let
    [idx : i64
      (lint-source-span-start-index
        source
        (ast.ast-source-span
          (ast.ast-source-span-end-line span)
          (ast.ast-source-span-end-col span)
          (ast.ast-source-span-end-line span)
          (ast.ast-source-span-end-col span)))]
    (if (< idx 0)
      (string.string-length source)
      idx)))

(define (lint-source-name-in-range?
  [source : (& source str)]
  [name : (& str)]
  [start : i64]
  [limit : i64]) : bool
  (let
    [found : i64 (lint-source-find-name-from source name start)]
    (and (>= found 0) (< found limit))))

(define (lint-import-span-has-explicit-alias?
  [source : (& source str)]
  [span : ast.AstSourceSpan]) : bool
  (let
    [start : i64 (lint-source-span-start-index source span)]
    [limit : i64 (lint-source-span-end-index source span)]
    (if (< start 0)
      false
      (or
        (lint-source-name-in-range? source "as" start limit)
        (lint-source-name-in-range? source ":as" start limit)))))

(define (lint-redundant-import-alias-add-if-needed
  [source : (& source str)]
  [spec : (& spec ast.AstImportSpec)]
  [acc : LintFindings]) : LintFindings
  (match spec
    [(Spec kind _ expected maybe-alias span)
      (match kind
        [(Module)
          (match expected
            [(No) acc]
            [(Some module-name)
              (let
                [module-name : String (ci.intern-str module-name)]
                (match maybe-alias
                  [(No) acc]
                  [(Some alias)
                    (if (and
                      (string.eq
                        (ci.intern-str alias)
                        (lint-module-default-alias module-name))
                      (lint-import-span-has-explicit-alias? source (deref span)))
                      (lint-findings-add
                        (lint-redundant-import-alias-finding (deref span))
                        acc)
                      acc)]))])]
        [(ModuleItem item)
          (match maybe-alias
            [(No) acc]
            [(Some alias)
              (if (and
                (string.eq (ci.intern-str alias) (ci.intern-str item))
                (lint-import-span-has-explicit-alias? source (deref span)))
                (lint-findings-add
                  (lint-redundant-import-alias-finding (deref span))
                  acc)
                acc)])]
        [_ acc])]))

(define (lint-unused-import-add-if-needed
  [source : (& source str)]
  [all-decls : (& all-decls ast.AstDeclList)]
  [names : (& names LintNames)]
  [current-module-id : i64]
  [spec : (& spec ast.AstImportSpec)]
  [acc : LintFindings]) : LintFindings
  (let
    [acc : LintFindings
      (lint-redundant-import-alias-add-if-needed source spec acc)]
    (match spec
      [(Spec kind _ expected maybe-alias span)
        (if (not (lint-import-kind-lintable? kind expected))
          acc
          (match expected
            [(No) acc]
            [(Some module-name)
              (match maybe-alias
                [(No) acc]
                [(Some alias)
                  (let
                    [item? : bool
                      (match kind
                        [(ModuleItem _) true]
                        [_ false])]
                    (if (lint-underscore-prefixed? (ci.intern-str alias))
                      acc
                      (let
                        [import-ref : LintImportRef
                          (LintImportRef
                            (ci.intern-str alias)
                            (ci.intern-str module-name)
                            item?)]
                        (if (or
                          (lint-names-use-import? names (& import-ref))
                          ;; The catalogued bare stdlib.string helpers come
                          ;; with the module import, not with a selected item.
                          (and
                            (not item?)
                            (lint-stdlib-string-module-name?
                              (ci.intern-str module-name))
                            (lint-decl-list-has-stdlib-string-bare-use?
                              all-decls
                              current-module-id)))
                          acc
                          (lint-findings-add
                            (lint-unused-import-finding
                              (ci.intern-str module-name)
                              (match kind
                                [(ModuleItem item)
                                  (if (string.eq
                                    (ci.intern-str item)
                                    (ci.intern-str alias))
                                    (str_cat.str-cat
                                      "item "
                                      (ci.intern-str alias))
                                    (str_cat.str-cat
                                      "item "
                                      (ci.intern-str item)
                                      " as "
                                      (ci.intern-str alias)))]
                                [_
                                  (str_cat.str-cat
                                    "module alias "
                                    (ci.intern-str alias))])
                              (deref span))
                            acc)))))])]))])))

;; Every import is checked against the names of the whole file, collected once.
(define (lint-unused-imports-in-decl-list
  [source : (& source str)]
  [decls : (& decls ast.AstDeclList)]
  [acc : LintFindings]) : LintFindings
  (let
    [names : LintNames (lint-decl-list-names decls (lint-names-empty false))]
    [out : LintFindings acc]
    [current-module-id : i64 cbi.compiler-builtin-id-fix-empty]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (match (ast.ast-decl-list-ref-borrowed decls index)
        [(Module module-id) (set! current-module-id module-id)]
        [(Import _ spec)
          (set!
            out
            (lint-unused-import-add-if-needed
              source
              decls
              (& names)
              current-module-id
              spec
              out))]
        [_ unit]))
    out))

;; Ordered name set with amortized append. `len` is also a snapshot boundary:
;; older scopes ignore later values written into shared spare capacity, while
;; growth copies the live prefix and keeps those older snapshots valid.
(defstruct LintNameSet
  (slots (__tl_dyn-array String))
  (len i64))

(defstruct LintPendingAssignment
  (name String)
  (span ast.AstSourceSpan))

;; Name-keyed set of pending writes, updated in place. Entries are unique by
;; name, so scans and removals are order-independent; only the newest set is
;; ever live, since every branch or scope boundary empties it.
(defstruct LintPendingAssignmentList
  (slots (__tl_dyn-array LintPendingAssignment))
  (len i64))

(defstruct LintUnusedAssignmentState
  (locals LintNameSet)
  (pending LintPendingAssignmentList)
  (findings LintFindings))

(define (lint-name-set-empty) : LintNameSet
  (LintNameSet (__tl_make-array String 0) 0))

(define (lint-name-set-contains-from?
  [items : (& items LintNameSet)]
  [name : (& str)]) : bool
  (for [index (iterator.range 0 items.len)]
    (when (string.eq (array-ref items.slots index) name) (return true)))
  false)

(define (lint-name-set-contains?
  [items : (& items LintNameSet)]
  [name : (& str)]) : bool
  (lint-name-set-contains-from? items name))

(define (lint-name-set-add! [items : (&mut items LintNameSet)] [name : String]) : unit
  (unless
    (lint-name-set-contains? items name)
    (let
      [n : i64 items.len]
      (when
        (>= n (array-length items.slots))
        (let
          [bigger : (__tl_dyn-array String)
            (__tl_make-array
              String
              (lint-grown-capacity (array-length items.slots)))]
          (for [index (iterator.range 0 n)]
            (set!
              (array-ref bigger index)
              (owned_view.compiler-owned-element-view (& items.slots) index)))
          (set! items.slots bigger)))
      (set! (array-ref items.slots n) name)
      (set! items.len (+ n 1)))))

;; Builds a new set header: a caller may still read `items` through a view.
(define (lint-name-set-add [items : LintNameSet] [name : String]) : LintNameSet
  (let
    [out : LintNameSet (LintNameSet items.slots items.len)]
    (lint-name-set-add! (&mut out) name)
    out))

(define (lint-name-set-count [items : (& items LintNameSet)]) : i64
  items.len)

(define (lint-name-set-get [items : (& items LintNameSet)] [index : i64]) : String
  (owned_view.compiler-owned-element-view (& items.slots) index))

(define (lint-param-list-add-locals!
  [params : (& params ast.AstParamList)]
  [locals : (&mut locals LintNameSet)]) : unit
  (for [index (iterator.range 0 (ast.ast-param-list-len params))]
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param name _ _) (lint-name-set-add! locals (ci.intern-str name))])))

(define (lint-macro-param-list-add-locals!
  [params : (& params ast.AstMacroParamList)]
  [locals : (&mut locals LintNameSet)]) : unit
  (for [index (iterator.range 0 (ast.ast-macro-param-list-len params))]
    (match (ast.ast-macro-param-list-get
      params
      index
      (ast.ast-macro-param-fallback))
      [(Param name _ _ _) (lint-name-set-add! locals (ci.intern-str name))])))

;; Scope-aware syntax classification shared by unused `(unsafe ...)` blocks and
;; the narrow stdlib.string bare-helper import exception. `requires` belongs to
;; the nearest enclosing unsafe block; nested unsafe expressions do not
;; propagate it. `candidate` records a block that still needs the typed
;; fallback. `stdlib-string-bare-use` records only an unshadowed catalogued call
;; head, never an ordinary bare variable. Keeping the facts in one walk avoids
;; a second binding-aware AST traversal.
(defstruct LintUnsafeScan
  (requires bool)
  (candidate bool)
  (stdlib-string-bare-use bool))

;; A scan shadows names by pushing them onto `shadowed` and drops them again by
;; truncating it back to its length on entry to the scope.
(defstruct LintUnsafeScope
  (shadowed LintNameSet)
  (ambiguous bool))

(define (lint-unsafe-scan-empty) : LintUnsafeScan
  (LintUnsafeScan false false false))

(define (lint-unsafe-scan-combine
  [left : LintUnsafeScan]
  [right : LintUnsafeScan]) : LintUnsafeScan
  (LintUnsafeScan
    (or left.requires right.requires)
    (or left.candidate right.candidate)
    (or left.stdlib-string-bare-use right.stdlib-string-bare-use)))

(define (lint-unsafe-scan-require [children : LintUnsafeScan]) : LintUnsafeScan
  (set! children.requires true)
  children)

(define (lint-unsafe-scan-note-stdlib-string-bare-use
  [children : LintUnsafeScan]) : LintUnsafeScan
  (set! children.stdlib-string-bare-use true)
  children)

(define (lint-unsafe-scope-add-id!
  [scope : (&mut scope LintUnsafeScope)]
  [name-id : i64]) : unit
  (lint-name-set-add! (&mut scope.shadowed) (ci.intern-str name-id)))

(define (lint-unsafe-pattern-add-bindings!
  [pattern : ast.AstPattern]
  [scope : (&mut scope LintUnsafeScope)]) : unit
  (match pattern
    [(or (Var name _) (Binding name)) (lint-unsafe-scope-add-id! scope name)]
    [(or (Tuple items) (Array items) (Slice items _) (Or items) (Fields items)
         (Field _ items) (Variant _ items))
      (lint-unsafe-pattern-list-add-bindings! (deref items) scope)]
    [(or (Wildcard) (Literal _)) unit]))

(define (lint-unsafe-pattern-list-add-bindings!
  [patterns : (& patterns ast.AstPatternList)]
  [scope : (&mut scope LintUnsafeScope)]) : unit
  (for [index (iterator.range 0 patterns.len)]
    (lint-unsafe-pattern-add-bindings!
      (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback))
      scope)))

(define (lint-unsafe-scope-name-unshadowed?
  [name-id : i64]
  [scope : (& scope LintUnsafeScope)]) : bool
  (and
    (not scope.ambiguous)
    (not (lint-name-set-contains? scope.shadowed (ci.intern-str name-id)))))

(define (lint-unsafe-call-unshadowed?
  [name-id : i64]
  [scope : (& scope LintUnsafeScope)]) : bool
  (and
    (lint-unsafe-scope-name-unshadowed? name-id scope)
    (cbi.compiler-builtin-typecheck-syntactic-unsafe-call-id? name-id)))

(define (lint-stdlib-string-bare-call-unshadowed?
  [name-id : i64]
  [scope : (& scope LintUnsafeScope)]) : bool
  (and
    (lint-unsafe-scope-name-unshadowed? name-id scope)
    (cbi.compiler-builtin-typecheck-stdlib-string-bare-helper-id? name-id)))

(define (lint-unsafe-scan-two-nodes
  [left : i64]
  [right : i64]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (lint-unsafe-scan-combine
    (lint-unsafe-scan-node left scope)
    (lint-unsafe-scan-node right scope)))

(define (lint-unsafe-scan-three-nodes
  [first : i64]
  [second : i64]
  [third : i64]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (lint-unsafe-scan-combine
    (lint-unsafe-scan-node first scope)
    (lint-unsafe-scan-two-nodes second third scope)))

(define (lint-unsafe-scan-expr-list
  [exprs : (& exprs ast.AstExprList)]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (let
    [out : LintUnsafeScan (lint-unsafe-scan-empty)]
    (for [index (iterator.range 0 exprs.len)]
      (set!
        out
        (lint-unsafe-scan-combine
          out
          (lint-unsafe-scan-node (ast.ast-expr-list-get exprs index 0) scope))))
    out))

;; Leaves the bound names in `scope`; the caller truncates.
(define (lint-unsafe-scan-let-bindings
  [bindings : (& bindings ast.AstLetBindingList)]
  [body : i64]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (let
    [out : LintUnsafeScan (lint-unsafe-scan-empty)]
    (for [index (iterator.range 0 (ast.ast-let-binding-list-len bindings))]
      (match (ast.ast-let-binding-list-get
        bindings
        index
        (ast.ast-let-binding-fallback))
        [(Binding name _ init)
          (set!
            out
            (lint-unsafe-scan-combine out (lint-unsafe-scan-node init scope)))
          (lint-unsafe-scope-add-id! scope name)]))
    (lint-unsafe-scan-combine out (lint-unsafe-scan-node body scope))))

(define (lint-unsafe-scan-match-arms
  [arms : (& arms ast.AstMatchArmList)]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (let
    [out : LintUnsafeScan (lint-unsafe-scan-empty)]
    [mark : i64 scope.shadowed.len]
    (for [index (iterator.range 0 arms.len)]
      (match (ast.ast-match-arm-list-get
        arms
        index
        (ast.ast-match-arm-fallback))
        [(Arm pattern body)
          (lint-unsafe-pattern-add-bindings! pattern scope)
          (set!
            out
            (lint-unsafe-scan-combine out (lint-unsafe-scan-node body scope)))
          (set! scope.shadowed.len mark)]))
    out))

;; Leaves the bound names in `scope`; the caller truncates.
(define (lint-unsafe-scan-resource-bindings
  [bindings : (& bindings ast.AstResourceBindingList)]
  [body : (& body ast.AstExprList)]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (let
    [out : LintUnsafeScan (lint-unsafe-scan-empty)]
    (for [index (iterator.range 0 (ast.ast-resource-binding-list-len bindings))]
      (match (ast.ast-resource-binding-list-get
        bindings
        index
        (ast.ast-resource-binding-fallback))
        [(Binding name init cleanup _)
          (set!
            out
            (lint-unsafe-scan-combine out (lint-unsafe-scan-node init scope)))
          (lint-unsafe-scope-add-id! scope name)
          (set!
            out
            (lint-unsafe-scan-combine out (lint-unsafe-scan-node cleanup scope)))]))
    (lint-unsafe-scan-combine out (lint-unsafe-scan-expr-list body scope))))

(define (lint-unsafe-scan-children
  [expr : ast.AstExpr]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (let
    [ids : ast.AstExprList (ast.ast-expr-child-ids expr)]
    (lint-unsafe-scan-expr-list (& ids) scope)))

(define (lint-unsafe-scan-node
  [node-id : i64]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  ;; The arms below bind names, mark unsafe calls and blocks, or scan the
  ;; for-owned forms; every other variant's children are scanned through the
  ;; AstExpr child list. A form that binds names truncates `scope` back to
  ;; `mark` once its scan is done.
  (let
    [mark : i64 scope.shadowed.len]
    [scan : LintUnsafeScan
      (match (ast.ast-node-get node-id)
        [(Call func _)
          (let
            [children : LintUnsafeScan
              (lint-unsafe-scan-children (ast.ast-node-get node-id) scope)]
            (match (ast.ast-expr-unspan (& (ast.ast-node-get func)))
              [(Var name)
                (let
                  [with-string-use : LintUnsafeScan
                    (if (lint-stdlib-string-bare-call-unshadowed? name scope)
                      (lint-unsafe-scan-note-stdlib-string-bare-use children)
                      children)]
                  (if (lint-unsafe-call-unshadowed? name scope)
                    (lint-unsafe-scan-require with-string-use)
                    with-string-use))]
              [_ children]))]
        [(Let let-box)
          (match (__tl-box-place let-box)
            [(Let bindings body)
              (lint-unsafe-scan-let-bindings (& bindings) body scope)])]
        [(Lambda lambda-box)
          (match (__tl-box-place lambda-box)
            [(Lambda params _ body)
              (lint-param-list-add-locals! (& params) (&mut scope.shadowed))
              (lint-unsafe-scan-node body scope)])]
        [(ForOwnedState payload)
          (lint-unsafe-scan-two-nodes
            (ast.ast-for-owned-state-source (& payload))
            (ast.ast-for-owned-state-body (& payload))
            scope)]
        [(ForOwnedStep payload)
          (let
            [expected-type : i64
              (ast.ast-for-owned-step-expected-type (& payload))]
            [body : i64 (ast.ast-for-owned-step-body (& payload))]
            (if (>= expected-type 0)
              (lint-unsafe-scan-two-nodes expected-type body scope)
              (lint-unsafe-scan-node body scope)))]
        [(Unsafe items)
          (let
            [inside : LintUnsafeScan
              (lint-unsafe-scan-expr-list (& items) scope)]
            (LintUnsafeScan
              false
              (or (not inside.requires) inside.candidate)
              inside.stdlib-string-bare-use))]
        [(Match match-box)
          (match (__tl-box-place match-box)
            [(Match scrutinee arms)
              (lint-unsafe-scan-combine
                (lint-unsafe-scan-node scrutinee scope)
                (lint-unsafe-scan-match-arms (& arms) scope))])]
        [(Foreach foreach-box)
          (match (__tl-box-place foreach-box)
            [(Foreach index _ start end body)
              (let
                [bounds : LintUnsafeScan
                  (lint-unsafe-scan-two-nodes start end scope)]
                (lint-unsafe-scope-add-id! scope index)
                (lint-unsafe-scan-combine
                  bounds
                  (lint-unsafe-scan-node body scope)))]
            [(Foreach2 outer _ a b inner _ c d body)
              (let
                [bounds : LintUnsafeScan
                  (lint-unsafe-scan-combine
                    (lint-unsafe-scan-two-nodes a b scope)
                    (lint-unsafe-scan-two-nodes c d scope))]
                (lint-unsafe-scope-add-id! scope outer)
                (lint-unsafe-scope-add-id! scope inner)
                (lint-unsafe-scan-combine
                  bounds
                  (lint-unsafe-scan-node body scope)))])]
        [(SpmdReduce reduce-box)
          (match (__tl-box-place reduce-box)
            [(Reduce _ index _ start end init value)
              (let
                [outer : LintUnsafeScan
                  (lint-unsafe-scan-three-nodes start end init scope)]
                (lint-unsafe-scope-add-id! scope index)
                (lint-unsafe-scan-combine
                  outer
                  (lint-unsafe-scan-node value scope)))])]
        [(SpmdScan scan-box)
          (match (__tl-box-place scan-box)
            [(Scan _ index _ start end prefix _ init value body)
              (let
                [outer : LintUnsafeScan
                  (lint-unsafe-scan-three-nodes start end init scope)]
                (lint-unsafe-scope-add-id! scope index)
                (let
                  [value-scan : LintUnsafeScan
                    (lint-unsafe-scan-node value scope)]
                  (lint-unsafe-scope-add-id! scope prefix)
                  (lint-unsafe-scan-combine
                    outer
                    (lint-unsafe-scan-combine
                      value-scan
                      (lint-unsafe-scan-node body scope)))))])]
        [(SpmdCompact compact-box)
          (match (__tl-box-place compact-box)
            [(Compact index _ start end slot _ init keep body)
              (let
                [outer : LintUnsafeScan
                  (lint-unsafe-scan-three-nodes start end init scope)]
                (lint-unsafe-scope-add-id! scope index)
                (let
                  [keep-scan : LintUnsafeScan
                    (lint-unsafe-scan-node keep scope)]
                  (lint-unsafe-scope-add-id! scope slot)
                  (lint-unsafe-scan-combine
                    outer
                    (lint-unsafe-scan-combine
                      keep-scan
                      (lint-unsafe-scan-node body scope)))))])]
        [(WithResource resource-box)
          (match (__tl-box-place resource-box)
            [(WithResource bindings body)
              (lint-unsafe-scan-resource-bindings (& bindings) (& body) scope)])]
        [(ForeachActive lane body)
          (lint-unsafe-scope-add-id! scope lane)
          (lint-unsafe-scan-node body scope)]
        [(or (ProgramArgv) (ProgramEnvp))
          (lint-unsafe-scan-require (lint-unsafe-scan-empty))]
        [_
          (let
            [expr : ast.AstExpr (ast.ast-node-get node-id)]
            [unsafe-operation : bool (lint-expr-unsafe-operation? (& expr))]
            [children : LintUnsafeScan (lint-unsafe-scan-children expr scope)]
            (if unsafe-operation
              (lint-unsafe-scan-require children)
              children))])]
    (set! scope.shadowed.len mark)
    scan))

(define (lint-unsafe-decl-add-global!
  [decl : (& decl ast.AstDecl)]
  [names : (&mut names LintNameSet)]) : unit
  (match decl
    [(or (Module name) (ModuleBody name _) (Def _ name _ _)
         (DefFn _ name _ _ _ _) (DefMacro _ name _ _ _) (Extern _ name _ _ _)
         (DefEnum _ name _ _) (DefEnumLifetimes _ name _ _ _)
         (DefStruct _ name _ _ _) (DefStructLifetimes _ name _ _ _ _)
         (IncludeStr name _) (IncludeStrComptime name _) (IncludeStrLzss name _)
         (IncludeBin name _) (DefDispatch _ name _) (Test name _ _ _))
      (lint-name-set-add! names (ci.intern-str name))]
    [(Import _ _) unit]
    [(Unsafe inner) (lint-unsafe-decl-add-global! inner names)]))

(define (lint-unsafe-import-ambiguous? [_ : (& ast.AstImportSpec)]) : bool
  false)

(define (lint-unsafe-decl-list-ambiguous? [decls : (& decls ast.AstDeclList)]) : bool
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (when
      (match (ast.ast-decl-list-ref-borrowed decls index)
        [(Import _ spec) (lint-unsafe-import-ambiguous? spec)]
        [(Unsafe inner)
          (match inner
            [(Import _ spec) (lint-unsafe-import-ambiguous? spec)]
            [_ false])]
        [_ false])
      (return true)))
  false)

(define (lint-unsafe-decl-generated? [decl : (& decl ast.AstDecl)]) : bool
  (match (ast.ast-decl-generated-meta decl)
    [(No) false]
    [(Some _ _ _ _) true]))

(define (lint-unsafe-scan-decl
  [decl : (& decl ast.AstDecl)]
  [scope : (&mut scope LintUnsafeScope)]) : LintUnsafeScan
  (match decl
    [(Unsafe inner) (lint-unsafe-scan-decl inner scope)]
    [_
      (let
        [mark : i64 scope.shadowed.len]
        [ambiguous : bool scope.ambiguous]
        (set! scope.ambiguous (or ambiguous (lint-unsafe-decl-generated? decl)))
        (let
          [scan : LintUnsafeScan
            (match decl
              [(ModuleBody _ body) (lint-unsafe-scan-decl-list body)]
              [(or (Def _ _ _ body) (Import _ (Spec (Macro body _) _ _ _ _))
                   (Import _ (Spec (MacroDecls body _) _ _ _ _))
                   (Test _ body _ _))
                (lint-unsafe-scan-node body scope)]
              [(DefFn _ _ params _ body _)
                (lint-param-list-add-locals! params (&mut scope.shadowed))
                (lint-unsafe-scan-node body scope)]
              [(DefMacro _ _ params _ body)
                (lint-macro-param-list-add-locals! params (&mut scope.shadowed))
                (lint-unsafe-scan-node body scope)]
              [_ (lint-unsafe-scan-empty)])]
          (set! scope.shadowed.len mark)
          (set! scope.ambiguous ambiguous)
          scan))]))

(define (lint-unsafe-scan-decl-list [decls : (& decls ast.AstDeclList)]) : LintUnsafeScan
  (let
    [scope : LintUnsafeScope
      (LintUnsafeScope
        (lint-name-set-empty)
        (lint-unsafe-decl-list-ambiguous? decls))]
    [out : LintUnsafeScan (lint-unsafe-scan-empty)]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (lint-unsafe-decl-add-global!
        (ast.ast-decl-list-ref-borrowed decls index)
        (&mut scope.shadowed)))
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (set!
        out
        (lint-unsafe-scan-combine
          out
          (lint-unsafe-scan-decl
            (ast.ast-decl-list-ref-borrowed decls index)
            (&mut scope)))))
    out))

(define (lint-unsafe-program-has-candidate?
  [program : (& program ast.AstProgram)]) : bool
  (match program
    [(Program decls)
      (__tl-project-field
        (lint-unsafe-scan-decl-list (& (deref decls)))
        candidate)]))

;: Whether a declaration in module `target-module-id` of `decls` calls a
;: catalogued bare stdlib.string helper its module's globals do not shadow.
(define (lint-decl-list-has-stdlib-string-bare-use?
  [decls : (& decls ast.AstDeclList)]
  [target-module-id : i64]) : bool
  (let
    [scope : LintUnsafeScope (LintUnsafeScope (lint-name-set-empty) false)]
    [current-module-id : i64 cbi.compiler-builtin-id-fix-empty]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (let
        [decl : (& decls ast.AstDecl)
          (ast.ast-decl-list-ref-borrowed decls index)]
        (match decl
          [(Module module-id) (set! current-module-id module-id)]
          [_
            (when
              (= current-module-id target-module-id)
              (lint-unsafe-decl-add-global! decl (&mut scope.shadowed)))])))
    (set! current-module-id cbi.compiler-builtin-id-fix-empty)
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (let
        [decl : (& decls ast.AstDecl)
          (ast.ast-decl-list-ref-borrowed decls index)]
        (match decl
          [(Module module-id) (set! current-module-id module-id)]
          [_
            (when
              (and
                (= current-module-id target-module-id)
                (__tl-project-field
                  (lint-unsafe-scan-decl decl (&mut scope))
                  stdlib-string-bare-use))
              (return true))])))
    false))

(defstruct LintCopyOnUpdateStructShape
  (name String)
  (fields LintNameSet)
  (field-count i64))

;; Program-wide struct shapes: collected once in declaration order through a
;; single owner, so the append reuses spare capacity. Lookups scan from the
;; newest entry, so a later shape shadows an earlier one.
(defstruct LintCopyOnUpdateStructList
  (slots (__tl_dyn-array LintCopyOnUpdateStructShape))
  (len i64))

(defstruct LintCopyOnUpdateLocal
  (name String)
  (type-name String))

;; Scoped local types, newest last. A scope records the length on entry, pushes
;; its bindings, and truncates back on exit; lookups scan newest first, so an
;; inner binding shadows an outer one. A binding with no struct type is pushed
;; only to hide an outer binding of the same name.
(defstruct LintCopyOnUpdateLocalList
  (slots (__tl_dyn-array LintCopyOnUpdateLocal))
  (len i64))

(defstruct LintCopyOnUpdateArgCheck
  (valid bool)
  (copied i64)
  (changed i64)
  (changed-field String))

(defstruct LintCopyOnUpdateState
  (shapes LintCopyOnUpdateStructList)
  (locals LintCopyOnUpdateLocalList)
  (findings LintFindings))

(define (lint-copy-on-update-structs-empty) : LintCopyOnUpdateStructList
  (LintCopyOnUpdateStructList (__tl_make-array LintCopyOnUpdateStructShape 0) 0))

;: Index of the newest shape named `name`, or -1.
(define (lint-copy-on-update-struct-find
  [shapes : (& shapes LintCopyOnUpdateStructList)]
  [name : (& name str)]) : i64
  (let
    [index : i64 shapes.len]
    (while (> index 0)
      (set! index (- index 1))
      (when
        (string.eq
          (__tl-project-field (array-ref shapes.slots index) name)
          name)
        (return index)))
    (- 0 1)))

(define (lint-copy-on-update-struct-known-name
  [shapes : (& shapes LintCopyOnUpdateStructList)]
  [name-id : i64]) : String
  (let
    [name : String (ci.intern-str name-id)]
    (if (< (lint-copy-on-update-struct-find shapes name) 0)
      ""
      name)))

(define (lint-copy-on-update-struct-name-from-type
  [shapes : (& shapes LintCopyOnUpdateStructList)]
  [ty : ast.AstType]) : String
  (match ty
    [(or (Struct name) (StructArgs name _) (Var name) (VarArgs name _))
      (lint-copy-on-update-struct-known-name shapes name)]
    [_ ""]))

(define (lint-copy-on-update-struct-name-from-maybe-type
  [shapes : (& shapes LintCopyOnUpdateStructList)]
  [maybe-ty : ast.AstMaybeType]) : String
  (match maybe-ty
    [(No) ""]
    [(Some ty) (lint-copy-on-update-struct-name-from-type shapes ty)]))

(define (lint-copy-on-update-locals-empty) : LintCopyOnUpdateLocalList
  (LintCopyOnUpdateLocalList (__tl_make-array LintCopyOnUpdateLocal 4) 0))

(define (lint-copy-on-update-local-index
  [locals : (& locals LintCopyOnUpdateLocalList)]
  [name : (& str)]) : i64
  (let
    [index : i64 locals.len]
    (while (> index 0)
      (set! index (- index 1))
      (when
        (string.eq
          (__tl-project-field (array-ref locals.slots index) name)
          name)
        (return index)))
    (- 0 1)))

;: Bind `name` to `type-name` in the innermost scope of `state`.
(define (lint-copy-on-update-local-add!
  [state : (&mut state LintCopyOnUpdateState)]
  [name : String]
  [type-name : String]) : unit
  (unless
    (and
      (string.eq type-name "")
      (< (lint-copy-on-update-local-index (& state.locals) name) 0))
    (let
      [n : i64 state.locals.len]
      (when
        (>= n (array-length state.locals.slots))
        (let
          [bigger : (__tl_dyn-array LintCopyOnUpdateLocal)
            (__tl_make-array LintCopyOnUpdateLocal (lint-grown-capacity n))]
          (for [index (iterator.range 0 n)]
            (set!
              (array-ref bigger index)
              (owned_view.compiler-owned-element-view
                (& state.locals.slots)
                index)))
          (set! state.locals.slots bigger)))
      (set!
        (array-ref state.locals.slots n)
        (LintCopyOnUpdateLocal name type-name))
      (set! state.locals.len (+ n 1)))))

;: Bind `name` to the struct type `ty` names, if any.
(define (lint-copy-on-update-local-add-typed!
  [state : (&mut state LintCopyOnUpdateState)]
  [name : i64]
  [ty : ast.AstType]) : unit
  (let
    [type-name : String
      (lint-copy-on-update-struct-name-from-type (& state.shapes) ty)]
    (lint-copy-on-update-local-add! state (ci.intern-str name) type-name)))

(define (lint-copy-on-update-local-type
  [locals : (& locals LintCopyOnUpdateLocalList)]
  [name : (& str)]) : String
  (let
    [found : i64 (lint-copy-on-update-local-index locals name)]
    (if (< found 0)
      ""
      (__tl-project-field
        (owned_view.compiler-owned-element-view (& locals.slots) found)
        type-name))))

(define (lint-copy-on-update-param-locals!
  [params : (& params ast.AstParamList)]
  [state : (&mut state LintCopyOnUpdateState)]) : unit
  (for [index (iterator.range 0 (ast.ast-param-list-len params))]
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param name ty _) (lint-copy-on-update-local-add-typed! state name ty)])))

(define (lint-copy-on-update-macro-param-locals!
  [params : (& params ast.AstMacroParamList)]
  [state : (&mut state LintCopyOnUpdateState)]) : unit
  (for [index (iterator.range 0 (ast.ast-macro-param-list-len params))]
    (match (ast.ast-macro-param-list-get
      params
      index
      (ast.ast-macro-param-fallback))
      [(Param name ty _ _) (lint-copy-on-update-local-add-typed! state name ty)])))

(define (lint-copy-on-update-expr-var-name [expr : ast.AstExpr]) : String
  (match expr
    [(Spanned inner _)
      (lint-copy-on-update-expr-var-name (ast.ast-node-get inner))]
    [(Var name) (ci.intern-str name)]
    [_ ""]))

(define (lint-copy-on-update-copied-field?
  [target-name : (& str)]
  [field-name : (& str)]
  [expr : ast.AstExpr]) : bool
  (match expr
    [(Spanned inner _)
      (lint-copy-on-update-copied-field?
        target-name
        field-name
        (ast.ast-node-get inner))]
    [(StructGet receiver field)
      (and
        (string.eq
          (lint-copy-on-update-expr-var-name (ast.ast-node-get receiver))
          target-name)
        (string.eq (ci.intern-str field) field-name))]
    [(Var name)
      (string.eq
        (ci.intern-str name)
        (str_cat.str-cat (string.copy target-name) "." (string.copy field-name)))]
    [_ false]))

(define (lint-copy-on-update-arg-check-invalid) : LintCopyOnUpdateArgCheck
  (LintCopyOnUpdateArgCheck false 0 0 ""))

(define (lint-copy-on-update-check-args
  [fields : (& fields LintNameSet)]
  [args : (& args ast.AstExprList)]
  [index : i64]
  [target-name : (& str)]) : LintCopyOnUpdateArgCheck
  (if (>= index (lint-name-set-count fields))
    (if (= index args.len)
      (LintCopyOnUpdateArgCheck true 0 0 "")
      (lint-copy-on-update-arg-check-invalid))
    (if (>= index args.len)
      (lint-copy-on-update-arg-check-invalid)
      (let
        [field : String (lint-name-set-get fields index)]
        [arg : ast.AstExpr
          (ast.ast-node-get (ast.ast-expr-list-get args index 0))]
        [tail : LintCopyOnUpdateArgCheck
          (lint-copy-on-update-check-args fields args (+ index 1) target-name)]
        (if (not tail.valid)
          tail
          (if (lint-copy-on-update-copied-field? target-name field arg)
            (LintCopyOnUpdateArgCheck
              true
              (+ tail.copied 1)
              tail.changed
              tail.changed-field)
            (LintCopyOnUpdateArgCheck
              true
              tail.copied
              (+ tail.changed 1)
              (if (= tail.changed 0)
                field
                tail.changed-field))))))))

(define (lint-copy-on-update-add-set-if-needed!
  [target : i64]
  [value : ast.AstExpr]
  [span : ast.AstSourceSpan]
  [state : (&mut state LintCopyOnUpdateState)]) : unit
  (let
    [target-name : String (ci.intern-str target)]
    [type-name : String
      (lint-copy-on-update-local-type (& state.locals) target-name)]
    (unless
      (or (string.eq type-name "") (lint-underscore-prefixed? target-name))
      (match value
        [(or (Spanned inner _) (Ann inner _) (Cast inner _))
          (lint-copy-on-update-add-set-if-needed!
            target
            (ast.ast-node-get inner)
            span
            state)]
        [(Call callee args)
          (let
            [found : i64
              (if (string.eq
                (lint-copy-on-update-expr-var-name (ast.ast-node-get callee))
                type-name)
                (lint-copy-on-update-struct-find (& state.shapes) type-name)
                (- 0 1))]
            (when
              (>= found 0)
              (let
                [checked : LintCopyOnUpdateArgCheck
                  (lint-copy-on-update-check-args
                    (& (array-ref state.shapes.slots found).fields)
                    (& args)
                    0
                    target-name)]
                (when
                  (and
                    checked.valid
                    (= checked.changed 1)
                    (>= checked.copied 1))
                  (lint-findings-push!
                    (&mut state.findings)
                    (lint-copy-on-update-struct-finding
                      target-name
                      checked.changed-field
                      span))))))]
        [_ unit]))))

(define (lint-copy-on-update-init-type-name
  [state : (& state LintCopyOnUpdateState)]
  [expr : ast.AstExpr]) : String
  (match expr
    [(Spanned inner _)
      (lint-copy-on-update-init-type-name state (ast.ast-node-get inner))]
    [(Ann inner ty-id)
      (let
        [annotated : String
          (lint-copy-on-update-struct-name-from-type
            state.shapes
            (ast.ty-node-get ty-id))]
        (if (string.eq annotated "")
          (lint-copy-on-update-init-type-name state (ast.ast-node-get inner))
          annotated))]
    [(Cast inner ty-id)
      (let
        [casted : String
          (lint-copy-on-update-struct-name-from-type
            state.shapes
            (ast.ty-node-get ty-id))]
        (if (string.eq casted "")
          (lint-copy-on-update-init-type-name state (ast.ast-node-get inner))
          casted))]
    [(Call callee _)
      (let
        [callee-name : String
          (lint-copy-on-update-expr-var-name (ast.ast-node-get callee))]
        (if (< (lint-copy-on-update-struct-find state.shapes callee-name) 0)
          ""
          callee-name))]
    [(Var name)
      (lint-copy-on-update-local-type state.locals (ci.intern-str name))]
    [_ ""]))

(define (lint-copy-on-update-local-type-from-binding
  [state : (& state LintCopyOnUpdateState)]
  [maybe-ty : ast.AstMaybeType]
  [init : i64]) : String
  (let
    [annotated : String
      (lint-copy-on-update-struct-name-from-maybe-type state.shapes maybe-ty)]
    (if (string.eq annotated "")
      (lint-copy-on-update-init-type-name state (ast.ast-node-get init))
      annotated)))

;; Walk `exprs` in order under `span`: no span for the items of a list form,
;; the enclosing span for the expression children of any other node.
(define (lint-copy-on-update-expr-list
  [exprs : (& exprs ast.AstExprList)]
  [state : (&mut state LintCopyOnUpdateState)]
  [span : ast.AstSourceSpan]) : unit
  (for [index (iterator.range 0 exprs.len)]
    (lint-copy-on-update-expr (ast.ast-expr-list-get exprs index 0) state span)))

(define (lint-copy-on-update-let-bindings
  [bindings : (& bindings ast.AstLetBindingList)]
  [state : (&mut state LintCopyOnUpdateState)]) : unit
  (for [index (iterator.range 0 (ast.ast-let-binding-list-len bindings))]
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty init)
        (lint-copy-on-update-expr init state (lint-no-effect-span-id init))
        (let
          [type-name : String
            (lint-copy-on-update-local-type-from-binding state maybe-ty init)]
          (lint-copy-on-update-local-add! state (ci.intern-str name) type-name))])))

(define (lint-copy-on-update-match-arms
  [arms : (& arms ast.AstMatchArmList)]
  [state : (&mut state LintCopyOnUpdateState)]) : unit
  (for [index (iterator.range 0 arms.len)]
    (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
      [(Arm _ body) (lint-copy-on-update-expr body state (lint-no-span))])))

(define (lint-copy-on-update-resource-bindings
  [bindings : (& bindings ast.AstResourceBindingList)]
  [state : (&mut state LintCopyOnUpdateState)]) : unit
  (for [index (iterator.range 0 (ast.ast-resource-binding-list-len bindings))]
    (match (ast.ast-resource-binding-list-get
      bindings
      index
      (ast.ast-resource-binding-fallback))
      [(Binding _ init cleanup _)
        (lint-copy-on-update-expr init state (lint-no-effect-span-id init))
        (lint-copy-on-update-expr
          cleanup
          state
          (lint-no-effect-span-id cleanup))])))

(define (lint-copy-on-update-expr
  [node-id : i64]
  [state : (&mut state LintCopyOnUpdateState)]
  [span : ast.AstSourceSpan]) : unit
  ;; The arms below track locals and set! targets, walk list items and match
  ;; arms without an enclosing span, and name the forms this rule does not
  ;; descend into; every other variant's expression children are walked
  ;; through the AstExpr child list. A scope truncates the locals back to
  ;; their length on entry.
  (match (ast.ast-node-get node-id)
    [(Spanned inner _)
      (lint-copy-on-update-expr inner state (lint-no-effect-span-id inner))]
    [(or (Call callee args) (WithEscape callee args) (InArena callee args))
      (lint-copy-on-update-expr callee state span)
      (lint-copy-on-update-expr-list (& args) state (lint-no-span))]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let bindings body)
          (let
            [outer-len : i64 state.locals.len]
            (lint-copy-on-update-let-bindings (& bindings) state)
            (lint-copy-on-update-expr body state span)
            (set! state.locals.len outer-len))])]
    [(Lambda lambda-box)
      (match (__tl-box-place lambda-box)
        [(Lambda params _ body)
          (let
            [outer-len : i64 state.locals.len]
            (lint-copy-on-update-param-locals! (& params) state)
            (lint-copy-on-update-expr body state span)
            (set! state.locals.len outer-len))])]
    [(or (Tuple exprs) (Array exprs) (DynArray exprs) (Begin exprs)
         (Unsafe exprs) (WithRegion _ exprs) (WithScratch exprs)
         (BracketClause exprs))
      (lint-copy-on-update-expr-list (& exprs) state (lint-no-span))]
    [(Set target value)
      (lint-copy-on-update-expr value state span)
      (lint-copy-on-update-add-set-if-needed!
        target
        (ast.ast-node-get value)
        span
        state)]
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms)
          (lint-copy-on-update-expr scrutinee state span)
          (lint-copy-on-update-match-arms (& arms) state)])]
    [(Foreach fe-box)
      (match (__tl-box-place fe-box)
        [(Foreach name ty start end body)
          (lint-copy-on-update-expr start state span)
          (lint-copy-on-update-expr end state span)
          (let
            [outer-len : i64 state.locals.len]
            (lint-copy-on-update-local-add-typed! state name ty)
            (lint-copy-on-update-expr body state span)
            (set! state.locals.len outer-len))]
        [(Foreach2 outer outer-ty a b inner inner-ty c d body)
          (lint-copy-on-update-expr a state span)
          (lint-copy-on-update-expr b state span)
          (lint-copy-on-update-expr c state span)
          (lint-copy-on-update-expr d state span)
          (let
            [outer-len : i64 state.locals.len]
            (lint-copy-on-update-local-add-typed! state outer outer-ty)
            (lint-copy-on-update-local-add-typed! state inner inner-ty)
            (lint-copy-on-update-expr body state span)
            (set! state.locals.len outer-len))])]
    [(WithResource wr-box)
      (match (__tl-box-place wr-box)
        [(WithResource bindings body)
          (lint-copy-on-update-resource-bindings (& bindings) state)
          (lint-copy-on-update-expr-list (& body) state (lint-no-span))])]
    [(or (Quote _) (Quasiquote _) (MacroExpansion _ _ _) (SpmdReduce _)
         (SpmdScan _) (SpmdCompact _) (SpmdBroadcast _ _) (SpmdShuffle _ _)
         (PtrNullCheck _) (PtrAddrOf _) (PtrRead _) (PtrWrite _ _)
         (PtrOffset _ _) (PtrCast _ _) (PtrToInt _) (IntToPtr _ _)
         (StringData _) (StringFromBytes _ _) (ArrayData _) (CpuIdEax _ _)
         (CpuIdEbx _ _) (CpuIdEcx _ _) (CpuIdEdx _ _) (Xgetbv _) (Syscall _)
         (ForOwnedState _) (ForOwnedStep _))
      unit]
    [(ForeachActive lane body)
      (let
        [outer-len : i64 state.locals.len]
        (lint-copy-on-update-local-add-typed! state lane (I64))
        (lint-copy-on-update-expr body state span)
        (set! state.locals.len outer-len))]
    [_
      (let
        [ids : ast.AstExprList
          (ast.ast-expr-child-ids (ast.ast-node-get node-id))]
        (lint-copy-on-update-expr-list (& ids) state span))]))

(define (lint-copy-on-update-field-names
  [fields : (& fields ast.AstFieldDefList)]) : LintNameSet
  (lint-copy-on-update-field-names-at fields 0 (lint-name-set-empty)))

(define (lint-copy-on-update-field-names-at
  [fields : (& fields ast.AstFieldDefList)]
  [index : i64]
  [names : LintNameSet]) : LintNameSet
  (if (>= index fields.len)
    names
    (match (ast.ast-field-def-list-get
      fields
      index
      (ast.ast-field-def-fallback))
      [(Def name _ _ _)
        (lint-copy-on-update-field-names-at
          fields
          (+ index 1)
          (lint-name-set-add
            names
            (ci.intern-str (ci.intern-syntax-id-value name))))])))

(define (lint-copy-on-update-add-struct!
  [name : i64]
  [fields : (& fields ast.AstFieldDefList)]
  [shapes : (&mut shapes LintCopyOnUpdateStructList)]) : unit
  (let
    [names : LintNameSet (lint-copy-on-update-field-names fields)]
    [count : i64 (lint-name-set-count names)]
    [n : i64 shapes.len]
    (when
      (>= n (array-length shapes.slots))
      (let
        [bigger : (__tl_dyn-array LintCopyOnUpdateStructShape)
          (__tl_make-array
            LintCopyOnUpdateStructShape
            (lint-grown-capacity (array-length shapes.slots)))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view (& shapes.slots) index)))
        (set! shapes.slots bigger)))
    (set!
      (array-ref shapes.slots n)
      (LintCopyOnUpdateStructShape (ci.intern-str name) names count))
    (set! shapes.len (+ n 1))))

(define (lint-copy-on-update-collect-structs
  [decls : (& decls ast.AstDeclList)]
  [shapes : (&mut shapes LintCopyOnUpdateStructList)]) : unit
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (lint-copy-on-update-collect-structs-in-decl
      (ast.ast-decl-list-ref-borrowed decls index)
      shapes)))

(define (lint-copy-on-update-collect-structs-in-decl
  [decl : (& decl ast.AstDecl)]
  [shapes : (&mut shapes LintCopyOnUpdateStructList)]) : unit
  (match decl
    [(or (DefStruct _ name _ _ fields) (DefStructLifetimes _ name _ _ _ fields))
      (lint-copy-on-update-add-struct! name fields shapes)]
    [(Unsafe inner) (lint-copy-on-update-collect-structs-in-decl inner shapes)]
    [_ unit]))

;; Each body starts from no locals but its parameters.
(define (lint-copy-on-update-structs-in-decl
  [decl : (& decl ast.AstDecl)]
  [state : (&mut state LintCopyOnUpdateState)]) : unit
  (set! state.locals.len 0)
  (match decl
    [(or (Def _ _ _ body) (Test _ body _ _))
      (lint-copy-on-update-expr body state (lint-no-span))]
    [(DefFn _ _ params _ body _)
      (lint-copy-on-update-param-locals! params state)
      (lint-copy-on-update-expr body state (lint-no-span))]
    [(DefMacro _ _ params _ body)
      (lint-copy-on-update-macro-param-locals! params state)
      (lint-copy-on-update-expr body state (lint-no-span))]
    [(Unsafe inner) (lint-copy-on-update-structs-in-decl inner state)]
    [_ unit]))

(define (lint-copy-on-update-structs-in-decl-list
  [decls : (& decls ast.AstDeclList)]
  [acc : LintFindings]) : LintFindings
  (let
    [state : LintCopyOnUpdateState
      (LintCopyOnUpdateState
        (lint-copy-on-update-structs-empty)
        (lint-copy-on-update-locals-empty)
        acc)]
    (lint-copy-on-update-collect-structs decls (&mut state.shapes))
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (lint-copy-on-update-structs-in-decl
        (ast.ast-decl-list-ref-borrowed decls index)
        (&mut state)))
    state.findings))

(defstruct LintSingleElementArrayCandidate
  (name String)
  (span ast.AstSourceSpan)
  (valid bool)
  (used bool))

;; Tracked cells: the newest candidate is the last slot, and every walk counts
;; down from `slots[len - 1]`, newest first. Entries are unique by name and
;; updates copy into a right-sized array so branches never share a slot.
(defstruct LintSingleElementArrayCandidateList
  (slots (__tl_dyn-array LintSingleElementArrayCandidate))
  (len i64))

(defstruct LintSingleElementArrayState
  (candidates LintSingleElementArrayCandidateList)
  (findings LintFindings))

(define (lint-single-element-array-candidates-empty) : LintSingleElementArrayCandidateList
  (LintSingleElementArrayCandidateList
    (__tl_make-array LintSingleElementArrayCandidate 4)
    0))

(define (lint-single-element-array-candidate-index
  [items : (& items LintSingleElementArrayCandidateList)]
  [name : (& str)]) : i64
  (for [index (iterator.range 0 items.len)]
    (when
      (string.eq (__tl-project-field (array-ref items.slots index) name) name)
      (return index)))
  (- 0 1))

(define (lint-single-element-array-candidate-tracked?
  [items : (& items LintSingleElementArrayCandidateList)]
  [name : (& str)]) : bool
  (>= (lint-single-element-array-candidate-index items name) 0))

(define (lint-single-element-array-candidate-remove!
  [items : (&mut items LintSingleElementArrayCandidateList)]
  [name : (& str)]) : unit
  (let
    [found : i64 (lint-single-element-array-candidate-index items name)]
    (when
      (>= found 0)
      (let
        [n : i64 (- items.len 1)]
        (for [index (iterator.range found n)]
          (set!
            (array-ref items.slots index)
            (owned_view.compiler-owned-element-view (& items.slots) (+ index 1))))
        (set! items.len n)))))

(define (lint-single-element-array-candidate-add!
  [items : (&mut items LintSingleElementArrayCandidateList)]
  [name : String]
  [span : ast.AstSourceSpan]) : unit
  (lint-single-element-array-candidate-remove! items name)
  (let
    [n : i64 items.len]
    (when
      (>= n (array-length items.slots))
      (let
        [bigger : (__tl_dyn-array LintSingleElementArrayCandidate)
          (__tl_make-array
            LintSingleElementArrayCandidate
            (lint-grown-capacity (array-length items.slots)))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view (& items.slots) index)))
        (set! items.slots bigger)))
    (set!
      (array-ref items.slots n)
      (LintSingleElementArrayCandidate name span true false))
    (set! items.len (+ n 1))))

(define (lint-single-element-array-note-use!
  [items : (&mut items LintSingleElementArrayCandidateList)]
  [name : (& str)]) : unit
  (let
    [found : i64 (lint-single-element-array-candidate-index items name)]
    (when (>= found 0) (set! (array-ref items.slots found).used true))))

(define (lint-single-element-array-note-var!
  [items : (&mut items LintSingleElementArrayCandidateList)]
  [name : (& str)]) : unit
  (let
    [found : i64 (lint-single-element-array-candidate-index items name)]
    (when (>= found 0) (set! (array-ref items.slots found).valid false))))

(define (lint-single-element-array-scalar-type? [ty : ast.AstType]) : bool
  (match ty
    [(or (I64) (I32) (I16) (I8) (U64) (U32) (U16) (U8) (F64) (F32) (Bool) (Char)
         (Ptr _) (MutPtr _))
      true]
    [_ false]))

(define (lint-single-element-array-scalar-type-id? [ty-id : i64]) : bool
  (lint-single-element-array-scalar-type? (ast.ty-node-get ty-id)))

(define (lint-single-element-array-fixed-type? [ty : (& ty ast.AstType)]) : bool
  (match ty
    [(Array elem count)
      (and (= count 1) (lint-single-element-array-scalar-type-id? elem))]
    [_ false]))

(define (lint-single-element-array-maybe-fixed-type?
  [maybe-ty : (& maybe-ty ast.AstMaybeType)]) : bool
  (match maybe-ty
    [(Some ty) (lint-single-element-array-fixed-type? ty)]
    [(No) false]))

(define (lint-single-element-array-dynamic-element-scalar?
  [maybe-ty : (& maybe-ty ast.AstMaybeType)]) : bool
  (match maybe-ty
    [(Some ty)
      (match ty
        [(DynArray elem) (lint-single-element-array-scalar-type-id? elem)]
        [_ false])]
    [(No) false]))

(define (lint-single-element-array-int-literal?
  [expr : ast.AstExpr]
  [value : i64]) : bool
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-single-element-array-int-literal? (ast.ast-node-get inner) value)]
    [(Literal (Int actual _)) (= actual value)]
    [_ false]))

(define (lint-single-element-array-expr-list-count
  [exprs : (& exprs ast.AstExprList)]) : i64
  exprs.len)

(define (lint-single-element-array-callee-name [expr : ast.AstExpr]) : String
  (match expr
    [(Spanned inner _)
      (lint-single-element-array-callee-name (ast.ast-node-get inner))]
    [(Var name) (ci.intern-str name)]
    [_ ""]))

(define (lint-single-element-array-var-name [expr : ast.AstExpr]) : String
  (match expr
    [(Spanned inner _)
      (lint-single-element-array-var-name (ast.ast-node-get inner))]
    [(Var name) (ci.intern-str name)]
    [_ ""]))

(define (lint-single-element-array-make-array-callee? [name : (& str)]) : bool
  (string.eq name "__tl_make-array"))

(define (lint-single-element-array-ref-callee? [name : (& name str)]) : bool
  (or (string.eq name "array-ref") (string.eq name "__tl_array-ref")))

(define (lint-single-element-array-set-callee? [name : (& str)]) : bool
  (or (string.eq name "array-set!") (string.eq name "__tl_array-set!")))

(define (lint-single-element-array-args-second-int?
  [args : (& args ast.AstExprList)]
  [value : i64]) : bool
  (if (> args.len 1)
    (lint-single-element-array-int-literal?
      (ast.ast-node-get (ast.ast-expr-list-get args 1 0))
      value)
    false))

(define (lint-single-element-array-first-arg-name
  [args : (& args ast.AstExprList)]) : String
  (if (> args.len 0)
    (lint-single-element-array-var-name
      (ast.ast-node-get (ast.ast-expr-list-get args 0 0)))
    ""))

(define (lint-single-element-array-make-array-one? [expr : ast.AstExpr]) : bool
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-single-element-array-make-array-one? (ast.ast-node-get inner))]
    [(MakeArray _ len)
      (lint-single-element-array-int-literal? (ast.ast-node-get len) 1)]
    [(Call func args)
      (and
        (lint-single-element-array-make-array-callee?
          (lint-single-element-array-callee-name (ast.ast-node-get func)))
        (lint-single-element-array-args-second-int? args 1))]
    [_ false]))

(define (lint-single-element-array-local-candidate?
  [maybe-ty : (& maybe-ty ast.AstMaybeType)]
  [init : i64]) : bool
  (or
    (lint-single-element-array-maybe-fixed-type? maybe-ty)
    (and
      (lint-single-element-array-dynamic-element-scalar? maybe-ty)
      (lint-single-element-array-make-array-one? (ast.ast-node-get init)))))

;; A binding shadows any tracked cell of its name and tracks itself when it is
;; a one-element scalar array.
(define (lint-single-element-array-add-local-if-candidate!
  [name-id : i64]
  [maybe-ty : (& maybe-ty ast.AstMaybeType)]
  [init : i64]
  [items : (&mut items LintSingleElementArrayCandidateList)]) : unit
  (let
    [name : String (ci.intern-str name-id)]
    (if (lint-single-element-array-local-candidate? maybe-ty init)
      (lint-single-element-array-candidate-add!
        items
        name
        (lint-no-effect-span-id init))
      (lint-single-element-array-candidate-remove! items name))))

(define (lint-single-element-array-param-candidates!
  [params : (& params ast.AstParamList)]
  [span : ast.AstSourceSpan]
  [items : (&mut items LintSingleElementArrayCandidateList)]) : unit
  (for [index (iterator.range 0 (ast.ast-param-list-len params))]
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param name ty _)
        (when
          (lint-single-element-array-fixed-type? (& ty))
          (lint-single-element-array-candidate-add!
            items
            (ci.intern-str name)
            span))])))

;; Report the tracked cells, newest first.
(define (lint-single-element-array-finalize!
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (let
    [index : i64 state.candidates.len]
    (while (> index 0)
      (set! index (- index 1))
      (let
        [item : (& state LintSingleElementArrayCandidate)
          (& (array-ref state.candidates.slots index))]
        (when
          (and item.valid item.used (not (lint-underscore-prefixed? item.name)))
          (lint-findings-push!
            (&mut state.findings)
            (lint-single-element-array-cell-finding
              item.name
              (deref (& item.span)))))))))

(define (lint-single-element-array-expr-list
  [exprs : (& exprs ast.AstExprList)]
  [start : i64]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (for [index (iterator.range start exprs.len)]
    (lint-single-element-array-expr (ast.ast-expr-list-get exprs index 0) state)))

(define (lint-single-element-array-let-bindings
  [bindings : (& bindings ast.AstLetBindingList)]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (for [index (iterator.range 0 (ast.ast-let-binding-list-len bindings))]
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty init)
        (lint-single-element-array-expr init state)
        (lint-single-element-array-add-local-if-candidate!
          name
          (& maybe-ty)
          init
          (&mut state.candidates))])))

(define (lint-single-element-array-resource-bindings
  [bindings : (& bindings ast.AstResourceBindingList)]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (for [index (iterator.range 0 (ast.ast-resource-binding-list-len bindings))]
    (match (ast.ast-resource-binding-list-get
      bindings
      index
      (ast.ast-resource-binding-fallback))
      [(Binding name init cleanup _)
        (lint-single-element-array-expr init state)
        (lint-single-element-array-expr cleanup state)
        (lint-single-element-array-candidate-remove!
          (&mut state.candidates)
          (ci.intern-str name))])))

;; `(array-ref cell 0)` with `arity` 2 or `(array-set! cell 0 value)` with
;; `arity` 3 uses a tracked cell without escaping it.
(define (lint-single-element-array-call-cell
  [args : (& args ast.AstExprList)]
  [arity : i64]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (let
    [name : String (lint-single-element-array-first-arg-name args)]
    (if (and
      (= args.len arity)
      (lint-single-element-array-candidate-tracked? (& state.candidates) name)
      (lint-single-element-array-args-second-int? args 0))
      (begin
        (lint-single-element-array-note-use! (&mut state.candidates) name)
        (lint-single-element-array-expr-list args 2 state))
      (lint-single-element-array-expr-list args 0 state))))

(define (lint-prefer-dynamic-array-literal-int-value [expr : ast.AstExpr]) : i64
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-prefer-dynamic-array-literal-int-value (ast.ast-node-get inner))]
    [(Literal (Int value _)) value]
    [_ -1]))

(define (lint-prefer-dynamic-array-literal-allocation-length
  [expr : ast.AstExpr]) : i64
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-prefer-dynamic-array-literal-allocation-length
        (ast.ast-node-get inner))]
    [(MakeArray _ length)
      (lint-prefer-dynamic-array-literal-int-value (ast.ast-node-get length))]
    [(Call func args)
      (if (and
        (lint-single-element-array-make-array-callee?
          (lint-single-element-array-callee-name (ast.ast-node-get func)))
        (= (lint-single-element-array-expr-list-count args) 2))
        (lint-prefer-dynamic-array-literal-int-value
          (ast.ast-node-get (ast.ast-expr-list-get (& args) 1 0)))
        -1)]
    [_ -1]))

(define (lint-prefer-dynamic-array-literal-var?
  [expr : (& expr ast.AstExpr)]
  [name : (& str)]) : bool
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-prefer-dynamic-array-literal-var? (& (ast.ast-node-get inner)) name)]
    [(Var found) (string.eq (ci.intern-str found) name)]
    [_ false]))

(define (lint-prefer-dynamic-array-literal-final-value?
  [expr : (& expr ast.AstExpr)]
  [name : (& str)]) : bool
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-prefer-dynamic-array-literal-final-value?
        (& (ast.ast-node-get inner))
        name)]
    [(Return inner)
      (lint-prefer-dynamic-array-literal-var? (& (ast.ast-node-get inner)) name)]
    [(Set target value)
      (and
        (not (string.eq (ci.intern-str target) name))
        (lint-prefer-dynamic-array-literal-var?
          (& (ast.ast-node-get value))
          name))]
    [_ (lint-prefer-dynamic-array-literal-var? expr name)]))

(define (lint-prefer-dynamic-array-literal-bare-var? [expr : ast.AstExpr]) : bool
  (match expr
    [(Spanned inner _)
      (lint-prefer-dynamic-array-literal-bare-var? (ast.ast-node-get inner))]
    [(Var _) true]
    [_ false]))

(define (lint-prefer-dynamic-array-literal-value-uses-name?
  [expr : i64]
  [name : (& str)]) : bool
  (let
    [state : LintSingleElementArrayState
      (LintSingleElementArrayState
        (lint-single-element-array-candidates-empty)
        (lint-findings-empty))]
    (lint-single-element-array-candidate-add!
      (&mut state.candidates)
      (string.copy name)
      (lint-no-span))
    (lint-single-element-array-expr expr (&mut state))
    (and
      (> state.candidates.len 0)
      (let
        [item : (& state LintSingleElementArrayCandidate)
          (& (array-ref state.candidates.slots (- state.candidates.len 1)))]
        (or item.used (not item.valid))))))

(define (lint-prefer-dynamic-array-literal-set-callee? [name : (& str)]) : bool
  (lint-single-element-array-set-callee? name))

(define (lint-prefer-dynamic-array-literal-set-at?
  [expr : ast.AstExpr]
  [name : (& str)]
  [index : i64]) : bool
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-prefer-dynamic-array-literal-set-at?
        (ast.ast-node-get inner)
        name
        index)]
    [(ArraySet array actual-index value)
      (and
        (string.eq
          (lint-single-element-array-var-name (ast.ast-node-get array))
          name)
        (lint-single-element-array-int-literal?
          (ast.ast-node-get actual-index)
          index)
        (not (lint-prefer-dynamic-array-literal-value-uses-name? value name)))]
    [(Call func args)
      (and
        (lint-prefer-dynamic-array-literal-set-callee?
          (lint-single-element-array-callee-name (ast.ast-node-get func)))
        (= (lint-single-element-array-expr-list-count args) 3)
        (string.eq (lint-single-element-array-first-arg-name args) name)
        (lint-single-element-array-args-second-int? args index)
        (not
          (lint-prefer-dynamic-array-literal-value-uses-name?
            (ast.ast-expr-list-get (& args) 2 0)
            name)))]
    [_ false]))

(define (lint-prefer-dynamic-array-literal-first-write-bare-var?
  [expr : ast.AstExpr]
  [name : (& name str)]) : bool
  (match expr
    [(or (Spanned inner _) (Ann inner _))
      (lint-prefer-dynamic-array-literal-first-write-bare-var?
        (ast.ast-node-get inner)
        name)]
    [(ArraySet array index value)
      (and
        (string.eq
          (lint-single-element-array-var-name (ast.ast-node-get array))
          name)
        (lint-single-element-array-int-literal? (ast.ast-node-get index) 0)
        (lint-prefer-dynamic-array-literal-bare-var? (ast.ast-node-get value)))]
    [(Call func args)
      (and
        (lint-prefer-dynamic-array-literal-set-callee?
          (lint-single-element-array-callee-name (ast.ast-node-get func)))
        (= (lint-single-element-array-expr-list-count args) 3)
        (string.eq (lint-single-element-array-first-arg-name args) name)
        (lint-single-element-array-args-second-int? args 0)
        (lint-prefer-dynamic-array-literal-bare-var?
          (ast.ast-node-get (ast.ast-expr-list-get (& args) 2 0))))]
    [_ false]))

(define (lint-prefer-dynamic-array-literal-write-sequence?
  [exprs : (& exprs ast.AstExprList)]
  [name : (& str)]
  [length : i64]
  [index : i64]) : bool
  (if (>= index length)
    (lint-prefer-dynamic-array-literal-final-value?
      (& (ast.ast-node-get (ast.ast-expr-list-get exprs index 0)))
      name)
    (and
      (lint-prefer-dynamic-array-literal-set-at?
        (ast.ast-node-get (ast.ast-expr-list-get exprs index 0))
        name
        index)
      (lint-prefer-dynamic-array-literal-write-sequence?
        exprs
        name
        length
        (+ index 1)))))

(define (lint-prefer-dynamic-array-literal-body?
  [body : (& body ast.AstExpr)]
  [name : (& str)]
  [length : i64]) : bool
  (match body
    [(or (Spanned inner _) (Ann inner _))
      (lint-prefer-dynamic-array-literal-body?
        (& (ast.ast-node-get inner))
        name
        length)]
    [(Begin exprs)
      (and
        (= (lint-single-element-array-expr-list-count exprs) (+ length 1))
        (not
          (and
            (= length 2)
            (lint-prefer-dynamic-array-literal-first-write-bare-var?
              (ast.ast-node-get (ast.ast-expr-list-get exprs 0 0))
              name)))
        (lint-prefer-dynamic-array-literal-write-sequence? exprs name length 0))]
    [_ false]))

(define (lint-prefer-dynamic-array-literals-in-let-bindings
  [bindings : (& bindings ast.AstLetBindingList)]
  [body : (& body ast.AstExpr)]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (for [index (iterator.range 0 (ast.ast-let-binding-list-len bindings))]
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name-id _ init)
        (let
          [name : String (ci.intern-str name-id)]
          [length : i64
            (lint-prefer-dynamic-array-literal-allocation-length
              (ast.ast-node-get init))]
          (when
            (and
              (> length 0)
              (not (lint-underscore-prefixed? name))
              (lint-prefer-dynamic-array-literal-body? body name length))
            (lint-findings-push!
              (&mut state.findings)
              (lint-prefer-dynamic-array-literal-finding
                name
                (lint-no-effect-span-id init)))))])))

(define (lint-single-element-array-expr
  [node-id : i64]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  ;; The arms below track candidate cells and their uses, bind names and skip
  ;; quoted syntax; every other variant's children are walked through the
  ;; AstExpr child list.
  (match (ast.ast-node-get node-id)
    [(Var name)
      (lint-single-element-array-note-var!
        (&mut state.candidates)
        (ci.intern-str name))]
    [(Call func args)
      (let
        [callee : String
          (lint-single-element-array-callee-name (ast.ast-node-get func))]
        (lint-single-element-array-expr func state)
        (cond
          [(lint-single-element-array-ref-callee? callee)
            (lint-single-element-array-call-cell (& args) 2 state)]
          [(lint-single-element-array-set-callee? callee)
            (lint-single-element-array-call-cell (& args) 3 state)]
          [else (lint-single-element-array-expr-list (& args) 0 state)]))]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let bindings body)
          (lint-prefer-dynamic-array-literals-in-let-bindings
            (& bindings)
            (& (ast.ast-node-get body))
            state)
          (lint-single-element-array-let-bindings (& bindings) state)
          (lint-single-element-array-expr body state)])]
    [(ArrayRef array index)
      (let
        [name : String
          (lint-single-element-array-var-name (ast.ast-node-get array))]
        (if (and
          (lint-single-element-array-candidate-tracked?
            (& state.candidates)
            name)
          (lint-single-element-array-int-literal? (ast.ast-node-get index) 0))
          (lint-single-element-array-note-use! (&mut state.candidates) name)
          (lint-single-element-array-children node-id state)))]
    [(or (ArraySet array index value) (ArrayTake array value index))
      (let
        [name : String
          (lint-single-element-array-var-name (ast.ast-node-get array))]
        (if (and
          (lint-single-element-array-candidate-tracked?
            (& state.candidates)
            name)
          (lint-single-element-array-int-literal? (ast.ast-node-get index) 0))
          (begin
            (lint-single-element-array-note-use! (&mut state.candidates) name)
            (lint-single-element-array-expr value state))
          (lint-single-element-array-children node-id state)))]
    [(ForOwnedState payload)
      (lint-single-element-array-expr
        (ast.ast-for-owned-state-source (& payload))
        state)
      (lint-single-element-array-expr
        (ast.ast-for-owned-state-body (& payload))
        state)]
    [(ForOwnedStep payload)
      (let
        [expected-type : i64 (ast.ast-for-owned-step-expected-type (& payload))]
        (when
          (>= expected-type 0)
          (lint-single-element-array-expr expected-type state))
        (lint-single-element-array-expr
          (ast.ast-for-owned-step-body (& payload))
          state))]
    [(Set target value)
      (lint-single-element-array-note-var!
        (&mut state.candidates)
        (ci.intern-str target))
      (lint-single-element-array-expr value state)]
    [(WithResource wr-box)
      (match (__tl-box-place wr-box)
        [(WithResource bindings body)
          (lint-single-element-array-resource-bindings (& bindings) state)
          (lint-single-element-array-expr-list (& body) 0 state)])]
    [(or (Quote _) (Quasiquote _)) unit]
    [_ (lint-single-element-array-children node-id state)]))

(define (lint-single-element-array-children
  [node-id : i64]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (let
    [ids : ast.AstExprList (ast.ast-expr-child-ids (ast.ast-node-get node-id))]
    (lint-single-element-array-expr-list (& ids) 0 state)))

;; Each body starts with no tracked cells but its fixed-array parameters.
(define (lint-single-element-array-cells-in-decl
  [decl : (& decl ast.AstDecl)]
  [state : (&mut state LintSingleElementArrayState)]) : unit
  (set! state.candidates.len 0)
  (match decl
    [(or (Def _ _ _ body) (Test _ body _ _))
      (lint-single-element-array-expr body state)
      (lint-single-element-array-finalize! state)]
    [(DefFn _ _ params _ body _)
      (lint-single-element-array-param-candidates!
        params
        (lint-no-effect-span-id body)
        (&mut state.candidates))
      (lint-single-element-array-expr body state)
      (lint-single-element-array-finalize! state)]
    [(Unsafe inner) (lint-single-element-array-cells-in-decl inner state)]
    [_ unit]))

(define (lint-single-element-array-cells-in-decl-list
  [decls : (& decls ast.AstDeclList)]
  [acc : LintFindings]) : LintFindings
  (let
    [state : LintSingleElementArrayState
      (LintSingleElementArrayState
        (lint-single-element-array-candidates-empty)
        acc)]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (lint-single-element-array-cells-in-decl
        (ast.ast-decl-list-ref-borrowed decls index)
        (&mut state)))
    state.findings))

(define (lint-pending-assignment-empty) : LintPendingAssignmentList
  (LintPendingAssignmentList (__tl_make-array LintPendingAssignment 4) 0))

(define (lint-pending-assignment-index
  [items : (& items LintPendingAssignmentList)]
  [name : (& str)]) : i64
  (for [index (iterator.range 0 items.len)]
    (when
      (string.eq (__tl-project-field (array-ref items.slots index) name) name)
      (return index)))
  (- 0 1))

;: Drop the entry at `found`, moving the last entry into its slot.
(define (lint-pending-assignment-remove-at!
  [items : (&mut items LintPendingAssignmentList)]
  [found : i64]) : unit
  (let
    [last : i64 (- items.len 1)]
    (when
      (< found last)
      (set!
        (array-ref items.slots found)
        (owned_view.compiler-owned-element-view (& items.slots) last)))
    (set! items.len last)))

(define (lint-pending-assignment-remove!
  [items : (&mut items LintPendingAssignmentList)]
  [name : (& str)]) : unit
  (let
    [found : i64 (lint-pending-assignment-index items name)]
    (when (>= found 0) (lint-pending-assignment-remove-at! items found))))

(define (lint-pending-assignment-push!
  [items : (&mut items LintPendingAssignmentList)]
  [name : (& str)]
  [span : ast.AstSourceSpan]) : unit
  (let
    [n : i64 items.len]
    (when
      (>= n (array-length items.slots))
      (let
        [bigger : (__tl_dyn-array LintPendingAssignment)
          (__tl_make-array
            LintPendingAssignment
            (lint-grown-capacity (array-length items.slots)))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view (& items.slots) index)))
        (set! items.slots bigger)))
    (set!
      (array-ref items.slots n)
      (LintPendingAssignment (string.copy name) span))
    (set! items.len (+ n 1))))

;; A write to a tracked local reports the write still pending for that name,
;; then becomes the pending write itself.
(define (lint-unused-assignment-write-name!
  [state : (&mut state LintUnusedAssignmentState)]
  [name : (& str)]
  [span : ast.AstSourceSpan]) : unit
  (when
    (and
      (lint-name-set-contains? (& state.locals) name)
      (not (lint-underscore-prefixed? name)))
    (let
      [found : i64 (lint-pending-assignment-index (& state.pending) name)]
      (when
        (>= found 0)
        (let
          [pending : (& state LintPendingAssignment)
            (& (array-ref state.pending.slots found))]
          (lint-findings-push!
            (&mut state.findings)
            (lint-unused-assignment-finding name (deref (& pending.span)))))
        (lint-pending-assignment-remove-at! (&mut state.pending) found))
      (lint-pending-assignment-push! (&mut state.pending) name span))))

(define (lint-unused-assignment-note-reads-list
  [exprs : (& exprs ast.AstExprList)]
  [state : (&mut state LintUnusedAssignmentState)]) : unit
  (for [index (iterator.range 0 exprs.len)]
    (lint-unused-assignment-note-reads
      (ast.ast-expr-list-get exprs index 0)
      state)))

;; Calls, branches, loops and binding forms end the straight-line stretch in
;; which a pending assignment can still be overwritten unread.
(define (lint-unused-assignment-clears-pending? [expr : (& expr ast.AstExpr)]) : bool
  (match expr
    [(or (Call _ _) (If _ _ _) (Let _) (Lambda _) (While _ _) (Match _)
         (Foreach _) (SpmdReduce _) (SpmdScan _) (SpmdCompact _)
         (ForeachActive _ _))
      true]
    [_ false]))

(define (lint-unused-assignment-note-reads
  [node-id : i64]
  [state : (&mut state LintUnusedAssignmentState)]) : unit
  ;; The arms below read names, skip quoted syntax and read only some
  ;; for-owned slots; every other variant reads its children through the
  ;; AstExpr child list.
  (match (ast.ast-node-get node-id)
    [(Var name)
      (lint-pending-assignment-remove!
        (&mut state.pending)
        (ci.intern-str name))]
    [(ForOwnedState payload)
      (lint-unused-assignment-note-reads
        (ast.ast-for-owned-state-source (& payload))
        state)
      (lint-unused-assignment-note-reads
        (ast.ast-for-owned-state-body (& payload))
        state)
      (set! state.pending.len 0)]
    [(ForOwnedStep payload)
      (let
        [expected-type : i64 (ast.ast-for-owned-step-expected-type (& payload))]
        (lint-unused-assignment-note-reads
          (ast.ast-for-owned-step-source-name (& payload))
          state)
        (lint-unused-assignment-note-reads
          (ast.ast-for-owned-step-index-name (& payload))
          state)
        (when
          (>= expected-type 0)
          (lint-unused-assignment-note-reads expected-type state))
        (lint-unused-assignment-note-reads
          (ast.ast-for-owned-step-done-name (& payload))
          state)
        (lint-unused-assignment-note-reads
          (ast.ast-for-owned-step-body (& payload))
          state))]
    [(or (Quote _) (Quasiquote _)) unit]
    [_
      (let
        [expr : ast.AstExpr (ast.ast-node-get node-id)]
        [clears-pending : bool
          (lint-unused-assignment-clears-pending? (& expr))]
        [ids : ast.AstExprList (ast.ast-expr-child-ids expr)]
        (lint-unused-assignment-note-reads-list (& ids) state)
        (when clears-pending (set! state.pending.len 0)))]))

(define (lint-unused-assignment-expr-list
  [exprs : (& exprs ast.AstExprList)]
  [state : (&mut state LintUnusedAssignmentState)]) : unit
  (for [index (iterator.range 0 exprs.len)]
    (let
      [head : i64 (ast.ast-expr-list-get exprs index 0)]
      (lint-unused-assignment-expr head state (lint-no-span))
      (when (lint-terminal-expr? (& (ast.ast-node-get head))) (return unit)))))

(define (lint-unused-assignment-let-bindings
  [bindings : (& bindings ast.AstLetBindingList)]
  [state : (&mut state LintUnusedAssignmentState)]) : unit
  (for [index (iterator.range 0 (ast.ast-let-binding-list-len bindings))]
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name _ init)
        (let
          [span : ast.AstSourceSpan (lint-no-effect-span-id init)]
          [text : String (ci.intern-str name)]
          (lint-unused-assignment-expr init state span)
          (when
            (lint-name-set-contains? (& state.locals) text)
            (lint-pending-assignment-remove! (&mut state.pending) text))
          (lint-name-set-add! (&mut state.locals) (string.copy (& text)))
          (lint-unused-assignment-write-name! state text span))])))

(define (lint-unused-assignment-expr
  [node-id : i64]
  [state : (&mut state LintUnusedAssignmentState)]
  [span : ast.AstSourceSpan]) : unit
  (match (ast.ast-node-get node-id)
    [(Spanned inner-box inner-span)
      (lint-unused-assignment-expr inner-box state inner-span)]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let bindings body)
          ;; The let's bindings go out of scope and nothing pending in it
          ;; outlives it.
          (let
            [outer-len : i64 state.locals.len]
            (lint-unused-assignment-let-bindings (& bindings) state)
            (lint-unused-assignment-expr body state span)
            (set! state.locals.len outer-len)
            (set! state.pending.len 0))])]
    [(or (Begin exprs) (Unsafe exprs) (WithRegion _ exprs) (WithScratch exprs))
      (lint-unused-assignment-expr-list (& exprs) state)]
    [(or (WithEscape scratch body) (InArena scratch body))
      (lint-unused-assignment-note-reads scratch state)
      (lint-unused-assignment-expr-list (& body) state)]
    [(WithResource wr-box)
      (match (__tl-box-place wr-box)
        [(WithResource bindings body)
          (for [index
            (iterator.range 0 (ast.ast-resource-binding-list-len (& bindings)))]
            (match (ast.ast-resource-binding-list-get
              (& bindings)
              index
              (ast.ast-resource-binding-fallback))
              [(Binding _ init cleanup _)
                (lint-unused-assignment-note-reads init state)
                (lint-unused-assignment-note-reads cleanup state)]))
          (lint-unused-assignment-expr-list (& body) state)])]
    [(Set target value)
      (lint-unused-assignment-note-reads value state)
      (lint-unused-assignment-write-name! state (ci.intern-str target) span)]
    [_ (lint-unused-assignment-note-reads node-id state)]))

;; Each body starts from no locals but its parameters and nothing pending.
(define (lint-unused-assignments-in-decl
  [decl : (& decl ast.AstDecl)]
  [state : (&mut state LintUnusedAssignmentState)]) : unit
  (set! state.locals.len 0)
  (set! state.pending.len 0)
  (match decl
    [(or (Def _ _ _ body) (Test _ body _ _))
      (lint-unused-assignment-expr body state (lint-no-span))]
    [(DefFn _ _ params _ body _)
      (lint-param-list-add-locals! params (&mut state.locals))
      (lint-unused-assignment-expr body state (lint-no-span))]
    [(DefMacro _ _ params _ body)
      (lint-macro-param-list-add-locals! params (&mut state.locals))
      (lint-unused-assignment-expr body state (lint-no-span))]
    [(Unsafe inner) (lint-unused-assignments-in-decl inner state)]
    [_ unit]))

(define (lint-unused-assignments-in-decl-list
  [decls : (& decls ast.AstDeclList)]
  [acc : LintFindings]) : LintFindings
  (let
    [state : LintUnusedAssignmentState
      (LintUnusedAssignmentState
        (lint-name-set-empty)
        (lint-pending-assignment-empty)
        acc)]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (lint-unused-assignments-in-decl
        (ast.ast-decl-list-ref-borrowed decls index)
        (&mut state)))
    state.findings))

(defstruct LintSourceNameSpan
  (span ast.AstSourceSpan)
  (next-index i64))

;; Source-coordinate lookups dominate lint time on large files when every
;; declaration and local binder scans from byte zero. Build one line-start
;; table for the active lint program, then use direct line lookup and binary
;; search for all span conversions. The array is rebuilt before every lint
;; walk, while the parsed file's scratch arena is active.
(define lint-source-line-starts : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (lint-source-line-index-build! [source : (& source str)]) : unit
  (set! lint-source-line-starts (source_text.source-text-line-starts source)))

(define (lint-source-line-start [line : i64]) : i64
  (source_text.source-text-line-start (& lint-source-line-starts) line))

(define (lint-source-index-line-index [target : i64]) : i64
  (source_text.source-text-line-index (& lint-source-line-starts) target))

(defstruct LintUnusedVariableBinding
  (name String)
  (span ast.AstSourceSpan)
  (used bool)
  (reportable bool)
  (type-operand bool))

;; Scope bindings and the scope stack: the newest entry is the last slot, and
;; every walk counts down from `len - 1`, newest first. Frames are pushed and
;; popped by a single threaded state and each frame owns its bindings array, so
;; appends reuse spare capacity instead of rebuilding.
(defstruct LintUnusedVariableBindingList
  (slots (__tl_dyn-array LintUnusedVariableBinding))
  (len i64))

(defstruct LintUnusedVariableFrameList
  (slots (__tl_dyn-array LintUnusedVariableBindingList))
  (len i64))

(defstruct LintUnusedVariableBindingBuild
  (bindings LintUnusedVariableBindingList)
  (next-index i64))

(defstruct LintUnusedVariableState
  (:lifetimes text)
  (source (& text str))
  (frames LintUnusedVariableFrameList)
  (findings LintFindings)
  (name-case bool)
  (report-unused bool))

(define (lint-unused-variable-state-findings
  [state : (LintUnusedVariableState text)]) : LintFindings
  state.findings)

(define (lint-unused-variable-bindings-empty) : LintUnusedVariableBindingList
  (LintUnusedVariableBindingList
    (__tl_make-array LintUnusedVariableBinding 0)
    0))

(define (lint-unused-variable-frames-empty) : LintUnusedVariableFrameList
  (LintUnusedVariableFrameList
    (__tl_make-array LintUnusedVariableBindingList 0)
    0))

;; Highest index of `bindings` naming `name`, or -1. Counting down finds the
;; innermost binding first.
(define (lint-unused-variable-binding-index
  [bindings : (& bindings LintUnusedVariableBindingList)]
  [name : (& str)]
  [index : i64]) : i64
  (if (< index 0)
    (- 0 1)
    (if (string.eq
      (__tl-project-field (array-ref bindings.slots index) name)
      name)
      index
      (lint-unused-variable-binding-index bindings name (- index 1)))))

(define (lint-unused-unsafe-binding-list-contains?
  [bindings : (& bindings LintUnusedVariableBindingList)]
  [name : (& str)]) : bool
  (>= (lint-unused-variable-binding-index bindings name (- bindings.len 1)) 0))

(define (lint-unused-unsafe-frame-list-contains-at?
  [frames : (& frames LintUnusedVariableFrameList)]
  [name : (& str)]
  [index : i64]) : bool
  (if (< index 0)
    false
    (or
      (lint-unused-unsafe-binding-list-contains?
        (& (array-ref frames.slots index))
        name)
      (lint-unused-unsafe-frame-list-contains-at? frames name (- index 1)))))

(define (lint-unused-unsafe-frame-list-contains?
  [frames : (& frames LintUnusedVariableFrameList)]
  [name : (& str)]) : bool
  (lint-unused-unsafe-frame-list-contains-at? frames name (- frames.len 1)))

(define (lint-unused-unsafe-first-separator [name : (& name str)]) : i64
  (let
    [len : i64 (string.string-length name)]
    [index : i64 0]
    [found : i64 (- 0 1)]
    (while (and (< found 0) (< index len))
      (let
        [ch : char (string.string-ref name index)]
        (if (or (= ch '.') (= ch '/'))
          (set! found index)
          (+= index 1))))
    found))

(define (lint-unused-unsafe-name-root [name : (& str)]) : String
  (let
    [separator : i64 (lint-unused-unsafe-first-separator name)]
    (if (> separator 0)
      (string.substring name 0 separator)
      (string.copy name))))

(define (lint-unused-unsafe-unknown-root-at?
  [name : (& str)]
  [roots : (& roots LintUnusedUnsafeUnknownRoots)]) : bool
  (for [index (iterator.range 0 roots.len)]
    (when (string.eq (array-ref roots.slots index) name) (return true))
    unit)
  false)

(define (lint-unused-unsafe-unknown-root?
  [name : (& str)]
  [roots : (& roots LintUnusedUnsafeUnknownRoots)]) : bool
  (lint-unused-unsafe-unknown-root-at? name roots))

(define (lint-unused-unsafe-exact-name-lookup-from
  [name : (& str)]
  [facts : (& facts LintUnusedUnsafeExactNames)]
  [found : bool]
  [requires-unsafe : bool]) : LintUnusedUnsafeExactLookup
  (for [index (iterator.range 0 facts.len)]
    (let
      [fact : (& facts LintUnusedUnsafeExactName)
        (& (array-ref facts.slots index))]
      (if (string.eq fact.name name)
        ;; A second declaration with the same visible name is conservatively
        ;; ambiguous even when both surfaces happen to have the same safety.
        (if found
          (return (Unknown))
          (begin
            (set! found true)
            (set! requires-unsafe fact.requires-unsafe)))
        unit)))
  (if found
    (if requires-unsafe
      (RequiresUnsafe)
      (Safe))
    (Unknown)))

(define (lint-unused-unsafe-exact-name-lookup
  [state : (& state (LintUnusedVariableState lint-text))]
  [name : (& str)]
  [facts : LintUnusedUnsafeExactNames]) : LintUnusedUnsafeExactLookup
  (let
    [root : String (lint-unused-unsafe-name-root name)]
    [qualified : bool (not (string.eq root name))]
    (if (or
      (lint-unused-unsafe-frame-list-contains? state.frames root)
      (and
        qualified
        (lint-unused-unsafe-unknown-root? root lint-unused-unsafe-unknown-roots)))
      (Unknown)
      (lint-unused-unsafe-exact-name-lookup-from name facts false false))))

(define (lint-unused-unsafe-note-value-name!
  [state : (& state (LintUnusedVariableState lint-text))]
  [name : (& str)]) : unit
  (match (lint-unused-unsafe-exact-name-lookup
    state
    name
    (unsafe
      (ptr-read (ptr-addr-of lint-unused-unsafe-exact-names))))
    [(Unknown)
      (let
        [root : String (lint-unused-unsafe-name-root name)]
        (if (and
          (string.eq root name)
          (lint-unused-unsafe-frame-list-contains? state.frames root))
          ;; Reading a lexical value cannot itself require unsafe. Calls through
          ;; lexical values are handled separately because their function type
          ;; is not represented in the compact declaration surface.
          unit
          (lint-unused-unsafe-block-mark-unknown!)))]
    [(Safe) unit]
    [(RequiresUnsafe) (lint-unused-unsafe-block-mark-required!)]))

(define (lint-unused-unsafe-note-call-target!
  [state : (& state (LintUnusedVariableState lint-text))]
  [expr : ast.AstExpr]) : unit
  (match expr
    [(Spanned inner-box _)
      (lint-unused-unsafe-note-call-target! state (ast.ast-node-get inner-box))]
    [(Var name-id)
      (let
        [name : String (ci.intern-str name-id)]
        [root : String (lint-unused-unsafe-name-root name)]
        (if (and
          (string.eq root name)
          (lint-unused-unsafe-frame-list-contains? state.frames root))
          (lint-unused-unsafe-block-mark-unknown!)
          unit))]
    [_ unit]))

(define (lint-unused-unsafe-finish-state
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (set! state.findings (lint-unused-unsafe-block-pop-findings state.findings))
  state)

(define (lint-source-prefix-at?
  [source : (& source str)]
  [start : i64]
  [needle : (& needle str)]) : bool
  (let
    [source-len : i64 (string.string-length source)]
    [needle-len : i64 (string.string-length needle)]
    (if (< start 0)
      false
      (if (> (+ start needle-len) source-len)
        false
        (let
          [ok : bool true]
          [idx : i64 0]
          (while (and ok (< idx needle-len))
            (if (=
              (string.string-ref source (+ start idx))
              (string.string-ref needle idx))
              (+= idx 1)
              (set! ok false)))
          ok)))))

(define (lint-source-find-prefix-backward-from
  [source : (& source str)]
  [needle : (& needle str)]
  [idx : i64]) : i64
  (let
    [needle-len : i64 (string.string-length needle)]
    [last-start : i64 (- (string.string-length source) needle-len)]
    [cursor : i64
      (if (< idx last-start)
        idx
        last-start)]
    [found : i64 (- 0 1)]
    (while (and (< found 0) (>= cursor 0))
      (if (and
        (lint-source-prefix-at? source cursor needle)
        (not (lint-source-index-in-trivia? source cursor)))
        (set! found cursor)
        (-= cursor 1)))
    found))

(define (lint-source-symbol-boundary? [source : (& source str)] [idx : i64]) : bool
  (let
    [source-len : i64 (string.string-length source)]
    (if (< idx 0)
      true
      (if (>= idx source-len)
        true
        (not (lexer.is-symbol-char (string.string-ref source idx)))))))

(define (lint-source-name-at?
  [source : (& source str)]
  [idx : i64]
  [name : (& name str)]) : bool
  (let
    [end : i64 (+ idx (string.string-length name))]
    (and
      (lint-source-prefix-at? source idx name)
      (lint-source-symbol-boundary? source (- idx 1))
      (lint-source-symbol-boundary? source end))))

;; Return the index just past a `;` comment, string literal or character
;; literal that starts at `idx`, or `idx` itself when none starts there.
(define (lint-source-trivia-end [source : (& source str)] [idx : i64] [n : i64]) : i64
  (let
    [c : char (string.string-ref source idx)]
    (cond
      [(= c ';') (lexer.scan-comment-end source (+ idx 1) n)]
      [(= c '"')
        (match (lexer.scan-str-end-result source (+ idx 1) n)
          [(Ok end) (+ end 1)]
          [(Err _) n])]
      [(= c '\'')
        (match (lexer.apostrophe-char-literal-result source idx n)
          [(Ok _ end) end]
          [(No) idx]
          [(Err _ _) idx])]
      [else idx])))

;; Whether `idx` lies inside a comment or a literal that starts on its line.
(define (lint-source-index-in-trivia? [source : (& source str)] [idx : i64]) : bool
  (let
    [n : i64 (string.string-length source)]
    [i : i64
      (array-ref lint-source-line-starts (lint-source-index-line-index idx))]
    [inside : bool false]
    (while (and (not inside) (< i idx))
      (let
        [skipped : i64 (lint-source-trivia-end source i n)]
        (cond
          [(> skipped idx) (set! inside true)]
          [(> skipped i) (set! i skipped)]
          [else (+= i 1)])))
    inside))

;; Find `name` as a whole symbol in code, skipping comments and literals.
(define (lint-source-find-name-from
  [source : (& source str)]
  [name : (& name str)]
  [idx : i64]) : i64
  (let
    [source-len : i64 (string.string-length source)]
    [found : i64 (- 0 1)]
    [i : i64 idx]
    (while (and (< found 0) (< i source-len))
      (let
        [skipped : i64 (lint-source-trivia-end source i source-len)]
        (cond
          [(> skipped i) (set! i skipped)]
          [(lint-source-name-at? source i name) (set! found i)]
          [else (+= i 1)])))
    found))

(define (lint-source-index-line [target : i64]) : i64
  (+ (lint-source-index-line-index target) 1))

(define (lint-source-index-col [target : i64]) : i64
  (let
    [line-index : i64 (lint-source-index-line-index target)]
    [start : i64 (array-ref lint-source-line-starts line-index)]
    (+ (- target start) 1)))

(define (lint-source-index-span
  [idx : i64]
  [width : i64]
  [fallback : ast.AstSourceSpan]) : ast.AstSourceSpan
  (if (< idx 0)
    fallback
    (let
      [line : i64 (lint-source-index-line idx)]
      [col : i64 (lint-source-index-col idx)]
      (ast.ast-source-span line col line (+ col width)))))

(define (lint-source-span-start-index
  [source : (& source str)]
  [span : ast.AstSourceSpan]) : i64
  (let
    [target-line : i64 (ast.ast-source-span-start-line span)]
    [target-col : i64 (ast.ast-source-span-start-col span)]
    [source-len : i64 (string.string-length source)]
    [line-start : i64 (lint-source-line-start target-line)]
    [next-line-start : i64 (lint-source-line-start (+ target-line 1))]
    [candidate : i64 (+ line-start (- target-col 1))]
    (if (or
      (< line-start 0)
      (<= target-col 0)
      (< candidate 0)
      (>= candidate source-len)
      (and (>= next-line-start 0) (>= candidate next-line-start)))
      (- 0 1)
      candidate)))

(define (lint-source-name-span-from
  [source : (& source str)]
  [name : (& name str)]
  [cursor : i64]
  [fallback : ast.AstSourceSpan]) : LintSourceNameSpan
  (let
    [found : i64 (lint-source-find-name-from source name cursor)]
    [width : i64 (string.string-length name)]
    (if (< found 0)
      (LintSourceNameSpan fallback cursor)
      (LintSourceNameSpan
        (lint-source-index-span found width fallback)
        (+ found width)))))

(define (lint-source-name-span-between
  [source : (& source str)]
  [name : (& name str)]
  [cursor : i64]
  [limit : i64]) : LintSourceNameSpan
  (let
    [found : i64 (lint-source-find-name-from source name cursor)]
    [width : i64 (string.string-length name)]
    (if (or (< found 0) (>= found limit))
      (LintSourceNameSpan (lint-no-span) cursor)
      (LintSourceNameSpan
        (lint-source-index-span found width (lint-no-span))
        (+ found width)))))

(defstruct LintNameCaseLocalScan
  (:lifetimes text)
  (state (LintUnusedVariableState text))
  (next-index i64))

(define (lint-unused-variable-scan-local-name
  [state : (LintUnusedVariableState lint-text)]
  [name : (& str)]
  [cursor : i64]
  [limit : i64]) : (LintNameCaseLocalScan lint-text)
  (let
    [found : LintSourceNameSpan
      (lint-source-name-span-between state.source name cursor limit)]
    (LintNameCaseLocalScan
      (lint-unused-variable-add-local-name-case state name found.span)
      found.next-index)))

(define (lint-unused-variable-scan-form-local-name
  [state : (LintUnusedVariableState lint-text)]
  [name : (& str)]
  [span : ast.AstSourceSpan]
  [form-head : String]) : (LintNameCaseLocalScan lint-text)
  (let
    [start : i64 (lint-source-span-start-index state.source span)]
    [limit : i64 (lint-source-span-end-index state.source span)]
    (if (or (< start 0) (< limit 0))
      (LintNameCaseLocalScan state 0)
      (lint-unused-variable-scan-local-name
        state
        name
        (+ start (string.string-length form-head))
        limit))))

(define (lint-name-case-pattern-add
  [source : (& source str)]
  [name : (& str)]
  [cursor : i64]
  [limit : i64]
  [findings : (&mut findings LintFindings)]
  [report : bool]) : i64
  (let
    [found : LintSourceNameSpan
      (lint-source-name-span-between source name cursor limit)]
    [span : ast.AstSourceSpan found.span]
    (when
      (and
        report
        (lint-name-case-source-span? span)
        (not (lint-name-case-qualified-symbol? name))
        (not (lint-name-case-local-kebab? (string.copy name))))
      (lint-findings-push! findings (lint-local-name-case-finding name span)))
    found.next-index))

(define (lint-name-case-pattern-list
  [patterns : (& patterns ast.AstPatternList)]
  [source : (& source str)]
  [cursor : i64]
  [limit : i64]
  [findings : (&mut findings LintFindings)]) : i64
  (let
    [next : i64 cursor]
    (for [index (iterator.range 0 patterns.len)]
      (set!
        next
        (lint-name-case-pattern
          (&
            (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback)))
          source
          next
          limit
          findings)))
    next))

(define (lint-name-case-pattern
  [pattern : (& pattern ast.AstPattern)]
  [source : (& source str)]
  [cursor : i64]
  [limit : i64]
  [findings : (&mut findings LintFindings)]) : i64
  (match pattern
    [(or (Var name _) (Binding name))
      (lint-name-case-pattern-add
        source
        (ci.intern-str name)
        cursor
        limit
        findings
        true)]
    [(or (Tuple items) (Array items) (Slice items _) (Or items) (Fields items)
         (Field _ items))
      (lint-name-case-pattern-list items source cursor limit findings)]
    [(Variant name items)
      (lint-name-case-pattern-list
        items
        source
        (lint-name-case-pattern-add
          source
          (ci.intern-str name)
          cursor
          limit
          findings
          false)
        limit
        findings)]
    [(or (Wildcard) (Literal _)) cursor]))

;; A bare match-arm symbol is syntactically ambiguous until typechecking: it
;; may be a nullary enum variant. Skip that root spelling, while constructor
;; payload patterns and nested tuple positions remain definite binder slots.
(define (lint-name-case-match-pattern
  [pattern : (& pattern ast.AstPattern)]
  [source : (& source str)]
  [cursor : i64]
  [limit : i64]
  [findings : (&mut findings LintFindings)]) : i64
  (match pattern
    [(Binding name)
      (lint-name-case-pattern-add
        source
        (ci.intern-str name)
        cursor
        limit
        findings
        false)]
    ;; Each alternative of a root or-pattern is itself a root.
    [(ast.AstPattern.Or items)
      (let
        [next : i64 cursor]
        (for [index (iterator.range 0 items.len)]
          (set!
            next
            (lint-name-case-match-pattern
              (&
                (ast.ast-pattern-list-get
                  items
                  index
                  (ast.ast-pattern-fallback)))
              source
              next
              limit
              findings)))
        next)]
    [_ (lint-name-case-pattern pattern source cursor limit findings)]))

(defstruct LintNameCaseDeclState
  (:lifetimes source)
  (source (& source str))
  (cursor i64)
  (findings LintFindings))

(define (lint-name-case-skip-space-comments
  [source : (& source str)]
  [start : i64]) : i64
  (let
    [n : i64 (string.string-length source)]
    [index : i64 start]
    [again : bool true]
    (while (and again (< index n))
      (set! again false)
      (set! index (source_text.source-text-skip-space source index n))
      (when
        (and (< index n) (= (string.string-ref source index) ';'))
        (set! index (source_text.source-text-skip-line source index n))
        (set! again true)))
    index))

;; Find a form head in source code, excluding text in comments and literals.
(define (lint-name-case-find-code-prefix-from
  [source : (& source str)]
  [needle : (& needle str)]
  [start : i64]) : i64
  (let
    [n : i64 (string.string-length source)]
    [index : i64 start]
    [found : i64 (- 0 1)]
    (while (and (< found 0) (< index n))
      (let
        [skipped : i64 (lint-source-trivia-end source index n)]
        (cond
          [(> skipped index) (set! index skipped)]
          [(lint-source-prefix-at? source index needle) (set! found index)]
          [else (+= index 1)])))
    found))

(define (lint-name-case-find-decl-name-from
  [source : (& source str)]
  [cursor : i64]
  [form : String]
  [name : (& name str)]
  [function-head : bool]) : LintSourceNameSpan
  (let
    [needle : String (str_cat.str-cat "(" form)]
    [n : i64 (string.string-length source)]
    [search : i64 cursor]
    [found : i64 (- 0 1)]
    (while (and (< found 0) (< search n))
      (let
        [form-index : i64
          (lint-name-case-find-code-prefix-from source needle search)]
        (if (< form-index 0)
          (set! search n)
          (let
            [after-form : i64
              (lint-name-case-skip-space-comments
                source
                (+ form-index (string.string-length needle)))]
            [name-index : i64
              (if function-head
                (if (and
                  (< after-form n)
                  (= (string.string-ref source after-form) '('))
                  (lint-name-case-skip-space-comments source (+ after-form 1))
                  (- 0 1))
                (if (and
                  (< after-form n)
                  (= (string.string-ref source after-form) '('))
                  (- 0 1)
                  after-form))]
            (if (and
              (>= name-index 0)
              (lint-source-name-at? source name-index name))
              (set! found name-index)
              (set! search (+ form-index 1)))))))
    (if (< found 0)
      (LintSourceNameSpan (lint-no-span) cursor)
      (LintSourceNameSpan
        (lint-source-index-span
          found
          (string.string-length name)
          (lint-no-span))
        (+ found (string.string-length name))))))

(define (lint-name-case-decl-state-add
  [state : (LintNameCaseDeclState source)]
  [form : String]
  [name : (& str)]
  [function-head : bool]
  [kind : i64]) : (LintNameCaseDeclState source)
  (let
    [found : LintSourceNameSpan
      (lint-name-case-find-decl-name-from
        state.source
        state.cursor
        form
        name
        function-head)]
    [span : ast.AstSourceSpan found.span]
    [valid : bool
      (cond
        [(= kind 0) (lint-name-case-kebab? (string.copy name))]
        [(= kind 1) (lint-name-case-kebab? (string.copy name))]
        [else (lint-name-case-upper-camel? (string.copy name))])]
    [next : LintFindings
      (if (or (not (lint-name-case-source-span? span)) valid)
        state.findings
        (lint-findings-add
          (cond
            [(= kind 0) (lint-global-name-case-finding name span)]
            [(= kind 1) (lint-function-name-case-finding name span)]
            [else (lint-type-name-case-finding name span)])
          state.findings))]
    (LintNameCaseDeclState state.source found.next-index next)))

(define (lint-name-case-decl-state-after-body
  [state : (LintNameCaseDeclState source)]
  [body : i64]) : (LintNameCaseDeclState source)
  (let
    [end : i64
      (lint-source-span-end-index state.source (lint-no-effect-span-id body))]
    (if (> end state.cursor)
      (begin
        (set! state.cursor end)
        state)
      state)))

(define (lint-name-case-in-decl
  [decl : ast.AstDecl]
  [state : (LintNameCaseDeclState source)]) : (LintNameCaseDeclState source)
  (match decl
    [(Def decl-meta name _ body)
      (lint-name-case-decl-state-after-body
        (lint-name-case-decl-state-add
          state
          "define"
          (ci.intern-str name)
          false
          0)
        body)]
    [(DefFn decl-meta name _ _ body _)
      (lint-name-case-decl-state-after-body
        (lint-name-case-decl-state-add
          state
          "define"
          (ci.intern-str name)
          true
          1)
        body)]
    [(DefMacro decl-meta name _ _ body)
      (lint-name-case-decl-state-after-body
        (lint-name-case-decl-state-add
          state
          "defmacro"
          (ci.intern-str name)
          true
          1)
        body)]
    [(DefDispatch decl-meta name _)
      (lint-name-case-decl-state-add
        state
        "defdispatch"
        (ci.intern-str name)
        false
        1)]
    [(or (DefStruct _ name _ _ _) (DefStructLifetimes _ name _ _ _ _))
      (lint-name-case-decl-state-add
        state
        "defstruct"
        (ci.intern-str name)
        false
        2)]
    [(or (DefEnum _ name _ _) (DefEnumLifetimes _ name _ _ _))
      (lint-name-case-decl-state-add
        state
        "defenum"
        (ci.intern-str name)
        false
        2)]
    [(ModuleBody _ body) (lint-name-case-in-decl-list (& (deref body)) state)]
    [(Unsafe inner) (lint-name-case-in-decl (deref inner) state)]
    [_ state]))

(define (lint-name-case-in-decl-list
  [decls : (& ast.AstDeclList)]
  [state : (LintNameCaseDeclState source)]) : (LintNameCaseDeclState source)
  (match (ast.ast-decl-list-step decls)
    [(Nil) state]
    [(Cons decl rest)
      (lint-name-case-in-decl-list (& rest) (lint-name-case-in-decl decl state))]))

(define (lint-name-case-in-decls
  [source : (& source str)]
  [decls : (& ast.AstDeclList)]
  [acc : LintFindings]) : LintFindings
  (let
    [state : (LintNameCaseDeclState source)
      (lint-name-case-in-decl-list decls (LintNameCaseDeclState source 0 acc))]
    state.findings))

(defstruct LintRedundantFunctionNameState
  (:lifetimes source)
  (source (& source str))
  (module-name String)
  (cursor i64)
  (findings LintFindings))

(define (lint-redundant-function-name-state
  [source : (& source str)]
  [module-name : String]
  [cursor : i64]
  [findings : LintFindings]) : (LintRedundantFunctionNameState source)
  (LintRedundantFunctionNameState source module-name cursor findings))

(define (lint-redundant-function-name-state-with-module
  [state : (LintRedundantFunctionNameState source)]
  [module-name : String]) : (LintRedundantFunctionNameState source)
  (lint-redundant-function-name-state
    state.source
    module-name
    state.cursor
    state.findings))

(define (lint-redundant-function-module-char-eq?
  [module-char : char]
  [name-char : char]) : bool
  (or (= module-char name-char) (and (= module-char '_') (= name-char '-'))))

(define (lint-redundant-function-module-prefix-at?
  [name : (& name str)]
  [module-name : (& module-name str)]
  [idx : i64]) : bool
  (let
    [module-len : i64 (string.string-length module-name)]
    (if (>= idx module-len)
      true
      (if (lint-redundant-function-module-char-eq?
        (string.string-ref module-name idx)
        (string.string-ref name idx))
        (lint-redundant-function-module-prefix-at? name module-name (+ idx 1))
        false))))

(define (lint-redundant-function-name?
  [module-name : (& module-name str)]
  [name : (& name str)]) : bool
  (let
    [module-len : i64 (string.string-length module-name)]
    [name-len : i64 (string.string-length name)]
    (and
      (> module-len 0)
      (> name-len (+ module-len 1))
      (lint-redundant-function-module-prefix-at? name module-name 0)
      (= (string.string-ref name module-len) '-'))))

(define (lint-redundant-function-name-add
  [state : (LintRedundantFunctionNameState source)]
  [name : (& str)]
  [fallback : ast.AstSourceSpan]) : (LintRedundantFunctionNameState source)
  (let
    [module-name : String (string.copy (& state.module-name))]
    (if (lint-redundant-function-name? module-name name)
      (let
        [found : LintSourceNameSpan
          (lint-source-name-span-from state.source name state.cursor fallback)]
        (lint-redundant-function-name-state
          state.source
          state.module-name
          found.next-index
          (lint-findings-add
            (lint-redundant-function-name-finding module-name name found.span)
            state.findings)))
      state)))

(define (lint-redundant-function-name-callee [expr : ast.AstExpr]) : String
  (match (ast.ast-expr-unspan (& expr))
    [(Var name) (ci.intern-str name)]
    [_ ""]))

(define (lint-redundant-function-name-generated-head
  [args : (& args ast.AstExprList)]) : String
  (if (= args.len 0)
    ""
    (match (ast.ast-expr-unspan
      (& (ast.ast-node-get (ast.ast-expr-list-get args 0 0))))
      [(Call fn-head _)
        (lint-redundant-function-name-callee (ast.ast-node-get fn-head))]
      [_ ""])))

(define (lint-redundant-function-name-literal-module
  [args : (& args ast.AstExprList)]) : String
  (if (= args.len 0)
    ""
    (match (ast.ast-expr-unspan
      (& (ast.ast-node-get (ast.ast-expr-list-get args 0 0))))
      [(Var name) (lint-module-default-alias (ci.intern-str name))]
      [_ ""])))

(define (lint-redundant-function-name-quoted-expr-list
  [exprs : (& exprs ast.AstExprList)]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (lint-redundant-function-name-quoted-expr-list-at exprs 0 state))

(define (lint-redundant-function-name-quoted-expr-list-at
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (if (>= index exprs.len)
    state
    (lint-redundant-function-name-quoted-expr-list-at
      exprs
      (+ index 1)
      (lint-redundant-function-name-quoted-expr
        (ast.ast-node-get (ast.ast-expr-list-get exprs index 0))
        state))))

(define (lint-redundant-function-name-macro-expr-list
  [exprs : ast.AstExprList]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (lint-redundant-function-name-macro-expr-list-at (& exprs) 0 state))

(define (lint-redundant-function-name-macro-expr-list-at
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (if (>= index exprs.len)
    state
    (lint-redundant-function-name-macro-expr-list-at
      exprs
      (+ index 1)
      (lint-redundant-function-name-macro-expr
        (ast.ast-node-get (ast.ast-expr-list-get exprs index 0))
        state))))

(define (lint-redundant-function-name-quoted-call
  [callee : String]
  [args : ast.AstExprList]
  [span : ast.AstSourceSpan]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (cond
    [(string.eq callee "module")
      (let
        [module-name : String
          (lint-redundant-function-name-literal-module args)]
        (if (string.eq module-name "")
          (lint-redundant-function-name-quoted-expr-list args state)
          (lint-redundant-function-name-quoted-expr-list
            args
            (lint-redundant-function-name-state-with-module state module-name))))]
    [(or (string.eq callee "define") (string.eq callee "defmacro"))
      (lint-redundant-function-name-quoted-expr-list
        args
        (lint-redundant-function-name-add
          state
          (lint-redundant-function-name-generated-head args)
          span))]
    [else (lint-redundant-function-name-quoted-expr-list args state)]))

(define (lint-redundant-function-name-quoted-expr
  [expr : ast.AstExpr]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (match expr
    [(Spanned inner span)
      (match (ast.ast-node-get inner)
        [(Call func args)
          (lint-redundant-function-name-quoted-call
            (lint-redundant-function-name-callee (ast.ast-node-get func))
            args
            span
            state)]
        [_
          (lint-redundant-function-name-quoted-expr
            (ast.ast-node-get inner)
            state)])]
    [(Call func args)
      (lint-redundant-function-name-quoted-call
        (lint-redundant-function-name-callee (ast.ast-node-get func))
        args
        (lint-no-span)
        state)]
    [(or (Begin exprs) (Unsafe exprs))
      (lint-redundant-function-name-quoted-expr-list exprs state)]
    [(If cond then-branch else-branch)
      (lint-redundant-function-name-quoted-expr
        (ast.ast-node-get else-branch)
        (lint-redundant-function-name-quoted-expr
          (ast.ast-node-get then-branch)
          (lint-redundant-function-name-quoted-expr
            (ast.ast-node-get cond)
            state)))]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let _ body)
          (lint-redundant-function-name-quoted-expr
            (ast.ast-node-get body)
            state)])]
    [(or (Quote inner) (Quasiquote inner))
      (lint-redundant-function-name-quoted-expr (ast.ast-node-get inner) state)]
    [(or (Unquote _) (UnquoteSplicing _)) state]
    [_ state]))

(define (lint-redundant-function-name-macro-expr
  [expr : ast.AstExpr]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (match expr
    [(Spanned inner _)
      (lint-redundant-function-name-macro-expr (ast.ast-node-get inner) state)]
    [(or (Quote inner) (Quasiquote inner))
      (lint-redundant-function-name-quoted-expr (ast.ast-node-get inner) state)]
    [(Call func args)
      (lint-redundant-function-name-macro-expr-list
        args
        (lint-redundant-function-name-macro-expr (ast.ast-node-get func) state))]
    [(If cond then-branch else-branch)
      (lint-redundant-function-name-macro-expr
        (ast.ast-node-get else-branch)
        (lint-redundant-function-name-macro-expr
          (ast.ast-node-get then-branch)
          (lint-redundant-function-name-macro-expr
            (ast.ast-node-get cond)
            state)))]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let bindings body)
          (lint-redundant-function-name-macro-expr
            (ast.ast-node-get body)
            (lint-redundant-function-name-macro-let-bindings bindings state))])]
    [(or (Begin exprs) (Unsafe exprs))
      (lint-redundant-function-name-macro-expr-list exprs state)]
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms)
          (lint-redundant-function-name-macro-match-arms
            arms
            (lint-redundant-function-name-macro-expr
              (ast.ast-node-get scrutinee)
              state))])]
    [_ state]))

(define (lint-redundant-function-name-macro-let-bindings
  [bindings : ast.AstLetBindingList]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (lint-redundant-function-name-macro-let-bindings-at (& bindings) state 0))

(define (lint-redundant-function-name-macro-let-bindings-at
  [bindings : (& bindings ast.AstLetBindingList)]
  [state : (LintRedundantFunctionNameState source)]
  [index : i64]) : (LintRedundantFunctionNameState source)
  (if (>= index (ast.ast-let-binding-list-len bindings))
    state
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding _ _ init)
        (lint-redundant-function-name-macro-let-bindings-at
          bindings
          (lint-redundant-function-name-macro-expr
            (ast.ast-node-get init)
            state)
          (+ index 1))])))

(define (lint-redundant-function-name-macro-match-arms
  [arms : ast.AstMatchArmList]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (lint-redundant-function-name-macro-match-arms-at (& arms) state 0))

(define (lint-redundant-function-name-macro-match-arms-at
  [arms : (& arms ast.AstMatchArmList)]
  [state : (LintRedundantFunctionNameState source)]
  [index : i64]) : (LintRedundantFunctionNameState source)
  (if (>= index arms.len)
    state
    (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
      [(Arm _ body)
        (lint-redundant-function-name-macro-match-arms-at
          arms
          (lint-redundant-function-name-macro-expr
            (ast.ast-node-get body)
            state)
          (+ index 1))])))

(define (lint-redundant-function-name-decl
  [decl : ast.AstDecl]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (match decl
    [(Module name)
      (lint-redundant-function-name-state-with-module
        state
        (lint-module-default-alias (ci.intern-str name)))]
    [(DefFn decl-meta name _ _ body _)
      (lint-redundant-function-name-add
        state
        (ci.intern-qualified-base name)
        (lint-no-effect-span-id body))]
    [(DefMacro decl-meta name _ _ body)
      (lint-redundant-function-name-macro-expr
        (ast.ast-node-get body)
        (lint-redundant-function-name-add
          state
          (ci.intern-qualified-base name)
          (lint-no-effect-span-id body)))]
    [(Unsafe inner) (lint-redundant-function-name-decl (deref inner) state)]
    [_ state]))

(define (lint-redundant-function-names-in-decl-list-state
  [decls : ast.AstDeclList]
  [state : (LintRedundantFunctionNameState source)]) : (LintRedundantFunctionNameState
    source)
  (match (ast.ast-decl-list-step decls)
    [(Nil) state]
    [(Cons decl rest)
      (lint-redundant-function-names-in-decl-list-state
        rest
        (lint-redundant-function-name-decl decl state))]))

(define (lint-redundant-function-names-in-decl-list
  [source : (& source str)]
  [decls : ast.AstDeclList]
  [acc : LintFindings]) : LintFindings
  (let
    [state : (LintRedundantFunctionNameState source)
      (lint-redundant-function-names-in-decl-list-state
        decls
        (lint-redundant-function-name-state source "" 0 acc))]
    state.findings))

(define (lint-redundant-function-names-in-program
  [source : (& source str)]
  [program : ast.AstProgram]
  [acc : LintFindings]) : LintFindings
  (match program
    [(Program decls-box)
      (lint-redundant-function-names-in-decl-list source (deref decls-box) acc)]))

;;; Staged boolean/`if` form rules (`noncanonical-boolean-expression` and
;;; `identical-if-branches`). The parser maps `not`, `=`, `!=` and `if` to
;;; Unary/Binary/If nodes through its fixed core dispatch, which no local or
;;; module binding can rebind, so only those nodes are matched (never a Call
;;; whose head merely spells an operator). Core macros such as cond, when,
;;; unless, and and or also lower to If, so a form is only reported when the
;;; source text at its span starts with the core spelling. Quoted and
;;; quasiquoted data and macro expansions are not visited.
;: Rule switches for the staged boolean/`if` pass. `branches-equal?` compares
;: two expression ids structurally (spans ignored); the driver supplies it so
;: this module stays independent of the CTFE structural equality.
(defstruct LintBooleanIfOptions
  (boolean? bool)
  (identical? bool)
  (branches-equal? (-> i64 i64 bool)))

(define (lint-boolean-if-forms-in-decls
  [source : (& source str)]
  [decls : (& decls ast.AstDeclList)]
  [options : (& options LintBooleanIfOptions)]
  [acc : LintFindings]) : LintFindings
  (lint-source-line-index-build! source)
  (lint-boolean-if-forms-in-decl-list source decls options acc))

(define (lint-boolean-if-forms-in-decl-list
  [source : (& source str)]
  [decls : (& decls ast.AstDeclList)]
  [options : (& options LintBooleanIfOptions)]
  [acc : LintFindings]) : LintFindings
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (set!
      acc
      (lint-boolean-if-forms-in-decl
        source
        (ast.ast-decl-list-ref-borrowed decls index)
        options
        acc)))
  acc)

(define (lint-boolean-if-forms-in-decl
  [source : (& source str)]
  [decl : (& decl ast.AstDecl)]
  [options : (& options LintBooleanIfOptions)]
  [acc : LintFindings]) : LintFindings
  (match decl
    [(or (Def _ _ _ body-box) (DefFn _ _ _ _ body-box _)
         (DefMacro _ _ _ _ body-box) (Test _ body-box _ _))
      (lint-boolean-if-forms-in-id source body-box options false acc)]
    [(Unsafe inner-box)
      (lint-boolean-if-forms-in-decl source (& (deref inner-box)) options acc)]
    [(ModuleBody _ body-box)
      (lint-boolean-if-forms-in-decl-list
        source
        (& (deref body-box))
        options
        acc)]
    [_ acc]))

;: Whether a finding added at or after `start` carries an edit.
(define (lint-findings-fix-added-since?
  [items : (& items LintFindings)]
  [start : i64]) : bool
  (for [index (iterator.range start items.len)]
    (match (& (array-ref items.slots index).fix)
      [(LintFixAvailable fix)
        (match (& fix.applicability)
          [(CompilerDiagnosticMachineApplicable) (return true)]
          [_ unit])]
      [_ unit]))
  false)

;; `covered?` is true below a finding that already carries a machine-applicable
;; edit: a nested finding is still reported, but its overlapping edit is
;; withheld so one batch stays publishable; the next fix run offers it. A
;; less certain enclosing suggestion covers nothing, so machine-only runs keep
;; the nested edits; the planner withholds the suggestion when both are
;; admitted.
(define (lint-boolean-if-forms-in-id
  [source : (& source str)]
  [id : i64]
  [options : (& options LintBooleanIfOptions)]
  [covered? : bool]
  [acc : LintFindings]) : LintFindings
  (match (ast.ast-node-get id)
    [(Spanned inner span)
      (let
        [start : i64 acc.len]
        [checked : LintFindings
          (lint-boolean-if-form-check source inner span options covered? acc)]
        [inner-covered? : bool
          (or covered? (lint-findings-fix-added-since? (& checked) start))]
        (lint-boolean-if-forms-in-id
          source
          inner
          options
          inner-covered?
          checked))]
    [(or (Quote _) (Quasiquote _) (MacroExpansion _ _ _)) acc]
    [_
      (let
        [children : ast.AstExprList
          (ast.ast-expr-child-ids (ast.ast-node-get id))]
        (for [index (iterator.range 0 (ast.ast-expr-list-len (& children)))]
          (set!
            acc
            (lint-boolean-if-forms-in-id
              source
              (ast.ast-expr-list-get (& children) index 0)
              options
              covered?
              acc)))
        acc)]))

;: The source text covered by `span`, or "" when it is not editable text.
(define (lint-source-span-text
  [source : (& source str)]
  [span : ast.AstSourceSpan]) : String
  (let
    [start : i64 (lint-source-span-start-index source span)]
    [last : i64 (lint-source-span-end-index source span)]
    (if (or (< start 0) (< last start) (>= last (string.string-length source)))
      ""
      (string.substring source start (+ (- last start) 1)))))

;: Whether the source at `span` is the list form `(head ...)` spelled in source.
(define (lint-source-span-form-head?
  [source : (& source str)]
  [span : ast.AstSourceSpan]
  [head : (& head str)]) : bool
  (let
    [start : i64 (lint-source-span-start-index source span)]
    [head-len : i64 (string.string-length head)]
    [after : i64 (+ start head-len)]
    (and
      (>= start 0)
      (< after (string.string-length source))
      (string.eq (string.substring source start head-len) head)
      (lint-source-delimiter-byte? (string.string-ref source after)))))

(define (lint-source-delimiter-byte? [c : char]) : bool
  (or (= c ' ') (= c '\t') (= c '\n') (= c '\r')))

;: The source span carried by expression `id`, when it has one.
(define (lint-expr-id-span [id : i64]) : ast.AstSourceSpan
  (match (ast.ast-node-get id)
    [(Spanned _ span) span]
    [_ (lint-no-span)]))

;: Index of the last byte of the atom starting at `start`: a string or char
;: literal through its closing quote, otherwise up to the next delimiter or
;: bracket. A char literal's first body byte is never its closing quote, so
;: `'''` and `'('` scan whole.
(define (lint-source-atom-last [source : (& source str)] [start : i64]) : i64
  (let
    [len : i64 (string.string-length source)]
    [open : char (string.string-ref source start)]
    [i : i64
      (if (and
        (= open '\'')
        (< (+ start 1) len)
        (!= (string.string-ref source (+ start 1)) '\\'))
        (+ start 2)
        (+ start 1))]
    (if (or (= open '"') (= open '\''))
      (begin
        (while (and (< i len) (!= (string.string-ref source i) open))
          (+=
            i
            (if (= (string.string-ref source i) '\\')
              2
              1)))
        (if (< i len)
          i
          (- len 1)))
      (begin
        (while (and
          (< i len)
          (not (lint-source-delimiter-byte? (string.string-ref source i)))
          (!= (string.string-ref source i) '(')
          (!= (string.string-ref source i) ')')
          (!= (string.string-ref source i) '[')
          (!= (string.string-ref source i) ']')
          (!= (string.string-ref source i) ';'))
          (+= i 1))
        (- i 1)))))

;: Source text of expression `id`. Leaf atoms may carry a point span at their
;: first byte; extend those over the whole atom.
(define (lint-expr-id-text [source : (& source str)] [id : i64]) : String
  (let
    [span : ast.AstSourceSpan (lint-expr-id-span id)]
    [start : i64 (lint-source-span-start-index source span)]
    (cond
      [(<= (ast.ast-source-span-start-line span) 0) ""]
      [(and
          (>= start 0)
          (=
            (ast.ast-source-span-start-line span)
            (ast.ast-source-span-end-line span))
          (=
            (ast.ast-source-span-start-col span)
            (ast.ast-source-span-end-col span))
          (!= (string.string-ref source start) '(')
          (!= (string.string-ref source start) '['))
        (string.substring
          source
          start
          (+ (- (lint-source-atom-last source start) start) 1))]
      [else (lint-source-span-text source span)])))

(define (lint-expr-id-bool-literal [id : i64]) : i64
  ;; 1 for `true`, 0 for `false`, -1 for anything else.
  (match (ast.ast-expr-unspan (& (ast.ast-node-get id)))
    [(Literal (Bool value))
      (if value
        1
        0)]
    [_ (- 0 1)]))

(define (lint-boolean-if-form-check
  [source : (& source str)]
  [id : i64]
  [span : ast.AstSourceSpan]
  [options : (& options LintBooleanIfOptions)]
  [covered? : bool]
  [acc : LintFindings]) : LintFindings
  (match (ast.ast-node-get id)
    [(Unary (Not) operand)
      (if (and
        options.boolean?
        (lint-source-span-form-head? source span "(not"))
        (match (ast.ast-node-get operand)
          [(Spanned inner-box inner-span)
            (match (ast.ast-node-get inner-box)
              [(Binary (Eq) left right)
                (if (lint-source-span-form-head? source inner-span "(=")
                  (lint-noncanonical-boolean-add
                    source
                    span
                    "(!="
                    (lint-expr-id-text source left)
                    (lint-expr-id-text source right)
                    covered?
                    acc)
                  acc)]
              [(Binary (Ne) left right)
                (if (lint-source-span-form-head? source inner-span "(!=")
                  (lint-noncanonical-boolean-add
                    source
                    span
                    "(="
                    (lint-expr-id-text source left)
                    (lint-expr-id-text source right)
                    covered?
                    acc)
                  acc)]
              [_ acc])]
          [_ acc])
        acc)]
    [(If cond-id then-id else-id)
      (if (lint-source-span-form-head? source span "(if")
        (let
          [then-bool : i64 (lint-expr-id-bool-literal then-id)]
          [else-bool : i64 (lint-expr-id-bool-literal else-id)]
          [with-boolean : LintFindings
            (cond
              [(not options.boolean?) acc]
              [(and (= then-bool 1) (= else-bool 0))
                (lint-noncanonical-boolean-add
                  source
                  span
                  ""
                  (lint-expr-id-text source cond-id)
                  ""
                  covered?
                  acc)]
              [(and (= then-bool 0) (= else-bool 1))
                (lint-noncanonical-boolean-add
                  source
                  span
                  "(not"
                  (lint-expr-id-text source cond-id)
                  ""
                  covered?
                  acc)]
              [else acc])]
          (if (and
            options.identical?
            (options.branches-equal? then-id else-id)
            (not (lint-if-branches-spell-cfg? source span cond-id)))
            (lint-findings-add
              (lint-identical-if-finding source span cond-id then-id covered?)
              with-boolean)
            with-boolean))
        acc)]
    [_ acc]))

;: The `identical-if-branches` finding for `(if c a a)` at `span`. A label on
;: the condition says it still runs. The fix keeps its single evaluation: an
;: atomic condition, which has no effect to lose, is dropped by a
;: machine-applicable edit to the shared branch; any other condition is
;: sequenced before that branch, `(begin c a)`, as a maybe-incorrect
;: suggestion a human confirms. A comment the edit would drop, an enclosing
;: edit, or a form with no editable text withholds the fix.
(define (lint-identical-if-finding
  [source : (& source str)]
  [span : ast.AstSourceSpan]
  [cond-id : i64]
  [then-id : i64]
  [covered? : bool]) : LintFinding
  (let
    [cond-text : String (lint-expr-id-text source cond-id)]
    [then-text : String (lint-expr-id-text source then-id)]
    [original : String (lint-source-span-text source span)]
    [atomic? : bool (lint-if-condition-atomic? cond-id (& cond-text))]
    [label : cdiag.CompilerDiagnosticLabelList
      (lint-identical-if-condition-label cond-id (& cond-text))]
    [replacement : String
      (if atomic?
        (string.copy (& then-text))
        (str_cat.str-cat
          "(begin "
          (string.copy (& cond-text))
          " "
          (string.copy (& then-text))
          ")"))]
    (LintFinding
      ""
      (lint-rule-identical-if-branches-message)
      (lint-rule-identical-if-branches-id)
      0
      span
      (cond
        [(or
            (string.eq cond-text "")
            (string.eq then-text "")
            (string.eq original ""))
          (LintFixUnavailable
            "condition-still-evaluated"
            "the form has no editable source; sequence the condition by hand before one body")]
        [(>
            (lint-source-semicolon-count (& original))
            (lint-source-semicolon-count (& replacement)))
          (LintFixUnavailable
            "comment-in-replaced-region"
            "the replaced region holds a comment; rewrite it by hand")]
        [covered?
          (LintFixUnavailable
            "overlaps-enclosing-fix"
            "an enclosing finding's edit replaces this region; rerun the fix afterwards")]
        [else
          (LintFixAvailable
            (cdiag.compiler-diagnostic-fix-new
              (if atomic?
                "drop the condition, which has no effect, and keep one branch"
                "evaluate the condition once, then the single branch")
              (if atomic?
                CompilerDiagnosticMachineApplicable
                CompilerDiagnosticMaybeIncorrect)
              (cdiag.CompilerDiagnosticTextEditSeq
                (__tl_make-array
                  (cdiag.compiler-diagnostic-text-edit-new
                    (cdiag.CompilerDiagnosticSpan
                      ""
                      (ast.ast-source-span-start-line span)
                      (ast.ast-source-span-start-col span)
                      (ast.ast-source-span-end-line span)
                      (+ (ast.ast-source-span-end-col span) 1))
                    replacement))
                1)))])
      label)))

;: Whether dropping the `if` condition `id` (source `text`) is provably safe:
;: a boolean literal or an unqualified variable read. Reading a `bool` copies
;: it, so no call, mutation, check, panic, move or borrow is removed.
(define (lint-if-condition-atomic? [id : i64] [text : (& text str)]) : bool
  (match (ast.ast-expr-unspan (& (ast.ast-node-get id)))
    [(Literal (Bool _)) true]
    [(Var _) (not (string.contains text "."))]
    [_ false]))

;: The secondary label on the condition of an `identical-if-branches` finding,
;: or no label when the condition has no source span. An atom's point span
;: is widened over its single-line `text`.
(define (lint-identical-if-condition-label [id : i64] [text : (& text str)]) : cdiag.CompilerDiagnosticLabelList
  (let
    [span : ast.AstSourceSpan (lint-expr-id-span id)]
    [start-line : i64 (ast.ast-source-span-start-line span)]
    [start-col : i64 (ast.ast-source-span-start-col span)]
    [point? : bool
      (and
        (= start-line (ast.ast-source-span-end-line span))
        (= start-col (ast.ast-source-span-end-col span)))]
    (if (<= start-line 0)
      (cdiag.compiler-diagnostic-label-list-empty)
      (cdiag.compiler-diagnostic-label-list-prepend
        (cdiag.CompilerDiagnosticLabel
          (cdiag.CompilerDiagnosticSpan
            ""
            start-line
            start-col
            (ast.ast-source-span-end-line span)
            (if (and point? (> (string.string-length text) 0))
              (+ start-col (- (string.string-length text) 1))
              (ast.ast-source-span-end-col span)))
          (CompilerDiagnosticSomeString
            (lint-identical-if-condition-label-text))
          CompilerDiagnosticNoString)
        (cdiag.compiler-diagnostic-label-list-empty)))))

(define (lint-identical-if-condition-label-text) : String
  "this condition is still evaluated even though both branches are the same")

;: Whether the branches of the `if` at `span` (the source after condition
;: `cond-id`) spell a `(cfg` form. Branches are compared after cfg resolution,
;: so equal branches there may still differ on another target.
(define (lint-if-branches-spell-cfg?
  [source : (& source str)]
  [span : ast.AstSourceSpan]
  [cond-id : i64]) : bool
  (let
    [cond-start : i64
      (lint-source-span-start-index source (lint-expr-id-span cond-id))]
    [from : i64
      (if (>= cond-start 0)
        (+ cond-start (string.string-length (lint-expr-id-text source cond-id)))
        (lint-source-span-start-index source span))]
    [last : i64 (lint-source-span-end-index source span)]
    (if (or (< from 0) (< last from) (>= last (string.string-length source)))
      false
      (let
        [branches : String (string.substring source from (+ (- last from) 1))]
        (string.contains (& branches) "(cfg")))))

;: Number of `;` bytes in `text`. Operand text is kept byte for byte, so a
;: replaced region with more of them than its replacement drops a comment.
(define (lint-source-semicolon-count [text : (& text str)]) : i64
  (let
    [count : i64 0]
    (for [i (iterator.range 0 (string.string-length text))]
      (when (= (string.string-ref text i) ';') (+= count 1)))
    count))

;: Report one noncanonical boolean form at `span`. `head` is the replacement
;: call head ("" for the bare condition); `first` and `second` are operand
;: source texts ("" when absent). A missing operand text means the form is not
;: editable source, so nothing is reported. `covered?` withholds the edit
;: when an enclosing finding already replaces this region.
(define (lint-noncanonical-boolean-add
  [source : (& source str)]
  [span : ast.AstSourceSpan]
  [head : String]
  [first : String]
  [second : String]
  [covered? : bool]
  [acc : LintFindings]) : LintFindings
  (if (or
    (string.eq first "")
    (and
      (or (string.eq head "(!=") (string.eq head "(="))
      (string.eq second "")))
    acc
    (let
      [replacement : String
        (cond
          [(string.eq head "") first]
          [(string.eq second "") (str_cat.str-cat head " " first ")")]
          [else (str_cat.str-cat head " " first " " second ")")])]
      [original : String (lint-source-span-text source span)]
      (lint-findings-add
        (lint-finding-new
          ""
          (str_cat.str-cat
            "noncanonical boolean expression: replace with "
            (string.copy (& replacement)))
          (lint-rule-noncanonical-boolean-expression-id)
          0
          span
          (cond
            [(or
                (string.eq original "")
                (>
                  (lint-source-semicolon-count (& original))
                  (lint-source-semicolon-count (& replacement))))
              (LintFixUnavailable
                "comment-in-replaced-region"
                "the replaced region holds a comment; rewrite it by hand")]
            [covered?
              (LintFixUnavailable
                "overlaps-enclosing-fix"
                "an enclosing finding's edit replaces this region; rerun the fix afterwards")]
            [else
              (LintFixAvailable
                (cdiag.compiler-diagnostic-fix-new
                  (str_cat.str-cat
                    "replace with "
                    (string.copy (& replacement)))
                  CompilerDiagnosticMachineApplicable
                  (cdiag.CompilerDiagnosticTextEditSeq
                    (__tl_make-array
                      (cdiag.compiler-diagnostic-text-edit-new
                        (cdiag.CompilerDiagnosticSpan
                          ""
                          (ast.ast-source-span-start-line span)
                          (ast.ast-source-span-start-col span)
                          (ast.ast-source-span-end-line span)
                          (+ (ast.ast-source-span-end-col span) 1))
                        (string.copy (& replacement))))
                    1)))]))
        acc))))

(define (lint-unused-variable-binding
  [name : (& str)]
  [span : ast.AstSourceSpan]
  [reportable : bool]
  [type-operand : bool]) : LintUnusedVariableBinding
  (LintUnusedVariableBinding
    (string.copy name)
    span
    false
    reportable
    type-operand))

(define (lint-unused-variable-binding-push!
  [bindings : (&mut bindings LintUnusedVariableBindingList)]
  [binding : LintUnusedVariableBinding]) : unit
  (let
    [n : i64 bindings.len]
    (when
      (>= n (array-length bindings.slots))
      (let
        [bigger : (__tl_dyn-array LintUnusedVariableBinding)
          (__tl_make-array
            LintUnusedVariableBinding
            (lint-grown-capacity (array-length bindings.slots)))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view (& bindings.slots) index)))
        (set! bindings.slots bigger)))
    (set! (array-ref bindings.slots n) binding)
    (set! bindings.len (+ n 1))))

(define (lint-unused-variable-binding-push
  [bindings : LintUnusedVariableBindingList]
  [binding : LintUnusedVariableBinding]) : LintUnusedVariableBindingList
  (let
    [out : LintUnusedVariableBindingList
      (LintUnusedVariableBindingList bindings.slots bindings.len)]
    (lint-unused-variable-binding-push! (&mut out) binding)
    out))

(define (lint-unused-variable-frame-push!
  [frames : (&mut frames LintUnusedVariableFrameList)]
  [bindings : LintUnusedVariableBindingList]) : unit
  (let
    [n : i64 frames.len]
    (when
      (>= n (array-length frames.slots))
      (let
        [bigger : (__tl_dyn-array LintUnusedVariableBindingList)
          (__tl_make-array
            LintUnusedVariableBindingList
            (lint-grown-capacity (array-length frames.slots)))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view (& frames.slots) index)))
        (set! frames.slots bigger)))
    (set! (array-ref frames.slots n) bindings)
    (set! frames.len (+ n 1))))

(define (lint-name-case-source-span? [span : ast.AstSourceSpan]) : bool
  (and
    (> (ast.ast-source-span-start-line span) 0)
    (> (ast.ast-source-span-start-col span) 0)))

(define (lint-unused-variable-add-local-name-case
  [state : (LintUnusedVariableState lint-text)]
  [name : (& str)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (when
    (and
      state.name-case
      (lint-name-case-source-span? span)
      (not (lint-name-case-local-kebab? (string.copy name))))
    (lint-findings-push!
      (&mut state.findings)
      (lint-local-name-case-finding name span)))
  state)

(define (lint-unused-variable-add-binding-name-cases
  [state : (LintUnusedVariableState lint-text)]
  [bindings : (& bindings LintUnusedVariableBindingList)]) : (LintUnusedVariableState
    lint-text)
  (let
    [index : i64 bindings.len]
    (while (> index 0)
      (set! index (- index 1))
      (let
        [binding : (& bindings LintUnusedVariableBinding)
          (& (array-ref bindings.slots index))]
        [valid : bool
          (if binding.type-operand
            (lint-name-case-type-operand? (string.copy binding.name))
            (lint-name-case-local-kebab? (string.copy binding.name)))]
        (when
          (and
            state.name-case
            (lint-name-case-source-span? (deref (& binding.span)))
            (not valid))
          (lint-findings-push!
            (&mut state.findings)
            (lint-local-name-case-finding binding.name (deref (& binding.span)))))))
    state))

;: Mark the innermost binding of `name` used; false when no frame binds it.
(define (lint-unused-variable-mark-frames!
  [frames : (&mut frames LintUnusedVariableFrameList)]
  [name : (& str)]) : bool
  (let
    [index : i64 frames.len]
    (while (> index 0)
      (set! index (- index 1))
      (let
        [found : i64
          (lint-unused-variable-binding-index
            (& (array-ref frames.slots index))
            name
            (- (array-ref frames.slots index).len 1))]
        (when
          (>= found 0)
          (set!
            (array-ref (array-ref frames.slots index).slots found).used
            true)
          (return true))))
    false))

(define (lint-unused-variable-read-name
  [state : (LintUnusedVariableState lint-text)]
  [name : (& str)]) : (LintUnusedVariableState lint-text)
  (lint-unused-variable-mark-frames! (&mut state.frames) name)
  state)

(define (lint-unused-variable-read-id
  [state : (LintUnusedVariableState lint-text)]
  [name : i64]) : (LintUnusedVariableState lint-text)
  (lint-unused-variable-read-name state (ci.intern-str name)))

(define (lint-unused-variable-first-dot-index [text : (& text str)]) : i64
  (let
    [n : i64 (string.string-length text)]
    [idx : i64 0]
    [found : i64 (- 0 1)]
    (while (and (< found 0) (< idx n))
      (if (= (string.string-ref text idx) '.')
        (set! found idx)
        (+= idx 1)))
    found))

(define (lint-unused-variable-read-dotted-base
  [state : (LintUnusedVariableState lint-text)]
  [name : (& name str)]) : (LintUnusedVariableState lint-text)
  (let
    [dot : i64 (lint-unused-variable-first-dot-index name)]
    (if (> dot 0)
      (lint-unused-variable-read-name state (string.substring name 0 dot))
      state)))

(define (lint-unused-variable-read-var-name
  [state : (LintUnusedVariableState lint-text)]
  [name : (& str)]) : (LintUnusedVariableState lint-text)
  (lint-unused-variable-read-dotted-base
    (lint-unused-variable-read-name state name)
    name))

(define (lint-unused-variable-read-var-id
  [state : (LintUnusedVariableState lint-text)]
  [name : i64]) : (LintUnusedVariableState lint-text)
  (lint-unused-variable-read-var-name state (ci.intern-str name)))

(define (lint-unused-variable-add-to-current-frame
  [state : (LintUnusedVariableState lint-text)]
  [binding : LintUnusedVariableBinding]) : (LintUnusedVariableState lint-text)
  (let
    [top : i64 (- state.frames.len 1)]
    (if (< top 0)
      (lint-unused-variable-push-frame
        state
        (lint-unused-variable-binding-push
          (lint-unused-variable-bindings-empty)
          binding))
      (begin
        (lint-unused-variable-binding-push!
          (&mut (array-ref state.frames.slots top))
          binding)
        state))))

(define (lint-unused-variable-push-frame
  [state : (LintUnusedVariableState lint-text)]
  [bindings : LintUnusedVariableBindingList]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-frame-push! (&mut state.frames) bindings)
  state)

;; Drop the innermost frame, reporting its unused bindings newest first.
(define (lint-unused-variable-pop-frame
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (let
    [top : i64 (- state.frames.len 1)]
    (when
      (>= top 0)
      (when
        state.report-unused
        (let
          [bindings : (& state LintUnusedVariableBindingList)
            (& (array-ref state.frames.slots top))]
          [index : i64 bindings.len]
          (while (> index 0)
            (set! index (- index 1))
            (let
              [binding : (& state LintUnusedVariableBinding)
                (& (array-ref bindings.slots index))]
              (when
                (and
                  binding.reportable
                  (not binding.used)
                  (not (lint-underscore-prefixed? binding.name)))
                (lint-findings-push!
                  (&mut state.findings)
                  (lint-unused-variable-finding
                    binding.name
                    (deref (& binding.span)))))))))
      (set! state.frames.len top))
    state))

(define (lint-unused-variable-param-bindings
  [params : (& params ast.AstParamList)]
  [source : (& source str)]
  [cursor : i64]
  [fallback : ast.AstSourceSpan]
  [reportable : bool]) : LintUnusedVariableBindingBuild
  (lint-unused-variable-param-bindings-at
    params
    source
    cursor
    fallback
    reportable
    (__tl_make-array LintUnusedVariableBinding (ast.ast-param-list-len params))))

;; Params are scanned in signature order so the source cursor advances, but the
;; slot order is reversed: the first param ends up in the last slot, where the
;; counting-down walks see it first.
(define (lint-unused-variable-param-bindings-at
  [params : (& params ast.AstParamList)]
  [source : (& source str)]
  [cursor : i64]
  [fallback : ast.AstSourceSpan]
  [reportable : bool]
  [slots : (__tl_dyn-array LintUnusedVariableBinding)]) : LintUnusedVariableBindingBuild
  (for [index (iterator.range 0 (array-length slots))]
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param name ty is-comptime)
        (let
          [text : String (ci.intern-str name)]
          [found : LintSourceNameSpan
            (lint-source-name-span-from source text cursor fallback)]
          (set!
            (array-ref slots (- (array-length slots) (+ index 1)))
            (lint-unused-variable-binding
              text
              found.span
              reportable
              (and
                is-comptime
                (match ty
                  [(Var type-name) (string.eq (ci.intern-str type-name) "type")]
                  [_ false]))))
          (set! cursor found.next-index))]))
  (let
    [n : i64 (array-length slots)]
    (LintUnusedVariableBindingBuild
      (LintUnusedVariableBindingList slots n)
      cursor)))

(define (lint-unused-variable-macro-param-bindings
  [params : (& params ast.AstMacroParamList)]
  [source : (& source str)]
  [cursor : i64]
  [fallback : ast.AstSourceSpan]
  [reportable : bool]) : LintUnusedVariableBindingBuild
  (lint-unused-variable-macro-param-bindings-at
    params
    source
    cursor
    fallback
    reportable
    (__tl_make-array
      LintUnusedVariableBinding
      (ast.ast-macro-param-list-len params))))

(define (lint-unused-variable-macro-param-bindings-at
  [params : (& params ast.AstMacroParamList)]
  [source : (& source str)]
  [cursor : i64]
  [fallback : ast.AstSourceSpan]
  [reportable : bool]
  [slots : (__tl_dyn-array LintUnusedVariableBinding)]) : LintUnusedVariableBindingBuild
  (for [index (iterator.range 0 (array-length slots))]
    (match (ast.ast-macro-param-list-get
      params
      index
      (ast.ast-macro-param-fallback))
      [(Param name ty _ _)
        (let
          [text : String (ci.intern-str name)]
          [found : LintSourceNameSpan
            (lint-source-name-span-from source text cursor fallback)]
          (set!
            (array-ref slots (- (array-length slots) (+ index 1)))
            (lint-unused-variable-binding
              text
              found.span
              reportable
              (match ty
                [(Var type-name) (string.eq (ci.intern-str type-name) "type")]
                [_ false])))
          (set! cursor found.next-index))]))
  (let
    [n : i64 (array-length slots)]
    (LintUnusedVariableBindingBuild
      (LintUnusedVariableBindingList slots n)
      cursor)))

(define (lint-unused-variable-pattern-list-bindings
  [patterns : (& patterns ast.AstPatternList)]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-pattern-list-bindings-at patterns state 0))

(define (lint-unused-variable-pattern-list-bindings-at
  [patterns : (& patterns ast.AstPatternList)]
  [state : (LintUnusedVariableState lint-text)]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index patterns.len)
    state
    (lint-unused-variable-pattern-list-bindings-at
      patterns
      (lint-unused-variable-pattern-bindings
        (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback))
        state)
      (+ index 1))))

(define (lint-unused-variable-type-list
  [items : (& items ast.AstTypeList)]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-type-list-at items state 0))

(define (lint-unused-variable-type-list-at
  [items : (& items ast.AstTypeList)]
  [state : (LintUnusedVariableState lint-text)]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index (ast.ast-type-list-len items))
    state
    (lint-unused-variable-type-list-at
      items
      (lint-unused-variable-type
        (ast.ty-node-get
          (ast.ast-type-list-get items index (ast.ast-type-id-fallback)))
        state)
      (+ index 1))))

(define (lint-unused-variable-lifetime-list
  [items : (& items ast.AstLifetimeList)]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-lifetime-list-at items state 0))

(define (lint-unused-variable-lifetime-list-at
  [items : (& items ast.AstLifetimeList)]
  [state : (LintUnusedVariableState lint-text)]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index (ast.ast-lifetime-list-len items))
    state
    (lint-unused-variable-lifetime-list-at
      items
      (lint-unused-variable-read-id
        state
        (ast.ast-lifetime-list-get items index (ast.ast-lifetime-fallback)))
      (+ index 1))))

(define (lint-unused-variable-type-lifetime
  [name : i64]
  [inner : i64]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-type
    (ast.ty-node-get inner)
    (lint-unused-variable-read-id state name)))

(define (lint-unused-variable-type
  [ty : ast.AstType]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (match ty
    [(Func args ret)
      (lint-unused-variable-type
        (ast.ty-node-get ret)
        (lint-unused-variable-type-list (& (ast.ty-node-type-list args)) state))]
    [(or (CFunc signature _) (Array signature _) (DynArray signature)
         (Box signature) (Ptr signature) (MutPtr signature))
      (lint-unused-variable-type (ast.ty-node-get signature) state)]
    [(Tuple items)
      (lint-unused-variable-type-list (& (ast.ty-node-type-list items)) state)]
    [(or (Region name inner) (Invalidate name inner) (Ref name inner)
         (MutRef name inner))
      (lint-unused-variable-type-lifetime name inner state)]
    [(or (EnumArgs _ lifetimes) (StructArgs _ lifetimes))
      (lint-unused-variable-lifetime-list
        (& (ast.ty-node-lifetimes lifetimes))
        state)]
    [(Var name) (lint-unused-variable-read-id state name)]
    [(VarArgs name lifetimes)
      (lint-unused-variable-lifetime-list
        (& (ast.ty-node-lifetimes lifetimes))
        (lint-unused-variable-read-id state name))]
    [_ state]))

(define (lint-unused-variable-maybe-type
  [maybe-ty : ast.AstMaybeType]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (match maybe-ty
    [(No) state]
    [(Some ty) (lint-unused-variable-type ty state)]))

(define (lint-unused-variable-param-types
  [params : ast.AstParamList]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-param-types-at (& params) state 0))

(define (lint-unused-variable-param-types-at
  [params : (& params ast.AstParamList)]
  [state : (LintUnusedVariableState lint-text)]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index (ast.ast-param-list-len params))
    state
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param _ ty _)
        (lint-unused-variable-param-types-at
          params
          (lint-unused-variable-type ty state)
          (+ index 1))])))

(define (lint-unused-variable-macro-param-types
  [params : ast.AstMacroParamList]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-macro-param-types-at (& params) state 0))

(define (lint-unused-variable-macro-param-types-at
  [params : (& params ast.AstMacroParamList)]
  [state : (LintUnusedVariableState lint-text)]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index (ast.ast-macro-param-list-len params))
    state
    (match (ast.ast-macro-param-list-get
      params
      index
      (ast.ast-macro-param-fallback))
      [(Param _ ty _ _)
        (lint-unused-variable-macro-param-types-at
          params
          (lint-unused-variable-type ty state)
          (+ index 1))])))

(define (lint-unused-variable-borrow-lifetime
  [lifetime : ast.AstBorrowLifetime]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (match lifetime
    [(Inferred) state]
    [(Named name) (lint-unused-variable-read-id state name)]))

(define (lint-unused-variable-pattern-bindings
  [pattern : ast.AstPattern]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (match pattern
    [(Var name maybe-ty)
      (lint-unused-variable-add-to-current-frame
        (lint-unused-variable-maybe-type maybe-ty state)
        (lint-unused-variable-binding
          (ci.intern-str name)
          (lint-no-span)
          false
          false))]
    [(or (Tuple items) (Array items) (Slice items _) (Fields items)
         (Field _ items) (Variant _ items))
      (lint-unused-variable-pattern-list-bindings (deref items) state)]
    [(Binding name)
      (lint-unused-variable-add-to-current-frame
        state
        (lint-unused-variable-binding
          (ci.intern-str name)
          (lint-no-span)
          false
          false))]
    ;; Every alternative binds the same names, so the first one stands for
    ;; them all; adding each would leave the others' copies unused.
    [(Or items)
      (lint-unused-variable-pattern-bindings
        (ast.ast-pattern-list-get (deref items) 0 (ast.ast-pattern-fallback))
        state)]
    [(or (Wildcard) (Literal _)) state]))

(define (lint-unused-variable-expr-list
  [exprs : ast.AstExprList]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-expr-list-at (& exprs) 0 state))

(define (lint-unused-variable-expr-list-at
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (if (>= index exprs.len)
    state
    (lint-unused-variable-expr-list-at
      exprs
      (+ index 1)
      (lint-unused-variable-expr
        (ast.ast-expr-list-get exprs index 0)
        state
        (lint-no-span)))))

(define (lint-unused-variable-quasiquote-let-bindings
  [bindings : ast.AstLetBindingList]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (lint-unused-variable-quasiquote-let-bindings-at (& bindings) state 0))

(define (lint-unused-variable-quasiquote-let-bindings-at
  [bindings : (& bindings ast.AstLetBindingList)]
  [state : (LintUnusedVariableState lint-text)]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index (ast.ast-let-binding-list-len bindings))
    state
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding _ maybe-ty init)
        (lint-unused-variable-quasiquote-let-bindings-at
          bindings
          (lint-unused-variable-quasiquote-expr
            init
            (lint-unused-variable-maybe-type maybe-ty state))
          (+ index 1))])))

;; Walk a template node's expression children as template syntax and its
;; type-id children for the type bindings they name, in payload order; its
;; inline type and pattern children are not walked.
(define (lint-unused-variable-quasiquote-children-at
  [children : (& children ast.AstExprChildList)]
  [index : i64]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  (if (>= index children.len)
    state
    (lint-unused-variable-quasiquote-children-at
      children
      (+ index 1)
      (match (ast.ast-expr-child-list-get
        children
        index
        (ast.ast-expr-child-fallback))
        [(Expr id) (lint-unused-variable-quasiquote-expr id state)]
        [(TypeId id) (lint-unused-variable-type (ast.ty-node-get id) state)]
        [_ state]))))

(define (lint-unused-variable-quasiquote-expr
  [node-id : i64]
  [state : (LintUnusedVariableState lint-text)]) : (LintUnusedVariableState
    lint-text)
  ;; The arms below walk unquoted code as code, skip nested quoted syntax and
  ;; walk a type operand before its expression; every other variant's
  ;; expression and type-id children are walked through the AstExpr child
  ;; list. Quoted type operands substitute type bindings during macro
  ;; expansion.
  (match (ast.ast-node-get node-id)
    [(or (Unquote inner) (UnquoteSplicing inner))
      (lint-unused-variable-expr inner state (lint-no-effect-span-id inner))]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let bindings body)
          (lint-unused-variable-quasiquote-expr
            body
            (lint-unused-variable-quasiquote-let-bindings bindings state))])]
    [(Lambda lambda-box)
      (match (__tl-box-place lambda-box)
        [(Lambda params ret body)
          (lint-unused-variable-quasiquote-expr
            body
            (lint-unused-variable-maybe-type
              ret
              (lint-unused-variable-param-types params state)))])]
    [(or (Ann inner ty-id) (Cast inner ty-id) (PtrCast inner ty-id)
         (IntToPtr inner ty-id))
      (lint-unused-variable-quasiquote-expr
        inner
        (lint-unused-variable-type (ast.ty-node-get ty-id) state))]
    [(or (MacroExpansion _ _ _) (Quote _) (Quasiquote _) (ForOwnedState _)
         (ForOwnedStep _))
      state]
    [_
      (let
        [children : ast.AstExprChildList
          (ast.ast-expr-children (ast.ast-node-get node-id))]
        (lint-unused-variable-quasiquote-children-at (& children) 0 state))]))

(define (lint-unused-variable-let-bindings
  [bindings : ast.AstLetBindingList]
  [state : (LintUnusedVariableState lint-text)]
  [cursor : i64]) : (LintUnusedVariableState lint-text)
  (lint-unused-variable-let-bindings-at (& bindings) state cursor 0))

(define (lint-unused-variable-let-bindings-at
  [bindings : (& bindings ast.AstLetBindingList)]
  [state : (LintUnusedVariableState lint-text)]
  [cursor : i64]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index (ast.ast-let-binding-list-len bindings))
    state
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty init)
        (let
          [text : String (ci.intern-str name)]
          [found : LintSourceNameSpan
            (lint-source-name-span-from
              state.source
              text
              cursor
              (lint-no-effect-span-id init))]
          [after-ty : (LintUnusedVariableState lint-text)
            (lint-unused-variable-maybe-type maybe-ty state)]
          [after-init : (LintUnusedVariableState lint-text)
            (lint-unused-variable-expr
              init
              after-ty
              (lint-no-effect-span-id init))]
          [with-case : (LintUnusedVariableState lint-text)
            (lint-unused-variable-add-local-name-case
              after-init
              text
              found.span)]
          [with-binding : (LintUnusedVariableState lint-text)
            (lint-unused-variable-add-to-current-frame
              with-case
              (lint-unused-variable-binding text found.span true false))]
          (lint-unused-variable-let-bindings-at
            bindings
            with-binding
            found.next-index
            (+ index 1)))])))

(define (lint-unused-variable-let
  [bindings : ast.AstLetBindingList]
  [body : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [cursor : i64
      (let
        [start : i64 (lint-source-span-start-index state.source span)]
        (if (< start 0)
          0
          start))]
    [with-frame : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame
        state
        (lint-unused-variable-bindings-empty))]
    [with-bindings : (LintUnusedVariableState lint-text)
      (lint-unused-variable-let-bindings bindings with-frame cursor)]
    [with-body : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr body with-bindings span)]
    (lint-unused-variable-pop-frame with-body)))

(define (lint-unused-variable-resource-bindings
  [bindings : ast.AstResourceBindingList]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [start : i64 (lint-source-span-start-index state.source span)]
    (lint-unused-variable-resource-bindings-at
      (& bindings)
      state
      (if (< start 0)
        0
        start)
      0)))

(define (lint-unused-variable-resource-bindings-at
  [bindings : (& bindings ast.AstResourceBindingList)]
  [state : (LintUnusedVariableState lint-text)]
  [cursor : i64]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index (ast.ast-resource-binding-list-len bindings))
    state
    (match (ast.ast-resource-binding-list-get
      bindings
      index
      (ast.ast-resource-binding-fallback))
      [(Binding name init cleanup _)
        (let
          [text : String (ci.intern-str name)]
          [init-span : ast.AstSourceSpan (lint-no-effect-span-id init)]
          [cleanup-span : ast.AstSourceSpan (lint-no-effect-span-id cleanup)]
          [init-start : i64
            (lint-source-span-start-index state.source init-span)]
          [found : LintSourceNameSpan
            (lint-source-name-span-between
              state.source
              text
              cursor
              (if (< init-start 0)
                (string.string-length state.source)
                init-start))]
          [cleanup-end : i64
            (lint-source-span-end-index state.source cleanup-span)]
          [with-case : (LintUnusedVariableState lint-text)
            (lint-unused-variable-add-local-name-case state text found.span)]
          [after-exprs : (LintUnusedVariableState lint-text)
            (lint-unused-variable-expr
              cleanup
              (lint-unused-variable-expr init with-case init-span)
              cleanup-span)]
          [with-binding : (LintUnusedVariableState lint-text)
            (lint-unused-variable-add-to-current-frame
              after-exprs
              (lint-unused-variable-binding text found.span false false))]
          (lint-unused-variable-resource-bindings-at
            bindings
            with-binding
            (if (< cleanup-end 0)
              found.next-index
              cleanup-end)
            (+ index 1)))])))

(define (lint-unused-variable-match-arms
  [arms : ast.AstMatchArmList]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [start : i64 (lint-source-span-start-index state.source span)]
    (lint-unused-variable-match-arms-at
      (& arms)
      state
      (if (< start 0)
        0
        start)
      0)))

(define (lint-match-body-source-id [body : i64]) : i64
  (match (ast.ast-node-get body)
    [(Spanned inner-box _)
      (match (ast.ast-node-get inner-box)
        [(Spanned _ _) inner-box]
        [_ body])]
    [_ body]))

(define (lint-unused-variable-match-arms-at
  [arms : (& arms ast.AstMatchArmList)]
  [state : (LintUnusedVariableState lint-text)]
  [cursor : i64]
  [index : i64]) : (LintUnusedVariableState lint-text)
  (if (>= index arms.len)
    state
    (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
      [(Arm pattern body)
        (let
          [body-source-id : i64 (lint-match-body-source-id body)]
          [body-span : ast.AstSourceSpan
            (lint-no-effect-span-id body-source-id)]
          [body-start : i64
            (lint-source-span-start-index state.source body-span)]
          [next-index : i64
            (if state.name-case
              (lint-name-case-match-pattern
                (& pattern)
                state.source
                cursor
                (if (< body-start 0)
                  (string.string-length state.source)
                  body-start)
                (&mut state.findings))
              cursor)]
          [body-end : i64 (lint-source-span-end-index state.source body-span)]
          [with-frame : (LintUnusedVariableState lint-text)
            (lint-unused-variable-push-frame
              state
              (lint-unused-variable-bindings-empty))]
          [with-pattern : (LintUnusedVariableState lint-text)
            (lint-unused-variable-pattern-bindings pattern with-frame)]
          [with-body : (LintUnusedVariableState lint-text)
            (lint-unused-variable-expr body-source-id with-pattern body-span)]
          (lint-unused-variable-match-arms-at
            arms
            (lint-unused-variable-pop-frame with-body)
            (if (< body-end 0)
              next-index
              body-end)
            (+ index 1)))])))

(define (lint-unused-variable-lambda
  [params : ast.AstParamList]
  [ret : ast.AstMaybeType]
  [body : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [start : i64 (lint-source-span-start-index state.source span)]
    [cursor : i64
      (if (< start 0)
        0
        (+ start (string.string-length "(lambda")))]
    [built : LintUnusedVariableBindingBuild
      (lint-unused-variable-param-bindings params state.source cursor span true)]
    [with-cases : (LintUnusedVariableState lint-text)
      (lint-unused-variable-add-binding-name-cases state built.bindings)]
    [with-frame : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame with-cases built.bindings)]
    [with-param-types : (LintUnusedVariableState lint-text)
      (lint-unused-variable-maybe-type
        ret
        (lint-unused-variable-param-types params with-frame))]
    [with-body : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr body with-param-types span)]
    (lint-unused-variable-pop-frame with-body)))

(define (lint-unused-variable-index-scope
  [name : i64]
  [body : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [with-frame : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame
        state
        (lint-unused-variable-binding-push
          (lint-unused-variable-bindings-empty)
          (lint-unused-variable-binding (ci.intern-str name) span false false)))]
    [with-body : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr body with-frame span)]
    (lint-unused-variable-pop-frame with-body)))

(define (lint-unused-variable-scan-body-scope
  [index : i64]
  [prefix : i64]
  [body : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [with-frame : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame
        state
        (lint-unused-variable-binding-push
          (lint-unused-variable-binding-push
            (lint-unused-variable-bindings-empty)
            (lint-unused-variable-binding
              (ci.intern-str prefix)
              span
              false
              false))
          (lint-unused-variable-binding (ci.intern-str index) span false false)))]
    [with-body : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr body with-frame span)]
    (lint-unused-variable-pop-frame with-body)))

(define (lint-unused-variable-compact-scope
  [index : i64]
  [slot : i64]
  [keep : i64]
  [body : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [with-index : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame
        state
        (lint-unused-variable-binding-push
          (lint-unused-variable-bindings-empty)
          (lint-unused-variable-binding (ci.intern-str index) span false false)))]
    [with-keep : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr keep with-index span)]
    [with-slot : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame
        with-keep
        (lint-unused-variable-binding-push
          (lint-unused-variable-bindings-empty)
          (lint-unused-variable-binding (ci.intern-str slot) span false false)))]
    [with-body : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr body with-slot span)]
    (lint-unused-variable-pop-frame (lint-unused-variable-pop-frame with-body))))

;; Walk a node's expression children under the enclosing span and its type-id
;; children, in payload order. The variants with inline type or pattern
;; children have their own arms.
(define (lint-unused-variable-children-at
  [children : (& children ast.AstExprChildList)]
  [index : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (if (>= index children.len)
    state
    (lint-unused-variable-children-at
      children
      (+ index 1)
      (match (ast.ast-expr-child-list-get
        children
        index
        (ast.ast-expr-child-fallback))
        [(Expr id) (lint-unused-variable-expr id state span)]
        [(TypeId id) (lint-unused-variable-type (ast.ty-node-get id) state)]
        [_ state])
      span)))

(define (lint-unused-variable-children
  [node-id : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  (let
    [children : ast.AstExprChildList
      (ast.ast-expr-children (ast.ast-node-get node-id))]
    (lint-unused-variable-children-at (& children) 0 state span)))

;; The name-case scan of the local NAME a FORM-HEAD form binds, when that rule
;; runs.
(define (lint-unused-variable-scan-form-binder
  [state : (LintUnusedVariableState lint-text)]
  [name : i64]
  [span : ast.AstSourceSpan]
  [form-head : String]) : (LintNameCaseLocalScan lint-text)
  (if state.name-case
    (lint-unused-variable-scan-form-local-name
      state
      (ci.intern-str name)
      span
      form-head)
    (LintNameCaseLocalScan state 0)))

;; The same scan of a second local NAME the form binds after the one FIRST
;; scanned.
(define (lint-unused-variable-scan-next-binder
  [first : (LintNameCaseLocalScan lint-text)]
  [name : i64]
  [span : ast.AstSourceSpan]) : (LintNameCaseLocalScan lint-text)
  (let
    [state : (LintUnusedVariableState lint-text) first.state]
    (if state.name-case
      (let
        [limit : i64 (lint-source-span-end-index state.source span)]
        [end : i64
          (if (< limit 0)
            (string.string-length state.source)
            limit)]
        (lint-unused-variable-scan-local-name
          state
          (ci.intern-str name)
          first.next-index
          end))
      (LintNameCaseLocalScan state 0))))

(define (lint-unused-variable-expr
  [node-id : i64]
  [state : (LintUnusedVariableState lint-text)]
  [span : ast.AstSourceSpan]) : (LintUnusedVariableState lint-text)
  ;; The arms below read names, open binding scopes, walk list items without
  ;; an enclosing span, track unsafe blocks and walk quoted syntax as a
  ;; template; every other variant's expression and type-id children are
  ;; walked through the AstExpr child list.
  (match (ast.ast-node-get node-id)
    [(Spanned inner inner-span)
      (lint-unused-variable-expr inner state inner-span)]
    [(Var name)
      (lint-unused-unsafe-note-value-name! state (ci.intern-str name))
      (lint-unused-variable-read-var-id state name)]
    [(Set target value)
      ;; Symbol targets store their name directly. A projection uses its base;
      ;; a whole-binding write only reads the right-hand side.
      (lint-unused-variable-expr
        value
        (lint-unused-variable-read-dotted-base state (ci.intern-str target))
        span)]
    [(Call func args)
      (lint-unused-unsafe-note-call-target! state (ast.ast-node-get func))
      (lint-unused-variable-expr-list
        args
        (lint-unused-variable-expr func state span))]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let bindings body)
          (lint-unused-variable-let bindings body state span)])]
    [(Lambda lambda-box)
      (match (__tl-box-place lambda-box)
        [(Lambda params ret body)
          (lint-unused-variable-lambda params ret body state span)])]
    [(or (Tuple exprs) (Array exprs) (DynArray exprs) (Begin exprs)
         (WithRegion _ exprs) (WithScratch exprs) (BracketClause exprs)
         (Syscall exprs))
      (lint-unused-variable-expr-list exprs state)]
    [(ForOwnedState payload)
      (lint-unused-variable-expr
        (ast.ast-for-owned-state-body (& payload))
        (lint-unused-variable-expr
          (ast.ast-for-owned-state-source (& payload))
          state
          span)
        span)]
    [(ForOwnedStep payload)
      (let
        [source : i64 (ast.ast-for-owned-step-source-name (& payload))]
        [index : i64 (ast.ast-for-owned-step-index-name (& payload))]
        [binding : i64 (ast.ast-for-owned-step-binding-name (& payload))]
        [expected-type : i64 (ast.ast-for-owned-step-expected-type (& payload))]
        [done : i64 (ast.ast-for-owned-step-done-name (& payload))]
        [body : i64 (ast.ast-for-owned-step-body (& payload))]
        [read-state : (LintUnusedVariableState lint-text)
          (lint-unused-variable-expr
            done
            (if (>= expected-type 0)
              (lint-unused-variable-expr
                expected-type
                (lint-unused-variable-expr
                  index
                  (lint-unused-variable-expr source state span)
                  span)
                span)
              (lint-unused-variable-expr
                index
                (lint-unused-variable-expr source state span)
                span))
            span)]
        (match (ast.ast-expr-unspan (& (ast.ast-node-get binding)))
          [(Var name)
            (lint-unused-variable-index-scope name body read-state span)]
          [_ (lint-unused-variable-expr body read-state span)]))]
    [(Unsafe exprs)
      (lint-unused-unsafe-block-push!
        span
        (lint-expr-list-requires-enclosing-unsafe? exprs))
      ;; A call in `unsafe` may be one the arena-store check exempts; only
      ;; typing knows whether that uses the block.
      (when
        (lint-expr-list-has-call? (& exprs))
        (lint-unused-unsafe-block-mark-unknown!))
      (lint-unused-unsafe-finish-state
        (lint-unused-variable-expr-list exprs state))]
    ;; A `deref` needs unsafe only through a raw pointer, which takes types.
    [(or (Cast _ _) (BoxTake _))
      (lint-unused-unsafe-block-mark-unknown!)
      (lint-unused-variable-children node-id state span)]
    [(Borrow _ lifetime-id _)
      (lint-unused-variable-children
        node-id
        (lint-unused-variable-borrow-lifetime
          (ast.ast-borrow-lifetime-from-id lifetime-id)
          state)
        span)]
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms)
          (lint-unused-variable-match-arms
            arms
            (lint-unused-variable-expr scrutinee state span)
            span)])]
    [(Foreach fe-box)
      (match (__tl-box-place fe-box)
        [(Foreach index index-ty start end body)
          (let
            [scanned : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-form-binder
                state
                index
                span
                "(foreach")]
            (lint-unused-variable-index-scope
              index
              body
              (lint-unused-variable-type
                index-ty
                (lint-unused-variable-expr
                  end
                  (lint-unused-variable-expr start scanned.state span)
                  span))
              span))]
        [(Foreach2 outer outer-ty a b inner inner-ty c d body)
          (let
            [outer-scan : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-form-binder
                state
                outer
                span
                "(foreach")]
            [inner-scan : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-next-binder outer-scan inner span)]
            (lint-unused-variable-scan-body-scope
              inner
              outer
              body
              (lint-unused-variable-type
                inner-ty
                (lint-unused-variable-type
                  outer-ty
                  (lint-unused-variable-expr
                    d
                    (lint-unused-variable-expr
                      c
                      (lint-unused-variable-expr
                        b
                        (lint-unused-variable-expr a inner-scan.state span)
                        span)
                      span)
                    span)))
              span))])]
    [(SpmdReduce reduce-box)
      (match (__tl-box-place reduce-box)
        [(Reduce _ index index-ty start end init value)
          (let
            [scanned : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-form-binder
                state
                index
                span
                "(spmd-reduce")]
            (lint-unused-variable-index-scope
              index
              value
              (lint-unused-variable-type
                index-ty
                (lint-unused-variable-expr
                  init
                  (lint-unused-variable-expr
                    end
                    (lint-unused-variable-expr start scanned.state span)
                    span)
                  span))
              span))])]
    [(SpmdScan scan-box)
      (match (__tl-box-place scan-box)
        [(Scan _ index index-ty start end prefix prefix-ty init value body)
          (let
            [index-scan : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-form-binder
                state
                index
                span
                "(spmd-scan")]
            [prefix-scan : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-next-binder index-scan prefix span)]
            [base-state : (LintUnusedVariableState lint-text)
              (lint-unused-variable-type
                prefix-ty
                (lint-unused-variable-type
                  index-ty
                  (lint-unused-variable-expr
                    init
                    (lint-unused-variable-expr
                      end
                      (lint-unused-variable-expr start prefix-scan.state span)
                      span)
                    span)))]
            [value-state : (LintUnusedVariableState lint-text)
              (lint-unused-variable-index-scope index value base-state span)]
            (lint-unused-variable-scan-body-scope
              index
              prefix
              body
              value-state
              span))])]
    [(SpmdCompact compact-box)
      (match (__tl-box-place compact-box)
        [(Compact index index-ty start end slot slot-ty init keep body)
          (let
            [index-scan : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-form-binder
                state
                index
                span
                "(spmd-compact")]
            [slot-scan : (LintNameCaseLocalScan lint-text)
              (lint-unused-variable-scan-next-binder index-scan slot span)]
            [base-state : (LintUnusedVariableState lint-text)
              (lint-unused-variable-type
                slot-ty
                (lint-unused-variable-type
                  index-ty
                  (lint-unused-variable-expr
                    init
                    (lint-unused-variable-expr
                      end
                      (lint-unused-variable-expr start slot-scan.state span)
                      span)
                    span)))]
            (lint-unused-variable-compact-scope
              index
              slot
              keep
              body
              base-state
              span))])]
    [(or (WithEscape scratch body) (InArena scratch body))
      (lint-unused-variable-expr-list
        body
        (lint-unused-variable-expr scratch state span))]
    [(WithResource wr-box)
      (match (__tl-box-place wr-box)
        [(WithResource bindings body)
          (let
            [with-frame : (LintUnusedVariableState lint-text)
              (lint-unused-variable-push-frame
                state
                (lint-unused-variable-bindings-empty))]
            [with-bindings : (LintUnusedVariableState lint-text)
              (lint-unused-variable-resource-bindings bindings with-frame span)]
            [with-body : (LintUnusedVariableState lint-text)
              (lint-unused-variable-expr-list body with-bindings)]
            (lint-unused-variable-pop-frame with-body))])]
    [(Quote _) state]
    [(Quasiquote inner) (lint-unused-variable-quasiquote-expr inner state)]
    [(or (ProgramArgv) (ProgramEnvp))
      (lint-unused-unsafe-block-mark-unknown!)
      state]
    [(ForeachActive lane body)
      (let
        [scanned : (LintNameCaseLocalScan lint-text)
          (lint-unused-variable-scan-form-binder
            state
            lane
            span
            "(foreach-active")]
        (lint-unused-variable-index-scope lane body scanned.state span))]
    [_ (lint-unused-variable-children node-id state span)]))

(define (lint-unused-variable-decl-param-cursor
  [source : (& source str)]
  [prefix : String]
  [name : (& str)]
  [fallback : ast.AstSourceSpan]) : i64
  (let
    [needle : String (str_cat.str-cat prefix (string.copy name))]
    [fallback-start : i64 (lint-source-span-start-index source fallback)]
    [found : i64 (- 0 1)]
    [cursor : i64 fallback-start]
    ;; The body span is inside this declaration. Searching backward finds the
    ;; nearest declaration head in work proportional to its signature; a
    ;; forward scan would restart at byte zero for every declaration.
    (while (and (< found 0) (>= cursor 0))
      (let
        [candidate : i64
          (lint-source-find-prefix-backward-from source needle cursor)]
        (if (< candidate 0)
          (set! cursor (- 0 1))
          (let
            [end : i64 (+ candidate (string.string-length needle))]
            (if (lint-source-symbol-boundary? source end)
              (set! found candidate)
              (set! cursor (- candidate 1)))))))
    (if (< found 0)
      (if (< fallback-start 0)
        0
        fallback-start)
      (+ found (string.string-length needle)))))

(define (lint-unused-variable-decl-with-param-frame
  [source : (& lint-text str)]
  [prefix : String]
  [name : i64]
  [params : ast.AstParamList]
  [ret : ast.AstType]
  [body : i64]
  [acc : LintFindings]
  [name-case : bool]
  [report-unused : bool]) : LintFindings
  (let
    [body-span : ast.AstSourceSpan (lint-no-effect-span-id body)]
    [cursor : i64
      (lint-unused-variable-decl-param-cursor
        source
        prefix
        (ci.intern-str name)
        body-span)]
    [built : LintUnusedVariableBindingBuild
      (lint-unused-variable-param-bindings params source cursor body-span true)]
    [base-state : (LintUnusedVariableState lint-text)
      (LintUnusedVariableState
        source
        (lint-unused-variable-frames-empty)
        acc
        name-case
        report-unused)]
    [with-cases : (LintUnusedVariableState lint-text)
      (lint-unused-variable-add-binding-name-cases base-state built.bindings)]
    [state : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame with-cases built.bindings)]
    [with-param-types : (LintUnusedVariableState lint-text)
      (lint-unused-variable-type
        ret
        (lint-unused-variable-param-types params state))]
    [with-body : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr body with-param-types body-span)]
    (lint-unused-variable-state-findings
      (lint-unused-variable-pop-frame with-body))))

(define (lint-unused-variable-decl-with-macro-param-frame
  [source : (& lint-text str)]
  [prefix : String]
  [name : i64]
  [params : ast.AstMacroParamList]
  [ret : ast.AstType]
  [body : i64]
  [acc : LintFindings]
  [name-case : bool]
  [report-unused : bool]) : LintFindings
  (let
    [body-span : ast.AstSourceSpan (lint-no-effect-span-id body)]
    [cursor : i64
      (lint-unused-variable-decl-param-cursor
        source
        prefix
        (ci.intern-str name)
        body-span)]
    [built : LintUnusedVariableBindingBuild
      (lint-unused-variable-macro-param-bindings
        params
        source
        cursor
        body-span
        true)]
    [base-state : (LintUnusedVariableState lint-text)
      (LintUnusedVariableState
        source
        (lint-unused-variable-frames-empty)
        acc
        name-case
        report-unused)]
    [with-cases : (LintUnusedVariableState lint-text)
      (lint-unused-variable-add-binding-name-cases base-state built.bindings)]
    [state : (LintUnusedVariableState lint-text)
      (lint-unused-variable-push-frame with-cases built.bindings)]
    [with-param-types : (LintUnusedVariableState lint-text)
      (lint-unused-variable-type
        ret
        (lint-unused-variable-macro-param-types params state))]
    [with-body : (LintUnusedVariableState lint-text)
      (lint-unused-variable-expr body with-param-types body-span)]
    (lint-unused-variable-state-findings
      (lint-unused-variable-pop-frame with-body))))

(define (lint-unused-variables-in-decl
  [source : (& lint-text str)]
  [decl : ast.AstDecl]
  [acc : LintFindings]
  [name-case : bool]
  [report-unused : bool]) : LintFindings
  (match decl
    [(Def decl-meta _ maybe-ty body)
      (lint-unused-variable-state-findings
        (lint-unused-variable-expr
          body
          (lint-unused-variable-maybe-type
            maybe-ty
            (LintUnusedVariableState
              source
              (lint-unused-variable-frames-empty)
              acc
              name-case
              report-unused))
          (lint-no-effect-span-id body)))]
    [(DefFn decl-meta name params ret body _)
      (lint-unused-variable-decl-with-param-frame
        source
        "(define ("
        name
        params
        ret
        body
        acc
        name-case
        report-unused)]
    [(DefMacro decl-meta name params ret body)
      (lint-unused-variable-decl-with-macro-param-frame
        source
        "(defmacro ("
        name
        params
        ret
        body
        acc
        name-case
        report-unused)]
    [(Test _ body _ _)
      (lint-unused-variable-state-findings
        (lint-unused-variable-expr
          body
          (LintUnusedVariableState
            source
            (lint-unused-variable-frames-empty)
            acc
            name-case
            report-unused)
          (lint-no-effect-span-id body)))]
    [(Unsafe inner)
      (lint-unused-variables-in-decl
        source
        (deref inner)
        acc
        name-case
        report-unused)]
    [(ModuleBody _ body)
      (if name-case
        (lint-unused-variables-in-decl-list
          source
          (& (deref body))
          acc
          true
          false)
        acc)]
    [_ acc]))

(define (lint-unused-variables-in-decl-list
  [source : (& lint-text str)]
  [decls : (& ast.AstDeclList)]
  [acc : LintFindings]
  [name-case : bool]
  [report-unused : bool]) : LintFindings
  (match (ast.ast-decl-list-step decls)
    [(Nil) acc]
    [(Cons decl rest)
      (lint-unused-variables-in-decl-list
        source
        (& rest)
        (lint-unused-variables-in-decl source decl acc name-case report-unused)
        name-case
        report-unused)]))

;: Walk every expression in `exprs` from `index`, accumulating findings.
(define (lint-walk-expr-list
  [exprs : (& ast.AstExprList)]
  [threshold : i64]
  [acc : LintFindings]
  [index : i64]) : LintFindings
  (if (>= index exprs.len)
    acc
    (lint-walk-expr-list
      exprs
      threshold
      (lint-walk-expr
        (& (ast.ast-node-get (ast.ast-expr-list-get exprs index 0)))
        threshold
        acc)
      (+ index 1))))

;: Walk `expr` in a tail (TAIL?) or value position.
(define (lint-walk-positioned-expr
  [expr : (& ast.AstExpr)]
  [tail? : bool]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (if tail?
    (lint-walk-tail-expr expr threshold acc)
    (lint-walk-expr expr threshold acc)))

;: True for the sequence forms whose own items are checked for discarded
;: values; UNWRAP? looks through one source span.
(define (lint-sequence-form? [expr : (& ast.AstExpr)] [unwrap? : bool]) : bool
  (match expr
    [(Spanned inner-box _)
      (and unwrap? (lint-sequence-form? (& (ast.ast-node-get inner-box)) false))]
    [(or (Begin _) (WithRegion _ _) (WithEscape _ _) (WithScratch _)
         (InArena _ _) (WithResource _))
      true]
    [_ false]))

(define (lint-walk-discarded-expr
  [expr-id : i64]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (let
    [expr : ast.AstExpr (ast.ast-node-get expr-id)]
    [walked : LintFindings (lint-walk-expr (& expr) threshold acc)]
    (if (and
      (not (lint-sequence-form? (& expr) true))
      (lint-no-effect-pure-expr? (& expr)))
      (lint-findings-add
        (lint-no-effect-finding (lint-no-effect-span-id expr-id))
        walked)
      walked)))

;: Walk the sequence `exprs` from `index`. The last item is in a tail (TAIL?)
;: or value position; earlier items are checked for discarded values when
;: DISCARD?. Items after a terminal expression are reported unreachable.
(define (lint-walk-sequence
  [exprs : (& ast.AstExprList)]
  [tail? : bool]
  [discard? : bool]
  [threshold : i64]
  [acc : LintFindings]
  [after-terminal : bool]
  [index : i64]) : LintFindings
  (if (>= index exprs.len)
    acc
    (let
      [head-id : i64 (ast.ast-expr-list-get exprs index 0)]
      [head : ast.AstExpr (ast.ast-node-get head-id)]
      [last? : bool (= (+ index 1) exprs.len)]
      (if after-terminal
        (lint-findings-add
          (lint-unreachable-code-finding (lint-no-effect-span-id head-id))
          acc)
        (let
          [with-padding : LintFindings
            (lint-add-redundant-divergence-padding head-id (not last?) acc)]
          [walked : LintFindings
            (cond
              [last?
                (lint-walk-positioned-expr
                  (& head)
                  tail?
                  threshold
                  with-padding)]
              [discard?
                (lint-walk-discarded-expr head-id threshold with-padding)]
              [else (lint-walk-expr (& head) threshold with-padding)])]
          (lint-walk-sequence
            exprs
            tail?
            discard?
            threshold
            walked
            (lint-terminal-expr? (& head))
            (+ index 1)))))))

;: Walk each binding initializer in `bindings` from `index`.
(define (lint-walk-let-bindings
  [bindings : (& ast.AstLetBindingList)]
  [threshold : i64]
  [acc : LintFindings]
  [index : i64]) : LintFindings
  (if (>= index (ast.ast-let-binding-list-len bindings))
    acc
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding _ _ init-box)
        (lint-walk-let-bindings
          bindings
          threshold
          (lint-walk-expr (& (ast.ast-node-get init-box)) threshold acc)
          (+ index 1))])))

(define (lint-let-bindings-contain-name-at?
  [bindings : (& bindings ast.AstLetBindingList)]
  [name : i64]) : bool
  (for [index (iterator.range 0 (ast.ast-let-binding-list-len bindings))]
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding binding-name _ _) (when (= binding-name name) (return true))]))
  false)

(define (lint-let-bindings-shadow-outer?
  [outer : (& ast.AstLetBindingList)]
  [inner : (& ast.AstLetBindingList)]) : bool
  (for [index (iterator.range 0 (ast.ast-let-binding-list-len inner))]
    (match (ast.ast-let-binding-list-get
      inner
      index
      (ast.ast-let-binding-fallback))
      [(Binding name _ _)
        (when (lint-let-bindings-contain-name-at? outer name) (return true))]))
  false)

(define (lint-nested-let-body? [body : (& ast.AstExpr)]) : bool
  (match body
    [(Spanned inner-box _)
      (lint-nested-let-body? (& (ast.ast-node-get inner-box)))]
    [(Let _) true]
    [_ false]))

(define (lint-nested-let-shadows?
  [outer : (& ast.AstLetBindingList)]
  [body : (& ast.AstExpr)]) : bool
  (match body
    [(Spanned inner-box _)
      (lint-nested-let-shadows? outer (& (ast.ast-node-get inner-box)))]
    [(Let let-box)
      (match (& (deref let-box))
        [(Let inner-bindings _)
          (lint-let-bindings-shadow-outer? outer inner-bindings)])]
    [_ false]))

(define (lint-walk-let
  [bindings : (& ast.AstLetBindingList)]
  [body : (& ast.AstExpr)]
  [span : ast.AstSourceSpan]
  [tail? : bool]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (let
    [next : LintFindings
      (if (and
        (lint-nested-let-body? body)
        (not (lint-nested-let-shadows? bindings body)))
        (lint-findings-add (lint-nested-let-finding span) acc)
        acc)]
    (lint-walk-positioned-expr
      body
      tail?
      threshold
      (lint-walk-let-bindings bindings threshold next 0))))

;: Walk each resource initializer and cleanup expression in `bindings` from
;: `index`.
(define (lint-walk-resource-bindings
  [bindings : (& ast.AstResourceBindingList)]
  [threshold : i64]
  [acc : LintFindings]
  [index : i64]) : LintFindings
  (if (>= index (ast.ast-resource-binding-list-len bindings))
    acc
    (match (ast.ast-resource-binding-list-get
      bindings
      index
      (ast.ast-resource-binding-fallback))
      [(Binding _ init-box cleanup-box _)
        (lint-walk-resource-bindings
          bindings
          threshold
          (lint-walk-expr
            (& (ast.ast-node-get cleanup-box))
            threshold
            (lint-walk-expr (& (ast.ast-node-get init-box)) threshold acc))
          (+ index 1))])))

;: Descend an if/else-`if` ladder whose head has already been flagged: walk
;: each rung's condition and then-branch as fresh sub-walks (so a ladder nested
;: inside one of those still flags), but follow the else-chain here WITHOUT
;: re-flagging the inner `if`s, and walk the final non-`if` else normally.
(define (lint-walk-ladder
  [expr : (& ast.AstExpr)]
  [threshold : i64]
  [tail-return-path : bool]
  [acc : LintFindings]) : LintFindings
  (match expr
    [(Spanned inner-box _)
      (lint-walk-ladder
        (& (ast.ast-node-get inner-box))
        threshold
        tail-return-path
        acc)]
    [(If cond-box then-branch-box else-branch-box)
      (lint-walk-ladder
        (& (ast.ast-node-get else-branch-box))
        threshold
        tail-return-path
        (lint-walk-positioned-expr
          (& (ast.ast-node-get then-branch-box))
          tail-return-path
          threshold
          (lint-walk-expr (& (ast.ast-node-get cond-box)) threshold acc)))]
    [_ (lint-walk-positioned-expr expr tail-return-path threshold acc)]))

(define (lint-walk-return-path-chain
  [expr : (& ast.AstExpr)]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (match expr
    [(Spanned inner-box _)
      (lint-walk-return-path-chain
        (& (ast.ast-node-get inner-box))
        threshold
        acc)]
    [(If cond-box then-branch-box else-branch-box)
      (lint-walk-return-path-chain
        (& (ast.ast-node-get then-branch-box))
        threshold
        (lint-walk-expr
          (& (ast.ast-node-get else-branch-box))
          threshold
          (lint-walk-expr (& (ast.ast-node-get cond-box)) threshold acc)))]
    [_ (lint-walk-tail-expr expr threshold acc)]))

;: Walk the `if` expression `expr` with children `cond-box`, `then-box` and
;: `else-box` whose source span is `span` (`lint-no-span` when unspanned):
;: while the nested-if-ladder rule is dormant, a maximal ladder of length >=
;: `threshold` descends through the else-chain without emitting a ladder
;: finding; otherwise this performs ordinary recursion into cond/then/else.
(define (lint-walk-if
  [expr : (& ast.AstExpr)]
  [cond-box : i64]
  [then-box : i64]
  [else-box : i64]
  [span : ast.AstSourceSpan]
  [tail-return-path : bool]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (let
    [cond : ast.AstExpr (ast.ast-node-get cond-box)]
    [then-branch : ast.AstExpr (ast.ast-node-get then-box)]
    [else-branch : ast.AstExpr (ast.ast-node-get else-box)]
    [ladder : i64 (+ 1 (lint-ladder-length (& else-branch)))]
    [return-chain : i64 (+ 1 (lint-return-path-chain-length (& then-branch)))]
    [then-unit : bool (lint-unit-expr? (& then-branch))]
    [else-unit : bool (lint-unit-expr? (& else-branch))]
    [then-return : bool (lint-return-branch? (& then-branch))]
    [else-return : bool (lint-return-branch? (& else-branch))]
    (cond
      [(and
          then-unit
          (not else-unit)
          (or
            else-return
            (and
              (lint-not-call? (& cond))
              (lint-side-effect-branch? (& else-branch)))))
        (lint-walk-positioned-expr
          (& else-branch)
          tail-return-path
          threshold
          (lint-findings-add
            (lint-unit-if-guard-finding true span)
            (lint-walk-expr (& cond) threshold acc)))]
      [(and else-unit (not then-unit) then-return)
        (lint-walk-positioned-expr
          (& then-branch)
          tail-return-path
          threshold
          (lint-findings-add
            (lint-unit-if-guard-finding false span)
            (lint-walk-expr (& cond) threshold acc)))]
      [(and tail-return-path (>= return-chain threshold))
        (lint-walk-return-path-chain
          expr
          threshold
          (lint-findings-add
            (lint-return-path-chain-finding return-chain span)
            acc))]
      ;; A maximal else-`if` ladder of length >= threshold is flagged once
      ;; at its head, carrying the ladder depth; lint-walk-ladder then
      ;; descends the else-chain (walking each cond/then) without
      ;; re-emitting.
      [(and
          (>= ladder threshold)
          then-return
          (lint-all-exit-ladder-tail? (& else-branch)))
        (lint-walk-ladder expr threshold tail-return-path acc)]
      [(>= ladder threshold)
        (lint-walk-ladder
          expr
          threshold
          tail-return-path
          (lint-findings-add
            (lint-ladder-finding (& then-branch) (& else-branch) ladder span)
            acc))]
      [else
        (lint-walk-positioned-expr
          (& else-branch)
          tail-return-path
          threshold
          (lint-walk-positioned-expr
            (& then-branch)
            tail-return-path
            threshold
            (lint-walk-expr (& cond) threshold acc)))])))

;;; Walk match arms whose bodies are in tail position, from `index`.
(define (lint-walk-tail-match-arms
  [arms : (& ast.AstMatchArmList)]
  [threshold : i64]
  [acc : LintFindings]
  [index : i64]) : LintFindings
  (if (>= index arms.len)
    acc
    (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
      [(Arm _ body-box)
        (lint-walk-tail-match-arms
          arms
          threshold
          (lint-walk-tail-expr (& (ast.ast-node-get body-box)) threshold acc)
          (+ index 1))])))

;; The forms whose findings take the span of the `Spanned` wrapping them, in a
;; tail (TAIL?) or value position; any other EXPR is walked as usual.
(define (lint-walk-spanned-form
  [expr : (& ast.AstExpr)]
  [span : ast.AstSourceSpan]
  [tail? : bool]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (match expr
    [(If cond-box then-branch-box else-branch-box)
      (lint-walk-if
        expr
        cond-box
        then-branch-box
        else-branch-box
        span
        tail?
        threshold
        acc)]
    [(Let let-box)
      (match (& (deref let-box))
        [(Let bindings body-box)
          (lint-walk-let
            bindings
            (& (ast.ast-node-get body-box))
            span
            tail?
            threshold
            acc)])]
    [(Call func-box args)
      (lint-walk-call (& (ast.ast-node-get func-box)) args span threshold acc)]
    [(Begin exprs)
      (lint-walk-sequence
        exprs
        tail?
        true
        threshold
        (if (= exprs.len 1)
          (lint-findings-add (lint-single-begin-finding span) acc)
          acc)
        false
        0)]
    [_ (lint-walk-positioned-expr expr tail? threshold acc)]))

;;; Walk `expr` in a function/lambda/test tail context. The return-path-chain
;;; rule is only valid here: in non-tail value contexts, introducing
;;; `(return ...)` would change the surrounding expression's behavior.
(define (lint-walk-tail-expr
  [expr : (& ast.AstExpr)]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (match expr
    [(Spanned inner-box span)
      (lint-walk-spanned-form
        (& (ast.ast-node-get inner-box))
        span
        true
        threshold
        acc)]
    [(or (If _ _ _) (Let _) (Call _ _) (Begin _))
      (lint-walk-spanned-form expr (lint-no-span) true threshold acc)]
    [(Lambda lambda-box)
      (match (& (deref lambda-box))
        [(Lambda _ _ body-box)
          (lint-walk-tail-expr (& (ast.ast-node-get body-box)) threshold acc)])]
    [(Unsafe exprs) (lint-walk-sequence exprs true false threshold acc false 0)]
    [(or (Ann inner-box _) (Cast inner-box _) (Try inner-box))
      (lint-walk-tail-expr (& (ast.ast-node-get inner-box)) threshold acc)]
    [(Match match-box)
      (match (& (deref match-box))
        [(Match scrutinee-box arms)
          (lint-walk-tail-match-arms
            arms
            threshold
            (lint-walk-expr (& (ast.ast-node-get scrutinee-box)) threshold acc)
            0)])]
    [(or (WithRegion _ _) (WithScratch _) (WithEscape _ _) (InArena _ _)
         (WithResource _))
      (lint-walk-scoped-body expr true threshold acc)]
    [_ (lint-walk-expr expr threshold acc)]))

;: Walk a region, scratch, escape, arena or resource form: its scope operand
;: and then its body sequence in a tail (TAIL?) or value position.
(define (lint-walk-scoped-body
  [expr : (& ast.AstExpr)]
  [tail? : bool]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (match expr
    [(or (WithRegion _ body) (WithScratch body))
      (lint-walk-sequence body tail? true threshold acc false 0)]
    [(or (WithEscape operand-box body) (InArena operand-box body))
      (lint-walk-sequence
        body
        tail?
        true
        threshold
        (lint-walk-expr (& (ast.ast-node-get operand-box)) threshold acc)
        false
        0)]
    [(WithResource wr-box)
      (match (& (deref wr-box))
        [(WithResource bindings body)
          (lint-walk-sequence
            body
            tail?
            true
            threshold
            (lint-walk-resource-bindings bindings threshold acc 0)
            false
            0)])]
    [_ acc]))

(define (lint-walk-and-or-skip-expr
  [op : (& str)]
  [expr : (& ast.AstExpr)]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (match expr
    [(Spanned inner-box _)
      (let
        [inner : ast.AstExpr (ast.ast-node-get inner-box)]
        (if (lint-and-or-call-kind? op (& inner))
          (lint-walk-and-or-skip-expr op (& inner) threshold acc)
          (lint-walk-expr expr threshold acc)))]
    [(Call func-box args)
      (if (string.eq (lint-and-or-func-op (& (ast.ast-node-get func-box))) op)
        (lint-walk-and-or-skip-args op args threshold acc 0)
        (lint-walk-expr expr threshold acc))]
    [_ (lint-walk-expr expr threshold acc)]))

(define (lint-walk-and-or-skip-args
  [op : (& str)]
  [args : (& ast.AstExprList)]
  [threshold : i64]
  [acc : LintFindings]
  [index : i64]) : LintFindings
  (if (>= index args.len)
    acc
    (lint-walk-and-or-skip-args
      op
      args
      threshold
      (lint-walk-and-or-skip-expr
        op
        (& (ast.ast-node-get (ast.ast-expr-list-get args index 0)))
        threshold
        acc)
      (+ index 1))))

(define (lint-raw-arena-op-name? [name : (& str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    (if (= n 0)
      false
      (match (string.string-ref name 0)
        ['t'
          (or
            (string.eq name "tl_arena_set")
            (string.eq name "tl_arena_destroy")
            (string.eq name "tl_region_reset"))]
        ['a'
          (or
            (string.eq name "arena.tl_arena_set")
            (string.eq name "arena.tl_arena_destroy")
            (string.eq name "arena.tl_region_reset")
            (string.eq name "arena.set!")
            (string.eq name "arena.destroy")
            (string.eq name "arena.rewind"))]
        [_ false]))))

(define (lint-raw-arena-op-callee? [func : (& ast.AstExpr)]) : bool
  (match func
    [(Spanned inner-box _)
      (lint-raw-arena-op-callee? (& (ast.ast-node-get inner-box)))]
    [(Var name) (lint-raw-arena-op-name? (ci.intern-str name))]
    [_ false]))

(define (lint-walk-call
  [func : (& ast.AstExpr)]
  [args : (& ast.AstExprList)]
  [span : ast.AstSourceSpan]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (let
    [op : String (lint-and-or-func-op func)]
    [walked-func : LintFindings (lint-walk-expr func threshold acc)]
    [with-macro : LintFindings
      (lint-transitional-core-macro-add func span walked-func)]
    [callee-findings : LintFindings
      (if (lint-raw-arena-op-callee? func)
        (lint-findings-add (lint-raw-arena-op-finding span) with-macro)
        with-macro)]
    (cond
      [(and (not (string.eq op "")) (lint-and-or-args-have-kind? op args))
        (lint-walk-and-or-skip-args
          op
          args
          threshold
          (lint-findings-add
            (lint-cascading-and-or-finding op (lint-expr-render func) args span)
            callee-findings)
          0)]
      [(and (lint-str-cat-func? func) (lint-str-cat-args-have-nested? args))
        (lint-walk-expr-list
          args
          threshold
          (lint-findings-add (lint-nested-str-cat-finding span) callee-findings)
          0)]
      [else (lint-walk-expr-list args threshold callee-findings 0)])))

;: Walk `expr`, collecting active lint findings while recursing into all
;: sub-expressions. Spanned expressions pass their wrapper span to rules that
;: need source locations.
(define (lint-walk-expr
  [expr : (& ast.AstExpr)]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  ;; The arms below apply the rules and walk sequences and quoted syntax;
  ;; every other variant's children are walked through the AstExpr child
  ;; list.
  (match expr
    [(Spanned inner-box span)
      (lint-walk-spanned-form
        (& (ast.ast-node-get inner-box))
        span
        false
        threshold
        acc)]
    [(or (If _ _ _) (Let _) (Call _ _) (Begin _))
      (lint-walk-spanned-form expr (lint-no-span) false threshold acc)]
    [(ForOwnedState payload)
      (lint-walk-expr
        (& (ast.ast-node-get (ast.ast-for-owned-state-body payload)))
        threshold
        (lint-walk-expr
          (& (ast.ast-node-get (ast.ast-for-owned-state-source payload)))
          threshold
          acc))]
    [(ForOwnedStep payload)
      (let
        [expected-type : i64 (ast.ast-for-owned-step-expected-type payload)]
        (lint-walk-expr
          (& (ast.ast-node-get (ast.ast-for-owned-step-body payload)))
          threshold
          (if (>= expected-type 0)
            (lint-walk-expr (& (ast.ast-node-get expected-type)) threshold acc)
            acc)))]
    [(Unsafe exprs)
      (lint-walk-sequence exprs false false threshold acc false 0)]
    [(or (WithRegion _ _) (WithScratch _) (WithEscape _ _) (InArena _ _)
         (WithResource _))
      (lint-walk-scoped-body expr false threshold acc)]
    [(or (Quote _) (Quasiquote _)) acc]
    [(MacroExpansion inner-box _ _)
      (lint-walk-expr (& (ast.ast-node-get inner-box)) threshold acc)]
    ;; Neither Spanned nor MacroExpansion, so unspan copies `expr` itself.
    [_
      (lint-walk-expr-list
        (& (ast.ast-expr-child-ids (ast.ast-expr-unspan expr)))
        threshold
        acc
        0)]))

;: Walk the body expression(s) carried by a declaration, if any.
(define (lint-walk-decl
  [decl : ast.AstDecl]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (match decl
    [(Def decl-meta _ _ body-box)
      (lint-walk-expr (& (ast.ast-node-get body-box)) threshold acc)]
    [(or (DefFn _ _ _ _ body-box _) (DefMacro _ _ _ _ body-box)
         (Test _ body-box _ _))
      (lint-walk-tail-expr (& (ast.ast-node-get body-box)) threshold acc)]
    [(Unsafe inner-box)
      (let
        [inner : ast.AstDecl (deref inner-box)]
        (lint-walk-decl inner threshold acc))]
    [(ModuleBody _ body-box)
      (lint-walk-decl-list (& (deref body-box)) threshold acc)]
    [(or (Module _) (Extern _ _ _ _ _) (DefEnum _ _ _ _)
         (DefEnumLifetimes _ _ _ _ _) (DefStruct _ _ _ _ _)
         (DefStructLifetimes _ _ _ _ _ _) (DefDispatch _ _ _) (IncludeStr _ _)
         (IncludeStrComptime _ _) (IncludeStrLzss _ _) (IncludeBin _ _)
         (Import _ _))
      acc]))

;: Walk every declaration body in `decls`.
(define (lint-walk-decl-list
  [decls : (& ast.AstDeclList)]
  [threshold : i64]
  [acc : LintFindings]) : LintFindings
  (match (ast.ast-decl-list-step decls)
    [(Nil) acc]
    [(Cons decl rest)
      (let
        [rest : ast.AstDeclList rest]
        (lint-walk-decl-list
          (& rest)
          threshold
          (lint-walk-decl decl threshold acc)))]))

;; Unreachable match arms (#9530) -------------------------------------------
;;
;; An arm is unreachable when one arm before it already matches every value it
;; matches. Lint sees one module's syntax, so subsumption is proved from
;; pattern shape only: `_` or a binder in a payload slot matches anything, a
;; variant needs the same name and arity with covering payloads, a literal
;; covers only itself, and an or-pattern is the union of its alternatives.
;; Coverage by several arms together needs the scrutinee's type and is not
;; checked here.
(define (lint-unreachable-arm-catch-all? [pattern : (& pattern ast.AstPattern)]) : bool
  (match pattern
    [(or (Wildcard) (Binding _) (Var _ _)) true]
    [_ false]))

(define (lint-unreachable-arm-literal-eq?
  [a : (& a ast.AstLiteral)]
  [b : (& b ast.AstLiteral)]) : bool
  (match a
    [(Int x _)
      (match b
        [(Int y _) (= x y)]
        [_ false])]
    [(Float x)
      (match b
        [(Float y) (string.eq x y)]
        [_ false])]
    [(Bool x)
      (match b
        [(Bool y) (= x y)]
        [_ false])]
    [(Char x)
      (match b
        [(Char y) (= x y)]
        [_ false])]
    [(String x)
      (match b
        [(String y) (= x y)]
        [_ false])]
    [(Unit)
      (match b
        [(Unit) true]
        [_ false])]))

(define (lint-unreachable-arm-same-variant? [a : i64] [b : i64]) : bool
  (= (ci.intern-qualified-base-id a) (ci.intern-qualified-base-id b)))

;: Whether every value `q` matches is matched by `p` alone.
(define (lint-unreachable-arm-subsumes?
  [p : (& p ast.AstPattern)]
  [q : (& q ast.AstPattern)]) : bool
  (cond
    [(lint-unreachable-arm-catch-all? p) true]
    [(lint-unreachable-arm-or? q)
      (match q
        [(Or alternatives)
          (for [index (iterator.range 0 alternatives.len)]
            (unless
              (lint-unreachable-arm-subsumes?
                p
                (& (array-ref alternatives.slots index)))
              (return false)))
          true]
        [_ false])]
    [else
      (match p
        [(Or alternatives)
          (for [index (iterator.range 0 alternatives.len)]
            (when
              (lint-unreachable-arm-subsumes?
                (& (array-ref alternatives.slots index))
                q)
              (return true)))
          false]
        [(Variant p-name p-items)
          (match q
            [(Variant q-name q-items)
              (and
                (lint-unreachable-arm-same-variant? p-name q-name)
                (lint-unreachable-arm-list-subsumes? p-items q-items))]
            [_ false])]
        [(Tuple p-items)
          (match q
            [(Tuple q-items)
              (lint-unreachable-arm-list-subsumes? p-items q-items)]
            [_ false])]
        [(Array p-items)
          (match q
            [(Array q-items)
              (lint-unreachable-arm-list-subsumes? p-items q-items)]
            [_ false])]
        [(Literal p-lit)
          (match q
            [(Literal q-lit) (lint-unreachable-arm-literal-eq? p-lit q-lit)]
            [_ false])]
        [_ false])]))

(define (lint-unreachable-arm-or? [pattern : (& pattern ast.AstPattern)]) : bool
  (match pattern
    [(Or _) true]
    [_ false]))

(define (lint-unreachable-arm-list-subsumes?
  [ps : (& ps ast.AstPatternList)]
  [qs : (& qs ast.AstPatternList)]) : bool
  (unless (= ps.len qs.len) (return false))
  (for [index (iterator.range 0 ps.len)]
    (unless
      (lint-unreachable-arm-subsumes?
        (& (array-ref ps.slots index))
        (& (array-ref qs.slots index)))
      (return false)))
  true)

;: An arm's pattern as checked here: at the top of an arm a bare name names a
;: nullary variant, so it covers only itself.
(define (lint-unreachable-arm-top-pattern
  [pattern : (& pattern ast.AstPattern)]) : ast.AstPattern
  (match pattern
    [(Binding name)
      (ast.ast-pat-variant-id name (ast.ast-pattern-list-with-capacity 0))]
    [(Or alternatives)
      (let
        [out : ast.AstPatternList
          (ast.ast-pattern-list-with-capacity alternatives.len)]
        (for [index (iterator.range 0 alternatives.len)]
          (ast.ast-pattern-list-push
            (&mut out)
            (lint-unreachable-arm-top-pattern
              (& (array-ref alternatives.slots index)))))
        (ast.ast-pat-or out))]
    [_ (ast.clone-ast-pattern pattern)]))

;: The earlier arm that covers arm `later`, or -1 when it stays reachable.
(define (lint-unreachable-arm-cover
  [tops : (& tops ast.AstPatternList)]
  [later : i64]) : i64
  (let
    [q (& (array-ref tops.slots later))]
    (for [index (iterator.range 0 later)]
      (when
        (lint-unreachable-arm-subsumes? (& (array-ref tops.slots index)) q)
        (return index)))
    (- 0 1)))

(define (lint-unreachable-match-arm-finding
  [span : ast.AstSourceSpan]
  [cover : i64]
  [cover-line : i64]) : LintFinding
  (lint-finding-new
    ""
    (str_cat.str-cat
      "unreachable match arm: arm "
      (string.int->string (+ cover 1))
      " (line "
      (string.int->string cover-line)
      ") already matches every value this arm matches")
    (lint-rule-unreachable-match-arm-id)
    0
    span
    (lint-fix-unproven)))

(define (lint-unreachable-arm-body [arm : (& arm ast.AstMatchArm)]) : i64
  (match arm
    [(Arm _ body) body]))

(define (lint-unreachable-match-arms-in-match
  [arms : (& arms ast.AstMatchArmList)]
  [acc : LintFindings]) : LintFindings
  (let
    [tops : ast.AstPatternList (ast.ast-pattern-list-with-capacity arms.len)]
    [out : LintFindings acc]
    (for [index (iterator.range 0 arms.len)]
      (match (& (array-ref arms.slots index))
        [(Arm pattern _)
          (ast.ast-pattern-list-push
            (&mut tops)
            (lint-unreachable-arm-top-pattern pattern))]))
    (for [later (iterator.range 1 arms.len)]
      (let
        [span : ast.AstSourceSpan
          (lint-no-effect-span-id
            (lint-unreachable-arm-body (& (array-ref arms.slots later))))]
        (when
          (> (ast.ast-source-span-start-line span) 0)
          (let
            [cover : i64 (lint-unreachable-arm-cover (& tops) later)]
            (when
              (>= cover 0)
              (set!
                out
                (lint-findings-add
                  (lint-unreachable-match-arm-finding
                    span
                    cover
                    (ast.ast-source-span-start-line
                      (lint-no-effect-span-id
                        (lint-unreachable-arm-body
                          (& (array-ref arms.slots cover))))))
                  out)))))))
    out))

(define (lint-unreachable-match-arms-expr [node-id : i64] [acc : LintFindings]) : LintFindings
  (match (ast.ast-node-get node-id)
    [(or (Quote _) (Quasiquote _)) acc]
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match _ arms)
          (lint-unreachable-match-arms-children
            node-id
            (lint-unreachable-match-arms-in-match (& arms) acc))])]
    [_ (lint-unreachable-match-arms-children node-id acc)]))

(define (lint-unreachable-match-arms-children
  [node-id : i64]
  [acc : LintFindings]) : LintFindings
  (let
    [children : ast.AstExprList
      (ast.ast-expr-child-ids (ast.ast-node-get node-id))]
    [out : LintFindings acc]
    (for [index (iterator.range 0 children.len)]
      (set!
        out
        (lint-unreachable-match-arms-expr
          (ast.ast-expr-list-get (& children) index 0)
          out)))
    out))

(define (lint-unreachable-match-arms-in-decl
  [decl : (& decl ast.AstDecl)]
  [acc : LintFindings]) : LintFindings
  (match decl
    [(or (Def _ _ _ body) (DefFn _ _ _ _ body _) (DefMacro _ _ _ _ body)
         (Test _ body _ _))
      (lint-unreachable-match-arms-expr body acc)]
    [(Unsafe inner) (lint-unreachable-match-arms-in-decl inner acc)]
    [(ModuleBody _ body) (lint-unreachable-match-arms-in-decl-list body acc)]
    [_ acc]))

;: Report each match arm the arms before it already make unreachable.
(define (lint-unreachable-match-arms-in-decl-list
  [decls : (& decls ast.AstDeclList)]
  [acc : LintFindings]) : LintFindings
  (let
    [out : LintFindings acc]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (set!
        out
        (lint-unreachable-match-arms-in-decl
          (ast.ast-decl-list-ref-borrowed decls index)
          out)))
    out))

(define (lint-program-with-source-options
  [source : (& str)]
  [decls : (& ast.AstDeclList)]
  [threshold : i64]
  [deprecated-string-concat : bool]
  [name-case : bool]) : LintFindings
  (let
    [_line-index : unit (lint-source-line-index-build! source)]
    [walked : LintFindings
      (lint-walk-decl-list decls threshold (lint-findings-empty))]
    [unused-assignments : LintFindings
      (lint-unused-assignments-in-decl-list decls walked)]
    [copy-on-update : LintFindings
      (lint-copy-on-update-structs-in-decl-list decls unused-assignments)]
    [single-element-array-cells : LintFindings
      (lint-single-element-array-cells-in-decl-list decls copy-on-update)]
    [unreachable-arms : LintFindings
      (lint-unreachable-match-arms-in-decl-list
        decls
        single-element-array-cells)]
    [unused-imports : LintFindings
      (lint-unused-imports-in-decl-list source decls unreachable-arms)]
    [with-locals : LintFindings
      (lint-unused-variables-in-decl-list
        source
        decls
        unused-imports
        name-case
        true)]
    [with-decls : LintFindings
      (if name-case
        (lint-name-case-in-decls source decls with-locals)
        with-locals)]
    (if deprecated-string-concat
      (lint-deprecated-string-concat-scan source with-decls)
      with-decls)))