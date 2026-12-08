;;; unknown-string-escape: a default-on lint that reports every escape in a
;;; string literal other than `\n`, `\t`, `\r`, `\\` and `\"`.
;;;
;;; The lexer decodes those five and lets any other escaped byte stand for
;;; itself (SPEC section 2.3), so `"\0"` is the character `0`, not a NUL byte.
;;; Character literals reject the same escapes with E0102 (SPEC section 5.1).
;;; The scan visits only the lexer's own string tokens and finds each one's
;;; end with the lexer's scanner, so comments, character literals and symbols
;;; are never read as strings.
(import stdlib.string)
(import compiler_ast_types as ast)
(import source_text_core as source_text)
(import token)
(import lex as lexer)
(import lint_core)

;; True for the escaped bytes the lexer decodes: `n`, `t`, `r`, and the two
;; escapes that must be escaped to appear at all, `\` and `"`.
(define (string-escape-known? [c : char]) : bool
  (or (= c 'n') (= c 't') (= c 'r') (= c '\\') (= c '"')))

;; UTF-8 continuation byte: the escape's span covers the whole character.
(define (string-escape-continuation? [c : char]) : bool
  (= (bit-and (cast c : i64) 192) 128))

(define (string-escape-finding
  [source : (& source str)]
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [start : i64]
  [end : i64]) : lint_core.LintFinding
  (let
    [line-index : i64 (source_text.source-text-line-index line-starts start)]
    [col : i64 (+ (- start (array-ref line-starts line-index)) 1)]
    (lint_core.lint-finding-new
      (string.substring source start (- end start))
      (lint_core.lint-rule-unknown-string-escape-message)
      (lint_core.lint-rule-unknown-string-escape-id)
      0
      (ast.ast-source-span
        (+ line-index 1)
        col
        (+ line-index 1)
        (+ col (- end start)))
      (lint_core.LintFixUnavailable
        "unknown-string-escape"
        (lint_core.lint-rule-unknown-string-escape-suggestion)))))

;; Report the unknown escapes of the string literal whose opening quote is at
;; `open`.
(define (string-escape-scan-literal
  [source : (& source str)]
  [line-starts : (& line-starts (__tl_dyn-array i64))]
  [open : i64]
  [acc : lint_core.LintFindings]) : lint_core.LintFindings
  (let
    [n : i64 (string.string-length source)]
    [findings : lint_core.LintFindings acc]
    (match (lexer.scan-str-end-result source (+ open 1) n)
      [(Err _) unit]
      [(Ok close)
        (let
          [index : i64 (+ open 1)]
          (while (< index close)
            (if (= (string.string-ref source index) '\\')
              (let
                [escaped : char (string.string-ref source (+ index 1))]
                [end : i64 (+ index 2)]
                (unless
                  (string-escape-known? escaped)
                  (while (and
                    (< end close)
                    (string-escape-continuation? (string.string-ref source end)))
                    (+= end 1))
                  (set!
                    findings
                    (lint_core.lint-findings-add
                      (string-escape-finding source line-starts index end)
                      findings)))
                (set! index end))
              (+= index 1))))])
    findings))

;; Report every unknown string escape in `source`. A source the lexer rejects
;; has no findings: its lexer error is the file's only diagnostic.
(define (lint-string-escape-scan
  [source : (& source str)]
  [acc : lint_core.LintFindings]) : lint_core.LintFindings
  (match (lexer.spanned-result source)
    [(Err _) acc]
    [(Ok toks)
      (let
        [line-starts : (__tl_dyn-array i64)
          (source_text.source-text-line-starts source)]
        [findings : lint_core.LintFindings acc]
        [index : i64 0]
        (while (!= (lint_core.lint-token-tag-at (& toks) index) (token.tag-end))
          (when
            (= (lint_core.lint-token-tag-at (& toks) index) (token.tag-str))
            (set!
              findings
              (string-escape-scan-literal
                source
                (& line-starts)
                (+
                  (source_text.source-text-line-start
                    (& line-starts)
                    (lint_core.lint-token-line-at (& toks) index))
                  (- (lint_core.lint-token-col-at (& toks) index) 1))
                findings)))
          (+= index 1))
        findings)]))