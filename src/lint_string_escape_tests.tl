;; unknown-string-escape findings over small sources, discovered by inline-test
;; CI.
(import stdlib.io)
(import stdlib.string)
(import lint_core)
(import lint_string_escape)

(define (assert [condition : bool] [message : String]) : unit
  (unless condition (io.panic message)))

(define (escape-findings [source : String]) : lint_core.LintFindings
  (lint_string_escape.lint-string-escape-scan
    (& source)
    (lint_core.lint-findings-empty)))

;; Finding `index` has `subject` and spans `line`:`start-col`..`end-col`.
(define (escape-finding-is?
  [findings : (& lint_core.LintFindings)]
  [index : i64]
  [subject : (& str)]
  [line : i64]
  [start-col : i64]
  [end-col : i64]) : bool
  (let
    [finding : lint_core.LintFinding
      (lint_core.lint-findings-ref findings index)]
    (and
      (string.eq finding.rule-id "unknown-string-escape")
      (string.eq finding.subject subject)
      (= (cast finding.span.start-line : i64) line)
      (= (cast finding.span.start-col : i64) start-col)
      (= (cast finding.span.end-line : i64) line)
      (= (cast finding.span.end-col : i64) end-col))))

(test
  unknown-string-escape-reports-each-unknown-escape
  (let
    [findings
      (escape-findings "(define s : String \"\\b\\x01\\0\\n\\t\\r\\\\\\\"\")")]
    (assert (= findings.len 3) "three unknown escapes")
    (assert
      (escape-finding-is? (& findings) 0 "\\b" 1 21 23)
      "\\b is reported at its span")
    (assert
      (escape-finding-is? (& findings) 1 "\\x" 1 23 25)
      "\\x01 is reported at its backslash and next character")
    (assert
      (escape-finding-is? (& findings) 2 "\\0" 1 27 29)
      "\\0 is reported at its span")))

(test
  unknown-string-escape-ignores-comments-chars-and-known-escapes
  (assert
    (=
      (lint_core.lint-findings-count
        (escape-findings
          "; \"\\q\" in a comment\n(define c : char '\\0')\n(define t : String \"a\\\\q\\\"\")"))
      0)
    "comments, char literals and known escapes are not findings"))

(test
  unknown-string-escape-spans-multiline-and-utf8
  (let
    [findings (escape-findings "(define s : String \"x\n  \\e \\é\")")]
    (assert (= findings.len 2) "two unknown escapes")
    (assert
      (escape-finding-is? (& findings) 0 "\\e" 2 3 5)
      "an escape on a continuation line uses that line")
    (assert
      (escape-finding-is? (& findings) 1 "\\é" 2 6 9)
      "an escaped multibyte character spans the whole character")))

(test
  unknown-string-escape-skips-unlexable-source
  (assert
    (= (escape-findings "(define s : String \"\\q").len 0)
    "a source the lexer rejects has no findings"))