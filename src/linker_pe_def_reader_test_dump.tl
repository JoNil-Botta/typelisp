;; Test-only canonical projection of linker_pe_def_reader records: one line
;; per statement or entry with every token's line:column and byte span.
(import linker_pe_def_reader as def)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)

(define (span-text [s : (& def.DefSpan)]) : String
  (cat.str-cat
    (string.int->string s.line)
    ":"
    (string.int->string s.column)
    " ["
    (string.int->string s.start)
    ".."
    (string.int->string s.end)
    "]"))

(define (token-dump [label : (& str)] [t : (& def.DefToken)]) : String
  (cat.str-cat
    " "
    (string.copy label)
    " \""
    (string.copy (& t.text))
    "\" @"
    (span-text (& (def.copy-span (& t.span))))))

(define (flag-dump [label : (& str)] [on : bool] [s : (& def.DefSpan)]) : String
  (if on
    (cat.str-cat " " (string.copy label) " @" (span-text s))
    ""))

;: One canonical line per record, for tests and diagnostics.
(define (dump [file : (& file def.DefFile)]) : String
  (let
    [out
      (cat.str-cat
        "def "
        (string.copy (& file.source))
        "\n"
        (if file.library
          (cat.str-cat
            "library @"
            (span-text (& file.library-span))
            (if file.has-library-name
              (token-dump "name" (& file.library-name))
              "")
            "\n")
          "")
        "exports @"
        (span-text (& file.exports-span))
        "\n")]
    (for [e (& file.entries)]
      (set!
        out
        (cat.str-cat
          out
          "entry "
          (string.int->string e.index)
          (token-dump "name" (& e.name))
          (if e.has-target
            (token-dump "target" (& e.target))
            "")
          (if e.has-ordinal
            (cat.str-cat
              " ordinal "
              (string.int->string e.ordinal)
              (token-dump "as" (& e.ordinal-token)))
            "")
          (flag-dump "NONAME" e.noname (& e.noname-span))
          (flag-dump "DATA" e.data (& e.data-span))
          (flag-dump "PRIVATE" e.private (& e.private-span))
          "\n")))
    out))