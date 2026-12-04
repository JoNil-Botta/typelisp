(import lint_core)
(import token)

(defenum BaselineMode
  (Disabled)
  (Check)
  (Ratchet)
  (Generate))

(define (baseline-mode-name [mode : (& BaselineMode)]) : String
  (match mode
    [(Disabled) "disabled"]
    [(Check) "check"]
    [(Ratchet) "ratchet"]
    [(Generate) "generate"]))

(defenum LintDeclaration
  (Rule String lint_core.LintLevel)
  (Group String lint_core.LintLevel)
  (Baseline BaselineMode String))

(defstruct SpannedLintDeclaration
  (value LintDeclaration)
  (path String)
  (span token.SourceSpan))

(import stdlib.clone)
(import stdlib.vector)
(import stdlib.iterator)
(import (vector.vector SpannedLintDeclaration core) as declarations)

(clone.gen-clone LintDeclaration)

(clone.gen-clone SpannedLintDeclaration)

(define (clone-declarations [source : (& declarations.Vec)]) : declarations.Vec
  (let
    [out : declarations.Vec (declarations.new)]
    (for [i (iterator.range 0 (declarations.len source))]
      (declarations.push-ref!
        (&mut out)
        (clone-spanned-lint-declaration (& (array-ref source.slots i)))))
    out))