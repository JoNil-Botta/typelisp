;; compiler_diagnostic_tests.tl - Diagnostic self-check fixtures split
;; from production compiler_diagnostic.tl.
;;
;; Holds the render/metadata/typecheck-code fixtures, the test-only
;; compiler-diagnostic-string-eq? helper (its only consumers are these
;; fixtures), the advisory producers (compiler-advisory-sink-push! and the list
;; push; no compiler phase emits advisories yet, only tests do), and the
;; compiler-diagnostic-self-test entry that drives them.
;; All production rendering and classification machinery stays in
;; compiler_diagnostic.tl.
(import stdlib.iterator)
(import compiler_diagnostic as cdiag)
(import token)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.arena)
(import stdlib.json)

(define (compiler-diagnostic-string-eq? [left : String] [right : String]) : bool
  (let
    [left-len : i64 (string.string-length left)]
    [right-len : i64 (string.string-length right)]
    (if (= left-len right-len)
      (let
        [idx : i64 0]
        [ok : bool true]
        (while (and ok (< idx left-len))
          (if (= (string.string-ref left idx) (string.string-ref right idx))
            unit
            (set! ok false))
          (+= idx 1))
        ok)
      false)))

(define (compiler-diagnostic-render-ok?) : bool
  (string.eq
    (let
      [diag
        (cdiag.compiler-diagnostic-simple
          "demo.tl"
          3
          7
          "parse: malformed define")]
      (cdiag.compiler-diagnostic-render diag))
    "demo.tl:3:7: parse: malformed define"))

(define (compiler-diagnostic-flat-secondary-ok?) : bool
  (string.eq
    (let
      [diag
        (cdiag.compiler-diagnostic-with-secondary
          (&
            (cdiag.compiler-diagnostic-simple
              "template.tl"
              2
              14
              "type mismatch"))
          (cdiag.CompilerDiagnosticSpan "caller.tl" 7 9 7 15)
          (CompilerDiagnosticSomeString
            "in expansion of macro `demo` invoked here"))]
      (cdiag.compiler-diagnostic-render diag))
    "template.tl:2:14: type mismatch\nrelated: caller.tl:7:9: in expansion of macro `demo` invoked here"))

(define (compiler-diagnostic-source-error-ok?) : bool
  (let
    [err : token.SourceError
      (token.SourceError
        "lexer: unexpected character"
        (token.SourceSpan 4 5 4 6)
        TokenError)]
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-from-source-error "input.tl" err)]
    (and
      (string.eq (cdiag.compiler-diagnostic-path diag) "input.tl")
      (string.eq
        (cdiag.compiler-diagnostic-code-or-empty (& diag))
        (cdiag.compiler-diagnostic-code-parse-malformed-token))
      (= (cdiag.compiler-diagnostic-line diag) 4)
      (= (cdiag.compiler-diagnostic-col diag) 5)
      (string.eq
        (cdiag.compiler-diagnostic-message diag)
        "lexer: unexpected character"))))

(define (compiler-diagnostic-rewrite-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple "old.tl" 1 2 "old")]
    [moved : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-path (& diag) "new.tl")]
    [rewritten : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-message (& moved) "new message")]
    (and
      (string.eq (cdiag.compiler-diagnostic-path rewritten) "new.tl")
      (= (cdiag.compiler-diagnostic-line rewritten) 1)
      (= (cdiag.compiler-diagnostic-col rewritten) 2)
      (string.eq (cdiag.compiler-diagnostic-message rewritten) "new message"))))

(define (compiler-diagnostic-fallback-path-ok?) : bool
  (let
    [unlocated : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple "" 4 9 "synthetic")]
    [located : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple "leaf.tl" 7 22 "source")]
    [fallback : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-fallback-path
        (cdiag.compiler-diagnostic-copy-ref (& unlocated))
        "root.tl")]
    [preserved : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-fallback-path located "root.tl")]
    [empty-fallback : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-fallback-path unlocated "")]
    (and
      (string.eq (cdiag.compiler-diagnostic-path fallback) "root.tl")
      (= (cdiag.compiler-diagnostic-line fallback) 4)
      (= (cdiag.compiler-diagnostic-col fallback) 9)
      (string.eq (cdiag.compiler-diagnostic-path preserved) "leaf.tl")
      (= (cdiag.compiler-diagnostic-line preserved) 7)
      (= (cdiag.compiler-diagnostic-col preserved) 22)
      (string.eq (cdiag.compiler-diagnostic-path empty-fallback) ""))))

;; A diagnostic in `whole.tl`, a three-line head followed by a tail: pathless
;; and `whole.tl` spans move to the head or the tail by line, tail lines count
;; from the tail's first line, and a span in another file stays put.
(define (compiler-diagnostic-split-at-line-span-is?
  [span : (& span cdiag.CompilerDiagnosticSpan)]
  [path : String]
  [start-line : i64]
  [end-line : i64]) : bool
  (and
    (string.eq (cdiag.compiler-diagnostic-span-path span) path)
    (= (cdiag.compiler-diagnostic-span-start-line span) start-line)
    (= (cdiag.compiler-diagnostic-span-end-line span) end-line)))

(define (compiler-diagnostic-split-at-line-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-fix
        (cdiag.compiler-diagnostic-with-secondary
          (&
            (cdiag.compiler-diagnostic-with-secondary
              (&
                (cdiag.compiler-diagnostic-with-secondary
                  (&
                    (cdiag.compiler-diagnostic-with-primary-span
                      (&
                        (cdiag.compiler-diagnostic-simple "" 5 2 "in the tail"))
                      (cdiag.CompilerDiagnosticSpan "" 5 2 6 4)))
                  (cdiag.CompilerDiagnosticSpan "other.tl" 9 1 9 3)
                  CompilerDiagnosticNoString))
              (cdiag.CompilerDiagnosticSpan "whole.tl" 4 1 4 2)
              CompilerDiagnosticNoString))
          (cdiag.CompilerDiagnosticSpan "" 2 1 2 5)
          CompilerDiagnosticNoString)
        (&
          (cdiag.compiler-diagnostic-fix-new
            "fix"
            CompilerDiagnosticMachineApplicable
            (cdiag.compiler-diagnostic-text-edit-single
              (cdiag.compiler-diagnostic-text-edit-new
                (cdiag.CompilerDiagnosticSpan "" 6 1 6 1)
                "x")))))]
    [split : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-split-at-line
        (& diag)
        "whole.tl"
        3
        "head.tl"
        "tail.tl")]
    [primary : cdiag.CompilerDiagnosticSpan
      (cdiag.compiler-diagnostic-primary-span split)]
    [labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-secondary-spans split)]
    [head-label : cdiag.CompilerDiagnosticLabel
      (cdiag.compiler-diagnostic-label-list-get labels 0)]
    [tail-label : cdiag.CompilerDiagnosticLabel
      (cdiag.compiler-diagnostic-label-list-get labels 1)]
    [other-label : cdiag.CompilerDiagnosticLabel
      (cdiag.compiler-diagnostic-label-list-get labels 2)]
    [fixes : cdiag.CompilerDiagnosticFixSeq
      (cdiag.compiler-diagnostic-fixes split)]
    [fix : cdiag.CompilerDiagnosticFix
      (unsafe
        (ptr-read (ptr-offset (__tl_array-data fixes.slots) 0)))]
    [edit : cdiag.CompilerDiagnosticTextEdit
      (unsafe
        (ptr-read (ptr-offset (__tl_array-data fix.edits.slots) 0)))]
    [in-head : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-split-at-line
        (& (cdiag.compiler-diagnostic-simple "whole.tl" 3 7 "in the head"))
        "whole.tl"
        3
        "head.tl"
        "tail.tl")]
    (and
      (compiler-diagnostic-split-at-line-span-is? (& primary) "tail.tl" 2 3)
      (= (cdiag.compiler-diagnostic-col split) 2)
      (compiler-diagnostic-split-at-line-span-is?
        (& head-label.span)
        "head.tl"
        2
        2)
      (compiler-diagnostic-split-at-line-span-is?
        (& tail-label.span)
        "tail.tl"
        1
        1)
      (compiler-diagnostic-split-at-line-span-is?
        (& other-label.span)
        "other.tl"
        9
        9)
      (compiler-diagnostic-split-at-line-span-is? (& edit.span) "tail.tl" 3 3)
      (string.eq (cdiag.compiler-diagnostic-path in-head) "head.tl")
      (= (cdiag.compiler-diagnostic-line in-head) 3)
      (= (cdiag.compiler-diagnostic-col in-head) 7))))

(define (compiler-diagnostic-source-render-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-help
        (&
          (cdiag.compiler-diagnostic-with-code
            (& (cdiag.compiler-diagnostic-simple "test.tl" 3 6 "type mismatch"))
            "E0001"))
        "expected i64, found bool")]
    [source : String "(define x true)\n(define y 42)\n(+ x y)\n"]
    [out : String (cdiag.compiler-diagnostic-render-source diag source)]
    (compiler-diagnostic-string-eq?
      out
      "error[E0001]: type mismatch\n  --> test.tl:3:6\n   |\n 3 | (+ x y)\n   |      ^\n   = help: expected i64, found bool\n")))

(define (compiler-diagnostic-source-render-minimal-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-level
        (& (cdiag.compiler-diagnostic-simple "lib.tl" 1 1 "heads up"))
        CompilerDiagnosticWarning)]
    [out : String (cdiag.compiler-diagnostic-render-source diag "x\n")]
    (compiler-diagnostic-string-eq?
      out
      "warning: heads up\n  --> lib.tl:1:1\n   |\n 1 | x\n   | ^\n")))

(define (compiler-diagnostic-note-render-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-note
        (cdiag.compiler-diagnostic-simple "note.tl" 2 3 "has note")
        "generated identity: generated:demo")]
    [source-out : String
      (cdiag.compiler-diagnostic-render-source
        (cdiag.compiler-diagnostic-copy-ref (& diag))
        "a\nb\n")]
    (and
      (string.eq
        (cdiag.compiler-diagnostic-render diag)
        "note.tl:2:3: has note\nnote: generated identity: generated:demo")
      (compiler-diagnostic-string-eq?
        source-out
        "error: has note\n  --> note.tl:2:3\n   |\n 2 | b\n   |   ^\n   = note: generated identity: generated:demo\n"))))

(cfg
  test
  (define (compiler-diagnostic-source-render-secondary-ok?) : bool
    (let
      [diag : cdiag.CompilerDiagnostic
        (cdiag.compiler-diagnostic-with-note
          (cdiag.compiler-diagnostic-with-help
            (&
              (cdiag.compiler-diagnostic-with-code
                (&
                  (cdiag.compiler-diagnostic-with-secondary
                    (&
                      (cdiag.compiler-diagnostic-with-secondary
                        (&
                          (cdiag.compiler-diagnostic-from-span
                            "meta.tl"
                            (token.SourceSpan 1 2 1 8)
                            "metadata"))
                        (cdiag.CompilerDiagnosticSpan "" 3 4 3 5)
                        (CompilerDiagnosticSomeString "second related")))
                    (cdiag.CompilerDiagnosticSpan "" 2 11 2 13)
                    (CompilerDiagnosticSomeString "first related")))
                "E1234"))
            "inspect references")
          "first note")]
      [source : String "(define x true)\n(define y 42)\n(+ x y)\n"]
      [out : String (cdiag.compiler-diagnostic-render-source diag source)]
      (compiler-diagnostic-string-eq?
        out
        "error[E1234]: metadata\n  --> meta.tl:1:2\n   |\n 1 | (define x true)\n   |  ^^^^^^\n  --> meta.tl:2:11\n   |\n 2 | (define y 42)\n   |           ^^ first related\n  --> meta.tl:3:4\n   |\n 3 | (+ x y)\n   |    ^ second related\n   = help: inspect references\n   = note: first note\n"))))

;; The line index splits lines by the shared terminator rule: `\n`, `\r\n` and a
;; lone `\r` each end one line, which a line's text excludes, and there is one
;; more line than there are terminators.
(define (compiler-diagnostic-source-line-is?
  [text : String]
  [line : i64]
  [expected : String]) : bool
  (let
    [source : cdiag.CompilerDiagnosticSource
      (cdiag.compiler-diagnostic-source-index text)]
    (match (cdiag.compiler-diagnostic-source-line (& source) line)
      [(CompilerDiagnosticSomeString got) (string.eq got expected)]
      [CompilerDiagnosticNoString false])))

(define (compiler-diagnostic-source-line-none? [text : String] [line : i64]) : bool
  (let
    [source : cdiag.CompilerDiagnosticSource
      (cdiag.compiler-diagnostic-source-index text)]
    (match (cdiag.compiler-diagnostic-source-line (& source) line)
      [(CompilerDiagnosticSomeString _) false]
      [CompilerDiagnosticNoString true])))

(define (compiler-diagnostic-source-index-ok?) : bool
  (and
    ;; First line, and a last line with no trailing newline.
    (compiler-diagnostic-source-line-is? "ab\ncd" 1 "ab")
    (compiler-diagnostic-source-line-is? "ab\ncd" 2 "cd")
    ;; A trailing newline leaves an empty last line; one past it is absent.
    (compiler-diagnostic-source-line-is? "ab\n" 2 "")
    (compiler-diagnostic-source-line-none? "ab\n" 3)
    ;; The empty text has one empty line.
    (compiler-diagnostic-source-line-is? "" 1 "")
    (compiler-diagnostic-source-line-none? "" 2)
    ;; Lines past the end, and before the first.
    (compiler-diagnostic-source-line-none? "ab\ncd" 3)
    (compiler-diagnostic-source-line-none? "ab\ncd" 0)
    ;; CRLF and a lone CR each end one line, and neither CR is line text.
    (compiler-diagnostic-source-line-is? "a\r\nb\r\n" 1 "a")
    (compiler-diagnostic-source-line-is? "a\r\nb\r\n" 2 "b")
    (compiler-diagnostic-source-line-is? "a\r\nb\r\n" 3 "")
    (compiler-diagnostic-source-line-none? "a\r\nb\r\n" 4)
    (compiler-diagnostic-source-line-is? "a\rb\r" 1 "a")
    (compiler-diagnostic-source-line-is? "a\rb\r" 2 "b")
    (compiler-diagnostic-source-line-is? "a\rb\r" 3 "")
    (compiler-diagnostic-source-line-none? "a\rb\r" 4)
    (compiler-diagnostic-source-line-is? "a\r\rb\n\r\nc" 2 "")
    (compiler-diagnostic-source-line-is? "a\r\rb\n\r\nc" 3 "b")
    (compiler-diagnostic-source-line-is? "a\r\rb\n\r\nc" 5 "c")
    (compiler-diagnostic-source-line-is? "x\n\n\ny" 3 "")
    (compiler-diagnostic-source-line-is? "x\n\n\ny" 4 "y")))

;; The caret sits under the reported byte column as the line is drawn: tabs
;; before it are copied, and a multi-byte UTF-8 character takes one space
;; before the span and one `^` inside it.
(define (compiler-diagnostic-source-caret-span-ok?
  [source : String]
  [start-col : i64]
  [end-col : i64]
  [expected : String]) : bool
  (compiler-diagnostic-string-eq?
    (cdiag.compiler-diagnostic-render-source
      (cdiag.compiler-diagnostic-from-span
        "pad.tl"
        (token.SourceSpan 2 start-col 2 end-col)
        "lexer: unexpected character")
      source)
    expected))

(define (compiler-diagnostic-source-caret-padding-ok?
  [source : String]
  [col : i64]
  [expected : String]) : bool
  (compiler-diagnostic-source-caret-span-ok? source col col expected))

(define (compiler-diagnostic-source-caret-alignment-ok?) : bool
  (and
    (compiler-diagnostic-source-caret-padding-ok?
      "(a)\n\t\t(define x : i64 $)\n"
      19
      "error: lexer: unexpected character\n  --> pad.tl:2:19\n   |\n 2 | \t\t(define x : i64 $)\n   | \t\t                ^\n")
    ;; CRLF and lone-CR text draw the same line, with no stray CR.
    (compiler-diagnostic-source-caret-padding-ok?
      "(a)\r\n\t\t(define x : i64 $)\r\n"
      19
      "error: lexer: unexpected character\n  --> pad.tl:2:19\n   |\n 2 | \t\t(define x : i64 $)\n   | \t\t                ^\n")
    (compiler-diagnostic-source-caret-padding-ok?
      "(a)\r\t\t(define x : i64 $)\r"
      19
      "error: lexer: unexpected character\n  --> pad.tl:2:19\n   |\n 2 | \t\t(define x : i64 $)\n   | \t\t                ^\n")
    (compiler-diagnostic-source-caret-padding-ok?
      "(a)\n(define s : String \"héllo\" $)\n"
      29
      "error: lexer: unexpected character\n  --> pad.tl:2:29\n   |\n 2 | (define s : String \"héllo\" $)\n   |                            ^\n")
    ;; Bytes 21..26 spell `héllo`: five characters, five carets.
    (compiler-diagnostic-source-caret-span-ok?
      "(a)\n(define s : String \"héllo\" $)\n"
      21
      27
      "error: lexer: unexpected character\n  --> pad.tl:2:21\n   |\n 2 | (define s : String \"héllo\" $)\n   |                     ^^^^^\n")))

;; A secondary label on a line before the primary one, and on the primary's
;; own line, both quote the right source line from the one index.
(define (compiler-diagnostic-source-render-earlier-secondary-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-secondary
        (&
          (cdiag.compiler-diagnostic-with-secondary
            (&
              (cdiag.compiler-diagnostic-from-span
                "back.tl"
                (token.SourceSpan 3 2 3 3)
                "late use"))
            (cdiag.CompilerDiagnosticSpan "" 3 4 3 5)
            (CompilerDiagnosticSomeString "same line")))
        (cdiag.CompilerDiagnosticSpan "" 1 9 1 10)
        (CompilerDiagnosticSomeString "defined here"))]
    [source : String "(define x true)\n(define y 42)\n(+ x y)"]
    [out : String (cdiag.compiler-diagnostic-render-source diag source)]
    (compiler-diagnostic-string-eq?
      out
      "error: late use\n  --> back.tl:3:2\n   |\n 3 | (+ x y)\n   |  ^\n  --> back.tl:1:9\n   |\n 1 | (define x true)\n   |         ^ defined here\n  --> back.tl:3:4\n   |\n 3 | (+ x y)\n   |    ^ same line\n")))

(define (compiler-diagnostic-end-span-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-from-span
        "input.tl"
        (token.SourceSpan 2 3 2 9)
        "wide token")]
    [moved : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-path (& diag) "moved.tl")]
    (and
      (= (cdiag.compiler-diagnostic-end-line moved) 2)
      (= (cdiag.compiler-diagnostic-end-col moved) 9)
      (string.eq (cdiag.compiler-diagnostic-path moved) "moved.tl"))))

(define (compiler-diagnostic-metadata-ok?) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-note
        (cdiag.compiler-diagnostic-with-note
          (cdiag.compiler-diagnostic-with-secondary
            (&
              (cdiag.compiler-diagnostic-with-secondary
                (&
                  (cdiag.compiler-diagnostic-with-category
                    (&
                      (cdiag.compiler-diagnostic-with-code
                        (&
                          (cdiag.compiler-diagnostic-simple
                            "meta.tl"
                            1
                            2
                            "metadata"))
                        "E1234"))
                    "typecheck"))
                (cdiag.CompilerDiagnosticSpan "first.tl" 3 4 3 7)
                (CompilerDiagnosticSomeString "first related")))
            (cdiag.CompilerDiagnosticSpan "other.tl" 4 5 4 8)
            (CompilerDiagnosticSomeString "related"))
          "first note")
        "second note")]
    [labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-secondary-spans diag)]
    [notes : cdiag.CompilerDiagnosticNoteList
      (cdiag.compiler-diagnostic-notes diag)]
    [first-label : cdiag.CompilerDiagnosticLabel
      (cdiag.compiler-diagnostic-label-list-get labels 0)]
    [second-label : cdiag.CompilerDiagnosticLabel
      (cdiag.compiler-diagnostic-label-list-get labels 1)]
    (and
      (= (cdiag.compiler-diagnostic-label-list-count labels) 2)
      (= (cdiag.compiler-diagnostic-note-list-count notes) 2)
      (string.eq
        (cdiag.compiler-diagnostic-note-list-get notes 0)
        "second note")
      (string.eq (cdiag.compiler-diagnostic-note-list-get notes 1) "first note")
      (string.eq
        (cdiag.compiler-diagnostic-span-path (& first-label.span))
        "other.tl")
      (string.eq
        (cdiag.compiler-diagnostic-span-path (& second-label.span))
        "first.tl")
      (match (cdiag.compiler-diagnostic-code diag)
        [(CompilerDiagnosticSomeString code) (string.eq code "E1234")]
        [CompilerDiagnosticNoString false]))))

(define (compiler-diagnostic-code-or-empty-ok?) : bool
  (let
    [uncoded : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple "none.tl" 1 1 "none")]
    [coded : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code (& uncoded) "E1234")]
    (and
      (string.eq (cdiag.compiler-diagnostic-code-or-empty uncoded) "")
      (string.eq (cdiag.compiler-diagnostic-code-or-empty coded) "E1234"))))

(define (compiler-diagnostic-dense-sequences-ok?) : bool
  (let
    [base : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple "dense.tl" 1 1 "base")]
    [note-one : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-note
        (cdiag.compiler-diagnostic-copy-ref (& base))
        "one")]
    [note-two : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-note
        (cdiag.compiler-diagnostic-copy-ref (& note-one))
        "two")]
    [label-one : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-secondary
        (& base)
        (cdiag.CompilerDiagnosticSpan "one.tl" 1 1 1 2)
        CompilerDiagnosticNoString)]
    [label-two : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-secondary
        (& label-one)
        (cdiag.CompilerDiagnosticSpan "two.tl" 2 1 2 2)
        CompilerDiagnosticNoString)]
    [base-notes : cdiag.CompilerDiagnosticNoteList
      (cdiag.compiler-diagnostic-notes base)]
    [one-notes : cdiag.CompilerDiagnosticNoteList
      (cdiag.compiler-diagnostic-notes note-one)]
    [two-notes : cdiag.CompilerDiagnosticNoteList
      (cdiag.compiler-diagnostic-notes note-two)]
    [base-labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-secondary-spans base)]
    [one-labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-secondary-spans label-one)]
    [two-labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-secondary-spans label-two)]
    [empty-diagnostics : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-empty)]
    [single-diagnostics : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-single
        (cdiag.compiler-diagnostic-simple "dense.tl" 1 1 "single"))]
    [diagnostics : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-empty)]
    (cdiag.compiler-diagnostic-list-push!
      (&mut diagnostics)
      (cdiag.compiler-diagnostic-simple "dense.tl" 1 1 "one"))
    (cdiag.compiler-diagnostic-list-push!
      (&mut diagnostics)
      (cdiag.compiler-diagnostic-simple "dense.tl" 3 1 "three"))
    (cdiag.compiler-diagnostic-list-insert!
      (&mut diagnostics)
      1
      (cdiag.compiler-diagnostic-simple "dense.tl" 2 1 "two"))
    (and
      (= (cdiag.compiler-diagnostic-note-list-count base-notes) 0)
      (= (cdiag.compiler-diagnostic-note-list-count one-notes) 1)
      (= (cdiag.compiler-diagnostic-note-list-count two-notes) 2)
      (string.eq (cdiag.compiler-diagnostic-note-list-get one-notes 0) "one")
      (string.eq (cdiag.compiler-diagnostic-note-list-get two-notes 0) "two")
      (string.eq (cdiag.compiler-diagnostic-note-list-get two-notes 1) "one")
      (= (cdiag.compiler-diagnostic-label-list-count base-labels) 0)
      (= (cdiag.compiler-diagnostic-label-list-count one-labels) 1)
      (= (cdiag.compiler-diagnostic-label-list-count two-labels) 2)
      (= (cdiag.compiler-diagnostic-list-count empty-diagnostics) 0)
      (= (cdiag.compiler-diagnostic-list-count single-diagnostics) 1)
      (= (cdiag.compiler-diagnostic-list-count diagnostics) 3)
      (=
        (cdiag.compiler-diagnostic-line
          (cdiag.compiler-diagnostic-list-ref (& diagnostics) 0))
        1)
      (=
        (cdiag.compiler-diagnostic-line
          (cdiag.compiler-diagnostic-list-ref (& diagnostics) 1))
        2)
      (=
        (cdiag.compiler-diagnostic-line
          (cdiag.compiler-diagnostic-list-ref (& diagnostics) 2))
        3))))

;; A typecheck error states its kind where it is raised and the code follows
;; the kind, never the wording (#7139). Kinds map one-to-one onto the
;; typecheck rows of the registry, in registry order.
(define (compiler-diagnostic-typecheck-kind-row-is?
  [kind : cdiag.CompilerTypecheckKind]
  [index : i64]) : bool
  (and
    (string.eq
      (cdiag.compiler-diagnostic-code-for-typecheck-kind kind)
      (cdiag.compiler-diagnostic-code-registry-code index))
    (string.eq
      (cdiag.compiler-diagnostic-typecheck-tag kind)
      (str_cat.str-cat
        (cdiag.compiler-diagnostic-typecheck-tag-prefix)
        (cdiag.compiler-diagnostic-code-registry-code index)
        ":"))))

(define (compiler-diagnostic-typecheck-kind-rows-ok?) : bool
  (and
    (compiler-diagnostic-typecheck-kind-row-is? (Unclassified) 1)
    (compiler-diagnostic-typecheck-kind-row-is? (UnboundName) 2)
    (compiler-diagnostic-typecheck-kind-row-is? (ArityMismatch) 3)
    (compiler-diagnostic-typecheck-kind-row-is? (NonExhaustiveMatch) 4)
    (compiler-diagnostic-typecheck-kind-row-is? (UnknownStructField) 5)
    (compiler-diagnostic-typecheck-kind-row-is? (RegionEscape) 6)
    (compiler-diagnostic-typecheck-kind-row-is? (TypeMismatch) 7)
    (compiler-diagnostic-typecheck-kind-row-is? (BorrowViolation) 8)
    (compiler-diagnostic-typecheck-kind-row-is? (MoveViolation) 9)
    (compiler-diagnostic-typecheck-kind-row-is? (UnsafeContext) 10)
    (compiler-diagnostic-typecheck-kind-row-is? (LifetimeMismatch) 11)
    (compiler-diagnostic-typecheck-kind-row-is? (ResourceOwnership) 12)
    (compiler-diagnostic-typecheck-kind-row-is? (ArenaOwnership) 13)
    (compiler-diagnostic-typecheck-kind-row-is? (Pattern) 14)
    (compiler-diagnostic-typecheck-kind-row-is? (Spmd) 15)
    (compiler-diagnostic-typecheck-kind-row-is? (Place) 16)
    (compiler-diagnostic-typecheck-kind-row-is? (ControlFlow) 17)
    (compiler-diagnostic-typecheck-kind-row-is? (ThreadSafety) 18)
    (compiler-diagnostic-typecheck-kind-row-is? (ComptimeConstraint) 19)
    (compiler-diagnostic-typecheck-kind-row-is? (UnsafeCallableEffect) 20)
    (compiler-diagnostic-typecheck-kind-row-is? (ForeignGlobalWrite) 21)
    (compiler-diagnostic-typecheck-kind-row-is? (OpaqueRepresentation) 22)
    (compiler-diagnostic-typecheck-kind-row-is? (GlobalBorrowCall) 23)))

;; Parse kinds map one-to-one onto the parse rows of the registry (#7135).
(define (compiler-diagnostic-parse-kind-row-is?
  [kind : cdiag.CompilerParseKind]
  [index : i64]) : bool
  (let
    [code : String (cdiag.compiler-diagnostic-code-registry-code index)]
    (and
      (cdiag.compiler-diagnostic-parse-code? (& code))
      (string.eq
        (cdiag.compiler-diagnostic-code-for-parse-kind kind)
        (string.copy (& code)))
      (string.eq
        (cdiag.compiler-diagnostic-parse-tag kind)
        (str_cat.str-cat
          (cdiag.compiler-diagnostic-typecheck-tag-prefix)
          code
          ":")))))

(define (compiler-diagnostic-parse-kind-rows-ok?) : bool
  (and
    (compiler-diagnostic-parse-kind-row-is? (UnclassifiedParse) 0)
    (compiler-diagnostic-parse-kind-row-is? (UnbalancedDelimiter) 24)
    (compiler-diagnostic-parse-kind-row-is? (MalformedToken) 25)
    (compiler-diagnostic-parse-kind-row-is? (MalformedForm) 26)
    (compiler-diagnostic-parse-kind-row-is? (InvalidPattern) 27)
    (compiler-diagnostic-parse-kind-row-is? (UnknownKeyword) 81)
    (compiler-diagnostic-parse-kind-row-is? (DuplicateMetadata) 82)
    (compiler-diagnostic-parse-kind-row-is? (RemovedSyntax) 83)
    (not
      (cdiag.compiler-diagnostic-parse-code?
        (& (cdiag.compiler-diagnostic-code-typecheck))))
    (not (cdiag.compiler-diagnostic-parse-code? "E010"))
    (not (cdiag.compiler-diagnostic-parse-code? "E01000"))
    (not (cdiag.compiler-diagnostic-parse-code? ""))))

;; A parse tag rides the typecheck tag transport: the diagnostic built from a
;; tagged message takes the kind's code whatever the wording says, and the tag
;; never reaches the text. Turning the diagnostic back into error text keeps
;; its parse code, and untagging the raw message gives the text back.
(define (compiler-diagnostic-parse-kind-transport-ok?) : bool
  (let
    [decoy : String "parse: expected pattern; unterminated list; malformed let"]
    [tagged : String
      (cdiag.compiler-diagnostic-parse-tagged
        (MalformedForm)
        (string.copy (& decoy)))]
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-at-start "" (string.copy (& tagged)))]
    (and
      (string.eq
        (compiler-diagnostic-built-code (string.copy (& tagged)))
        "E0103")
      (string.eq (cdiag.compiler-diagnostic-message diag) decoy)
      (string.eq
        (compiler-diagnostic-built-code
          (cdiag.compiler-diagnostic-parse-tagged
            (InvalidPattern)
            "parse: malformed let"))
        "E0104")
      (string.eq
        (compiler-diagnostic-built-code
          (cdiag.compiler-diagnostic-parse-tagged
            (UnclassifiedParse)
            "parse: unknown define metadata :x"))
        "E0100")
      (string.eq (compiler-diagnostic-built-code (string.copy (& decoy))) "")
      (string.eq
        (cdiag.compiler-diagnostic-typecheck-error-text (& diag))
        tagged)
      (string.eq
        (cdiag.compiler-diagnostic-untagged-message (string.copy (& tagged)))
        decoy))))

;; A lexer or reader error is coded by its kind, whatever its text says, and
;; keeps its message and span.
(define (compiler-diagnostic-source-error-code-is?
  [kind : token.SourceErrorKind]
  [message : String]
  [want : String]) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-from-source-error
        "lexed.tl"
        (token.source-error-new
          (string.copy (& message))
          (token.SourceSpan 3 4 3 5)
          kind))]
    (and
      (string.eq (cdiag.compiler-diagnostic-code-or-empty (& diag)) want)
      (string.eq (cdiag.compiler-diagnostic-message diag) message)
      (= (cdiag.compiler-diagnostic-line (& diag)) 3)
      (= (cdiag.compiler-diagnostic-col (& diag)) 4)
      (= (cdiag.compiler-diagnostic-end-col (& diag)) 5))))

(define (compiler-diagnostic-source-error-codes-ok?) : bool
  (and
    (compiler-diagnostic-source-error-code-is?
      TokenError
      "reader: unterminated list"
      "E0102")
    (compiler-diagnostic-source-error-code-is?
      DelimiterError
      "lexer: unexpected character"
      "E0101")))

;; The code a diagnostic built from `message` carries, or "" for none.
(define (compiler-diagnostic-built-code [message : String]) : String
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-at-start "" message)]
    (match (cdiag.compiler-diagnostic-code (& diag))
      [(CompilerDiagnosticSomeString code) code]
      [CompilerDiagnosticNoString ""])))

;; The wording of a tagged message never changes its code: text full of other
;; families' words keeps the kind it was raised with, and a reworded message
;; keeps its code. The tag never reaches the rendered text, an explicit code
;; wins over it, and nested codes survive a round trip through error text.
(define (compiler-diagnostic-typecheck-kind-transport-ok?) : bool
  (let
    [decoy : String
      "typecheck: cleanup foreach SPMD arity mismatch unbound name cannot escape borrow requires"]
    [tagged : String
      (cdiag.compiler-diagnostic-typecheck-tagged
        (TypeMismatch)
        (string.copy (& decoy)))]
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-at-start "" (string.copy (& tagged)))]
    [explicit : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-new
        (string.copy (& tagged))
        CompilerDiagnosticError
        (CompilerDiagnosticSomeString "E0100")
        CompilerDiagnosticNoString
        (cdiag.CompilerDiagnosticSpan "" 1 1 1 1)
        CompilerDiagnosticNoString
        (cdiag.compiler-diagnostic-label-list-empty)
        (cdiag.compiler-diagnostic-note-list-empty))]
    (and
      (string.eq
        (compiler-diagnostic-built-code (string.copy (& tagged)))
        "E0206")
      (string.eq (cdiag.compiler-diagnostic-message diag) decoy)
      (string.eq
        (compiler-diagnostic-built-code
          (cdiag.compiler-diagnostic-typecheck-tagged
            (UnboundName)
            "typecheck: no binding called `x` is visible here"))
        "E0201")
      (string.eq
        (compiler-diagnostic-built-code
          (cdiag.compiler-diagnostic-typecheck-tagged
            (UnboundName)
            "typecheck: unbound name x"))
        "E0201")
      (string.eq
        (compiler-diagnostic-built-code "typecheck: unbound name x")
        "")
      (string.eq (compiler-diagnostic-built-code "__tl_tc_kind:E0206") "")
      (string.eq
        (compiler-diagnostic-built-code "__tl_tc_kind:E0299:typecheck: x")
        "E0299")
      (string.eq
        (compiler-diagnostic-built-code "__tl_tc_kind:E0106:typecheck: x")
        "E0106")
      (string.eq
        (compiler-diagnostic-built-code "__tl_tc_kind:E0206-typecheck: x")
        "")
      (not (string.contains (& tagged) "|"))
      (match (cdiag.compiler-diagnostic-code (& explicit))
        [(CompilerDiagnosticSomeString code) (string.eq code "E0100")]
        [CompilerDiagnosticNoString false])
      (string.eq (cdiag.compiler-diagnostic-message explicit) decoy)
      (string.eq
        (cdiag.compiler-diagnostic-typecheck-error-text (& diag))
        tagged)
      (string.eq
        (cdiag.compiler-diagnostic-typecheck-error-text (& explicit))
        (str_cat.str-cat "__tl_tc_kind:E0100:" (string.copy (& decoy))))
      (string.eq
        (cdiag.compiler-diagnostic-untagged-message (string.copy (& decoy)))
        decoy))))

(define (compiler-diagnostic-code-registry-ok?) : bool
  (let
    [count : i64 (cdiag.compiler-diagnostic-code-registry-count)]
    [index : i64 0]
    [ok : bool (= count 84)]
    (while (and ok (< index count))
      (let
        [code : String (cdiag.compiler-diagnostic-code-registry-code index)]
        [other : i64 (+ index 1)]
        (if (and
          (> (string.string-length code) 0)
          (>
            (string.string-length
              (cdiag.compiler-diagnostic-code-registry-title index))
            0)
          (>
            (string.string-length
              (compiler-diagnostic-code-registry-category index))
            0)
          (>
            (string.string-length
              (compiler-diagnostic-code-registry-owner index))
            0))
          unit
          (set! ok false))
        (while (and ok (< other count))
          (if (string.eq
            code
            (cdiag.compiler-diagnostic-code-registry-code other))
            (set! ok false)
            unit)
          (+= other 1)))
      (+= index 1))
    (and
      ok
      (string.eq (cdiag.compiler-diagnostic-code-registry-code count) "")
      (string.eq (cdiag.compiler-diagnostic-code-registry-title count) "")
      (string.eq (compiler-diagnostic-code-registry-category count) "")
      (string.eq (compiler-diagnostic-code-registry-owner count) ""))))

(define (compiler-advisory-phase-copy [phase : cdiag.CompilerAdvisoryPhase]) : cdiag.CompilerAdvisoryPhase
  (match phase
    [(Semantic) Semantic]
    [(Lowering) Lowering]
    [(Optimization) Optimization]
    [(RegisterAllocation) RegisterAllocation]
    [(Backend) Backend]))

(define (compiler-advisory-list-grow!
  [advisories : (&mut advisories cdiag.CompilerAdvisoryList)]) : unit
  (let
    [count : i64 advisories.len]
    [old-capacity : i64 (array-length advisories.slots)]
    [new-capacity : i64
      (if (< old-capacity 1)
        4
        (* old-capacity 2))]
    [next : (__tl_dyn-array cdiag.CompilerAdvisory)
      (__tl_make-array cdiag.CompilerAdvisory new-capacity)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref next index)
        (cdiag.compiler-advisory-copy-ref
          (& (array-ref advisories.slots index)))))
    (set! advisories.slots next)))

(define (compiler-advisory-list-push!
  [advisories : (&mut advisories cdiag.CompilerAdvisoryList)]
  [phase : cdiag.CompilerAdvisoryPhase]
  [diagnostic : cdiag.CompilerDiagnostic]) : unit
  (if (< advisories.len (array-length advisories.slots))
    unit
    (compiler-advisory-list-grow! advisories))
  (let
    [index : i64 advisories.len]
    (set!
      (array-ref advisories.slots index)
      (cdiag.CompilerAdvisory phase diagnostic))
    (set! advisories.len (+ index 1))))

;; Return false for an error-level diagnostic instead of silently reclassifying
;; it. The caller retains the original value and must take its ordinary fatal
;; path. Accepted advisories are deep-copied while the sink arena is current.
(define (compiler-advisory-sink-push!
  [sink : cdiag.CompilerAdvisorySink]
  [phase : cdiag.CompilerAdvisoryPhase]
  [diagnostic : (& diagnostic cdiag.CompilerDiagnostic)]) : bool
  (if (match (cdiag.compiler-diagnostic-level diagnostic)
    [(CompilerDiagnosticError) true]
    [_ false])
    false
    (unsafe
      (let
        [data : (Ptr cdiag.CompilerAdvisorySinkData)
          (cdiag.compiler-advisory-sink-view sink)]
        [payload-arena : i64
          (if (= (deref data).payload-arena 0)
            (arena.tl_arena_make_small)
            (deref data).payload-arena)]
        [advisories : cdiag.CompilerAdvisoryList
          (if (= (deref data).payload-arena 0)
            (in-arena
              (unsafe
                (arena.from-raw-handle payload-arena))
              (cdiag.compiler-advisory-list-with-capacity 4))
            (deref data).advisories)]
        (in-arena
          (unsafe
            (arena.from-raw-handle payload-arena))
          (compiler-advisory-list-push!
            (&mut advisories)
            (compiler-advisory-phase-copy phase)
            (cdiag.compiler-diagnostic-copy-ref diagnostic)))
        (cdiag.compiler-advisory-sink-data-set!
          sink
          (cdiag.CompilerAdvisorySinkData
            payload-arena
            advisories
            (deref data).generation))
        true))))

(define (compiler-diagnostic-advisory-warning
  [path : String]
  [line : i64]
  [message : String]) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-with-level
    (& (cdiag.compiler-diagnostic-simple path line 1 message))
    CompilerDiagnosticWarning))

(define (compiler-diagnostic-advisory-sink-ok?) : bool
  (let
    [sink-a : cdiag.CompilerAdvisorySink (cdiag.compiler-advisory-sink-new)]
    [sink-b : cdiag.CompilerAdvisorySink (cdiag.compiler-advisory-sink-new)]
    [_append : unit
      (with-scratch
        (let
          [semantic : cdiag.CompilerDiagnostic
            (compiler-diagnostic-advisory-warning "first.tl" 1 "semantic")]
          [lowering : cdiag.CompilerDiagnostic
            (compiler-diagnostic-advisory-warning "first.tl" 2 "lowering")]
          [optimization : cdiag.CompilerDiagnostic
            (compiler-diagnostic-advisory-warning "first.tl" 3 "optimization")]
          [regalloc : cdiag.CompilerDiagnostic
            (compiler-diagnostic-advisory-warning "first.tl" 4 "regalloc")]
          [backend : cdiag.CompilerDiagnostic
            (compiler-diagnostic-advisory-warning "first.tl" 5 "backend")]
          [other : cdiag.CompilerDiagnostic
            (compiler-diagnostic-advisory-warning "other.tl" 1 "other job")]
          [fatal : cdiag.CompilerDiagnostic
            (cdiag.compiler-diagnostic-simple "first.tl" 6 1 "fatal")]
          (compiler-advisory-sink-push! sink-a Semantic (& semantic))
          (compiler-advisory-sink-push! sink-a Lowering (& lowering))
          (compiler-advisory-sink-push! sink-a Optimization (& optimization))
          (compiler-advisory-sink-push! sink-a RegisterAllocation (& regalloc))
          (compiler-advisory-sink-push! sink-a Backend (& backend))
          (compiler-advisory-sink-push! sink-b Semantic (& other))
          (compiler-advisory-sink-push! sink-a Backend (& fatal))
          unit))]
    [a : cdiag.CompilerAdvisoryList
      (cdiag.compiler-advisory-sink-snapshot sink-a)]
    [b : cdiag.CompilerAdvisoryList
      (cdiag.compiler-advisory-sink-snapshot sink-b)]
    [a0 : cdiag.CompilerAdvisory (cdiag.compiler-advisory-list-get (& a) 0)]
    [a4 : cdiag.CompilerAdvisory (cdiag.compiler-advisory-list-get (& a) 4)]
    [b0 : cdiag.CompilerAdvisory (cdiag.compiler-advisory-list-get (& b) 0)]
    [a0-diagnostic : cdiag.CompilerDiagnostic
      (cdiag.compiler-advisory-diagnostic (& a0))]
    [a4-diagnostic : cdiag.CompilerDiagnostic
      (cdiag.compiler-advisory-diagnostic (& a4))]
    [b0-diagnostic : cdiag.CompilerDiagnostic
      (cdiag.compiler-advisory-diagnostic (& b0))]
    [before-reset : bool
      (and
        (= (cdiag.compiler-advisory-list-count (& a)) 5)
        (= (cdiag.compiler-advisory-list-count (& b)) 1)
        (match (cdiag.compiler-advisory-phase (& a0))
          [(Semantic) true]
          [_ false])
        (match (cdiag.compiler-advisory-phase (& a4))
          [(Backend) true]
          [_ false])
        (string.eq (cdiag.compiler-diagnostic-message a0-diagnostic) "semantic")
        (string.eq (cdiag.compiler-diagnostic-message a4-diagnostic) "backend")
        (string.eq
          (cdiag.compiler-diagnostic-message b0-diagnostic)
          "other job"))]
    (cdiag.compiler-advisory-sink-reset! sink-a)
    (let
      [after-reset : cdiag.CompilerAdvisoryList
        (cdiag.compiler-advisory-sink-snapshot sink-a)]
      (and
        before-reset
        (= (cdiag.compiler-advisory-list-count (& after-reset)) 0)
        (= (compiler-advisory-sink-generation sink-a) 1)
        (let
          [still-b : cdiag.CompilerAdvisoryList
            (cdiag.compiler-advisory-sink-snapshot sink-b)]
          (= (cdiag.compiler-advisory-list-count (& still-b)) 1))))))

;; Two in-memory sources for the event round trip: `main.tl` and `dep.tl`.
(define (compiler-diagnostic-event-source [path : (& str)]) : cdiag.CompilerDiagnosticSource
  (cond
    [(string.eq path "main.tl")
      (cdiag.compiler-diagnostic-source-index "(define x 1)\n(f \"é\" x)\n")]
    [(string.eq path "dep.tl")
      (cdiag.compiler-diagnostic-source-index "(defmacro (m) x)\n")]
    [else (cdiag.compiler-diagnostic-source-unavailable)]))

;; A diagnostic with every structured field: code and category, help, two
;; notes, a labelled secondary in another file, a macro invocation frame, and
;; one fix whose edits name the primary file implicitly and `dep.tl`
;; explicitly.
(define (compiler-diagnostic-event-fixture) : cdiag.CompilerDiagnostic
  (let
    [edits : (__tl_dyn-array cdiag.CompilerDiagnosticTextEdit)
      (__tl_make-array cdiag.CompilerDiagnosticTextEdit 2)]
    [_main-edit : unit
      (set!
        (array-ref edits 0)
        (cdiag.compiler-diagnostic-text-edit-new
          (cdiag.CompilerDiagnosticSpan "" 2 9 2 10)
          "y"))]
    [_dep-edit : unit
      (set!
        (array-ref edits 1)
        (cdiag.compiler-diagnostic-text-edit-new
          (cdiag.CompilerDiagnosticSpan "dep.tl" 1 15 1 16)
          "\"q\""))]
    [base : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-category
        (&
          (cdiag.compiler-diagnostic-with-code
            (&
              (cdiag.compiler-diagnostic-with-primary-span
                (& (cdiag.compiler-diagnostic-simple "main.tl" 2 9 "bad \"x\""))
                (cdiag.CompilerDiagnosticSpan "main.tl" 2 9 2 10)))
            "E0206"))
        "typecheck")]
    [labelled : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-secondary
        (& (cdiag.compiler-diagnostic-with-help (& base) "use y"))
        (cdiag.CompilerDiagnosticSpan "dep.tl" 1 1 1 17)
        (CompilerDiagnosticSomeString "defined here"))]
    [framed : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-macro-secondary-if-new
        labelled
        (& (cdiag.CompilerDiagnosticSpan "main.tl" 1 1 1 13))
        (& (CompilerDiagnosticSomeString "in expansion of `m`"))
        "m")]
    (cdiag.compiler-diagnostic-with-fix
      (cdiag.compiler-diagnostic-with-note
        (cdiag.compiler-diagnostic-with-note framed "first")
        "second")
      (&
        (cdiag.compiler-diagnostic-fix-new
          "rename"
          CompilerDiagnosticMachineApplicable
          (cdiag.CompilerDiagnosticTextEditSeq edits 2))))))

;; Edits that overlap once the pathless one takes the diagnostic's path make
;; the fix invalid, so the diagnostic keeps no fix.
(define (compiler-diagnostic-overlapping-fix-rejected?) : bool
  (let
    [edits : (__tl_dyn-array cdiag.CompilerDiagnosticTextEdit)
      (__tl_make-array cdiag.CompilerDiagnosticTextEdit 2)]
    [_implicit : unit
      (set!
        (array-ref edits 0)
        (cdiag.compiler-diagnostic-text-edit-new
          (cdiag.CompilerDiagnosticSpan "" 2 9 2 11)
          "y"))]
    [_explicit : unit
      (set!
        (array-ref edits 1)
        (cdiag.compiler-diagnostic-text-edit-new
          (cdiag.CompilerDiagnosticSpan "main.tl" 2 10 2 12)
          "z"))]
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-fix
        (cdiag.compiler-diagnostic-simple "main.tl" 2 9 "bad")
        (&
          (cdiag.compiler-diagnostic-fix-new
            "rename"
            CompilerDiagnosticMachineApplicable
            (cdiag.CompilerDiagnosticTextEditSeq edits 2))))]
    (= (cdiag.compiler-diagnostic-fixes diag).len 0)))

(define (compiler-diagnostic-event-text-fixture) : String
  (cdiag.compiler-diagnostic-event-text
    (& (compiler-diagnostic-event-fixture))
    "typecheck"
    compiler-diagnostic-event-source))

;; The `diagnostic` event is valid JSON and keeps every field of the fixture,
;; with each span in its own file and inherited edit paths made explicit.
(define (compiler-diagnostic-event-round-trip-ok?) : bool
  (let
    [text : String (compiler-diagnostic-event-text-fixture)]
    (and
      (compiler-diagnostic-overlapping-fix-rejected?)
      (match (json.parse
        (& (string.substring (& text) 0 (- (string.string-length text) 1))))
        [(OkJson _) true]
        [(ErrJson _) false])
      (string.eq
        text
        "{\"schema_version\":1,\"kind\":\"diagnostic\",\"severity\":\"error\",\"message\":\"bad \\\"x\\\"\",\"position_encoding\":\"utf-8\",\"phase\":\"typecheck\",\"code\":\"E0206\",\"category\":\"typecheck\",\"help\":\"use y\",\"primary\":{\"path\":\"main.tl\",\"start\":{\"line\":2,\"column\":9,\"byte_offset\":21},\"end\":{\"line\":2,\"column\":10,\"byte_offset\":22}},\"secondary\":[{\"span\":{\"path\":\"main.tl\",\"start\":{\"line\":1,\"column\":1,\"byte_offset\":0},\"end\":{\"line\":1,\"column\":13,\"byte_offset\":12}},\"label\":\"in expansion of `m`\",\"macro_name\":\"m\"},{\"span\":{\"path\":\"dep.tl\",\"start\":{\"line\":1,\"column\":1,\"byte_offset\":0},\"end\":{\"line\":1,\"column\":17,\"byte_offset\":16}},\"label\":\"defined here\",\"macro_name\":null}],\"notes\":[\"second\",\"first\"],\"fixes\":[{\"title\":\"rename\",\"applicability\":\"machine-applicable\",\"edits\":[{\"span\":{\"path\":\"main.tl\",\"start\":{\"line\":2,\"column\":9,\"byte_offset\":21},\"end\":{\"line\":2,\"column\":10,\"byte_offset\":22}},\"replacement\":\"y\"},{\"span\":{\"path\":\"dep.tl\",\"start\":{\"line\":1,\"column\":15,\"byte_offset\":14},\"end\":{\"line\":1,\"column\":16,\"byte_offset\":15}},\"replacement\":\"\\\"q\\\"\"}]}]}\n"))))

(define (compiler-diagnostic-self-test) : i64
  (begin
    (unless (compiler-diagnostic-render-ok?) (return 1))
    (unless (compiler-diagnostic-flat-secondary-ok?) (return 1))
    (unless (compiler-diagnostic-source-error-ok?) (return 2))
    (unless (compiler-diagnostic-rewrite-ok?) (return 3))
    (unless (compiler-diagnostic-fallback-path-ok?) (return 3))
    (unless (compiler-diagnostic-split-at-line-ok?) (return 3))
    (unless (compiler-diagnostic-source-render-ok?) (return 4))
    (unless (compiler-diagnostic-source-render-minimal-ok?) (return 4))
    (unless (compiler-diagnostic-note-render-ok?) (return 4))
    (cfg
      test
      (unless (compiler-diagnostic-source-render-secondary-ok?) (return 4))
      unit)
    (unless (compiler-diagnostic-source-index-ok?) (return 4))
    (unless (compiler-diagnostic-source-caret-alignment-ok?) (return 4))
    (unless
      (compiler-diagnostic-source-render-earlier-secondary-ok?)
      (return 4))
    (unless (compiler-diagnostic-end-span-ok?) (return 4))
    (unless (compiler-diagnostic-metadata-ok?) (return 4))
    (unless (compiler-diagnostic-code-or-empty-ok?) (return 4))
    (unless (compiler-diagnostic-dense-sequences-ok?) (return 4))
    (unless (compiler-diagnostic-code-registry-ok?) (return 4))
    (unless (compiler-diagnostic-advisory-sink-ok?) (return 4))
    (unless (compiler-diagnostic-typecheck-kind-rows-ok?) (return 5))
    (unless (compiler-diagnostic-typecheck-kind-transport-ok?) (return 5))
    (unless (compiler-diagnostic-parse-kind-rows-ok?) (return 6))
    (unless (compiler-diagnostic-parse-kind-transport-ok?) (return 6))
    (unless (compiler-diagnostic-source-error-codes-ok?) (return 6))
    (unless (compiler-diagnostic-event-round-trip-ok?) (return 7))
    42))

(define (compiler-advisory-sink-generation [sink : cdiag.CompilerAdvisorySink]) : i64
  (unsafe
    (deref (cdiag.compiler-advisory-sink-view sink)).generation))

(define (compiler-diagnostic-code-registry-category [index : i64]) : String
  (let
    [code : String (cdiag.compiler-diagnostic-code-registry-code index)]
    (cond
      [(cdiag.compiler-diagnostic-parse-code? (& code)) "parse"]
      [(string.is-string-prefix-at (& code) "E02" 0) "typecheck"]
      [(string.is-string-prefix-at (& code) "E03" 0) "load"]
      [(string.eq code "E0501") "macro"]
      [(string.eq code "E0502") "macro"]
      [(string.eq code "E0503") "macro"]
      [(string.eq code "E0504") "macro"]
      [(string.eq code "E0505") "comptime"]
      [(string.eq code "E0506") "comptime"]
      [(string.eq code "E0507") "comptime"]
      [else (cdiag.compiler-diagnostic-command-registry-entry index).category])))

(define (compiler-diagnostic-code-registry-owner [index : i64]) : String
  (let
    [category : String (compiler-diagnostic-code-registry-category index)]
    (cond
      [(string.eq category "parse") "parser"]
      [(string.eq category "typecheck") "typechecker"]
      [(string.eq category "load") "loader"]
      [(string.eq category "macro") "macro expander"]
      [(string.eq category "comptime") "compile-time evaluator"]
      [else (cdiag.compiler-diagnostic-command-registry-entry index).owner])))