;; doc_extract_smoke.tl - Runnable structural smoke for doc_extract.tl.
(import doc_extract)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector doc_extract.DocItem core) as doc_item_vec)
(import format_rules)

(define (main) : i64
  (doc-extract-smoke))

(define (doc-item-ok?
  [item : doc_extract.DocItem]
  [kind-tag : i64]
  [name : String]
  [doc-text : String]
  [signature-fragment : String]) : bool
  (match item
    [(Item kind item-name item-doc signature _)
      (unless (= (doc_extract.doc-kind-tag kind) kind-tag) (return false))
      (unless (string.eq item-name name) (return false))
      (unless (string.eq item-doc doc-text) (return false))
      (string.contains signature signature-fragment)]))

(define (doc-extract-smoke-items-ok? [items : doc_item_vec.Vec]) : bool
  (unless (= (doc_extract.doc-item-list-count items) 6) (return false))
  (unless
    (doc-item-ok?
      (doc_extract.doc-item-list-ref items 0)
      1
      "answer"
      "answer doc\nstill answer"
      "(define answer : i64 42)")
    (return false))
  (unless
    (doc-item-ok?
      (doc_extract.doc-item-list-ref items 1)
      2
      "main"
      "function doc"
      "(define (main [argc : i64])")
    (return false))
  (unless
    (doc-item-ok?
      (doc_extract.doc-item-list-ref items 2)
      4
      "Maybe"
      "enum doc"
      "(defenum Maybe")
    (return false))
  (unless
    (doc-item-ok?
      (doc_extract.doc-item-list-ref items 3)
      3
      "io.emit"
      "external doc"
      "(extern (io.emit")
    (return false))
  (unless
    (doc-item-ok?
      (doc_extract.doc-item-list-ref items 4)
      5
      "Point"
      "struct doc"
      "(defstruct Point")
    (return false))
  (doc-item-ok?
    (doc_extract.doc-item-list-ref items 5)
    6
    "guard"
    "macro doc"
    "(defmacro (guard"))

(define (doc-extract-declaration-smoke-ok?) : bool
  (match (doc_extract.doc-extract-source
    ";: box doc
(defstruct Box_String
  (value String))

;: helper doc
(define (box-string-value [value : Box_String]) : String
  value.value)")
    [(Extraction _ items)
      (and
        (= (doc_extract.doc-item-list-count items) 2)
        (doc-item-ok?
          (doc_extract.doc-item-list-ref items 0)
          5
          "Box_String"
          "box doc"
          "(defstruct Box_String")
        (doc-item-ok?
          (doc_extract.doc-item-list-ref items 1)
          2
          "box-string-value"
          "helper doc"
          "(define (box-string-value"))]))

(define (doc-extract-source-line-smoke-ok?) : bool
  (match (doc_extract.doc-extract-source ";: docs\n(define answer : i64 42)\n")
    [(Extraction _ items)
      (and
        (= (doc_extract.doc-item-list-count items) 1)
        (=
          (doc_extract.doc-item-source-line
            (doc_extract.doc-item-list-ref items 0))
          2))]))

;; Extract `src` and check its module doc, its item count, and the doc text and
;; one-based source line of its first item.
(define (doc-extract-case-ok?
  [src : String]
  [module-doc : (& str)]
  [count : i64]
  [doc-text : (& str)]
  [source-line : i64]) : bool
  (match (doc_extract.doc-extract-source src)
    [(Extraction got-module items)
      (and
        (string.eq got-module module-doc)
        (= (doc_extract.doc-item-list-count items) count)
        (or
          (= count 0)
          (match (doc_extract.doc-item-list-ref items 0)
            [(Item _ _ got-doc _ got-line)
              (and (string.eq got-doc doc-text) (= got-line source-line))])))]))

(define (doc-format [src : String]) : String
  (match (format_rules.format-rules-render-source-width-result src 80)
    [(Ok formatted) formatted]
    [(Err _) (io.panic "doc-extract: format round-trip source rejected")]))

;; The same extraction before and after `typelisp fmt`; only the item's source
;; line moves, to `formatted-line`.
(define (doc-round-trip-ok?
  [src : String]
  [module-doc : (& str)]
  [count : i64]
  [doc-text : (& str)]
  [source-line : i64]
  [formatted-line : i64]) : bool
  (let
    [formatted : String (doc-format (string.copy (& src)))]
    (and
      (doc-extract-case-ok? src module-doc count doc-text source-line)
      (doc-extract-case-ok? formatted module-doc count doc-text formatted-line))))

;; Whitespace-only lines neither add doc text nor clear pending item docs.
(define (doc-extract-blank-line-smoke-ok?) : bool
  (let
    [doc : String "first\n```tl\n(define q : i64 1)\n```"]
    (and
      (doc-round-trip-ok?
        ";: first\n\n;: ```tl\n \t\n;: (define q : i64 1)\n;: ```\n\n\n(define answer : i64 42)\n"
        ""
        1
        doc
        9
        5)
      (doc-round-trip-ok?
        ";: first\r\n\r\n;: ```tl\r\n \t\r\n;: (define q : i64 1)\r\n;: ```\r\n\r\n\r\n(define answer : i64 42)\r\n"
        ""
        1
        doc
        9
        5))))

;; Comments, module docs, unsupported forms, other text, and EOF drop pending
;; item docs even across whitespace-only lines; trailing markers are comments.
(define (doc-extract-interruption-smoke-ok?) : bool
  (and
    (doc-round-trip-ok?
      ";: lost\n\n;; note\n\n(define x : i64 1)\n"
      ""
      0
      ""
      0
      0)
    (doc-round-trip-ok?
      ";: lost\r\n\r\n;# mod\r\n\r\n(define x : i64 1)\r\n"
      "mod"
      0
      ""
      0
      0)
    (doc-round-trip-ok?
      ";: lost\n\n(import stdlib.io)\n\n(define x : i64 1)\n;: lost\n(test t 1)\n(define y : i64 2)\n;: lost\n42\n(define z : i64 3)\n"
      ""
      0
      ""
      0
      0)
    (doc-round-trip-ok? ";: a\n\n;: b\n \t\n" "" 0 "" 0 0)
    (doc-round-trip-ok? ";: a\r\n\r\n" "" 0 "" 0 0)
    (doc-round-trip-ok?
      "(define a : i64 1) ;: not a doc\n(define b : i64 2) ;# not a module doc\n;: c doc\n(define c : i64 3)\n"
      ""
      1
      "c doc"
      4
      7)))

(define (doc-member-lines-from?
  [members : (__tl_dyn-array doc_extract.DocPublicMember)]
  [count : i64]
  [first : i64]) : bool
  (let
    [expected : i64 first]
    [ok : bool (= (array-length members) count)]
    (for [member (& members)]
      (unless (= member.source-line expected) (set! ok false))
      (+= expected 1))
    ok))

;; A lone `\r` ends a line as `\n` and `\r\n` do, so item and member source
;; lines of a CR-only file match the same file with LF endings.
(define (doc-extract-cr-only-source-lines-ok?) : bool
  (match (doc_extract.doc-extract-source
    ";: docs\r\r(define answer : i64 42)\r;: point\r(defstruct Point\r  (x i64)\r  (y i64))\r")
    [(Extraction _ items)
      (and
        (= (doc_extract.doc-item-list-count items) 2)
        (=
          (doc_extract.doc-item-source-line
            (doc_extract.doc-item-list-ref items 0))
          3)
        (=
          (doc_extract.doc-item-source-line
            (doc_extract.doc-item-list-ref items 1))
          5)
        (doc-member-lines-from?
          (doc_extract.doc-item-public-members
            (& (doc_extract.doc-item-list-ref items 1)))
          2
          6))]))

(define (doc-extract-smoke) : i64
  (match (doc_extract.doc-extract-source
    ";# Module title
;# second module line

;; ordinary comment ignored
;: answer doc
;: still answer
(define answer : i64 42)

;: lost before ordinary comment
;; ordinary comment clears pending docs
(define missed : i64 0)
(define ignored-quote-char : char '\"')
(define ignored-paren-char : char '(')
;: function doc
(define (main [argc : i64]) : i64
  answer)
; ordinary comment clears pending docs
;: enum doc
(defenum Maybe (None) (Some i64))

;# later module
;: external doc
(extern (io.emit [arg0 : String]) : unit)
;: struct doc
(defstruct Point (x i64) (y i64))
;: macro doc
(defmacro (guard [condition : bool] [body : unit]) : unit
  `(if ,condition ,body unit))
;: EOF unattached")
    [(Extraction module-doc items)
      (unless
        (string.eq module-doc "Module title\nsecond module line\nlater module")
        (return (io.panic "doc-extract: module doc smoke mismatch")))
      (unless
        (= (doc_extract.doc-item-list-count items) 6)
        (return (io.panic "doc-extract: item count smoke mismatch")))
      (unless
        (doc-extract-smoke-items-ok? items)
        (return (io.panic "doc-extract: item doc smoke mismatch")))
      (unless
        (doc-extract-declaration-smoke-ok?)
        (return (io.panic "doc-extract: declaration item mismatch")))
      (unless
        (doc-extract-source-line-smoke-ok?)
        (return (io.panic "doc-extract: declaration source line mismatch")))
      (unless
        (doc-extract-blank-line-smoke-ok?)
        (return (io.panic "doc-extract: blank-line attachment mismatch")))
      (unless
        (doc-extract-interruption-smoke-ok?)
        (return (io.panic "doc-extract: pending doc interruption mismatch")))
      (unless
        (doc-extract-cr-only-source-lines-ok?)
        (return (io.panic "doc-extract: CR-only source line mismatch")))
      (match (doc_extract.doc-extract-source
        ";# Legacy module
;: legacy item
(define legacy : i64 1)")
        [(Extraction legacy-module legacy-items)
          (unless
            (string.eq legacy-module "Legacy module")
            (return (io.panic "doc-extract: legacy module doc mismatch")))
          (unless
            (= (doc_extract.doc-item-list-count legacy-items) 1)
            (return (io.panic "doc-extract: legacy item count mismatch")))
          (unless
            (doc-item-ok?
              (doc_extract.doc-item-list-ref legacy-items 0)
              1
              "legacy"
              "legacy item"
              "(define legacy : i64 1)")
            (return (io.panic "doc-extract: legacy item mismatch")))
          42])]))