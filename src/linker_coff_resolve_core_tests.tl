;; Decision table for the COFF symbol policy (#7102): every COMDAT selection
;; pair a leader and a later candidate can form, and the directive helpers.
;; scripts/verify-coff-resolution-policy.sh checks the same rules against
;; lld-link through whole links.
(import linker_coff_resolve_core as rc)
(import linker_static_graph as graph)
(import linker_explain as explain)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.test)

(define (section! [g : (&mut graph.Graph)] [size : i64] [fill : u8]) : i64
  (let
    [bytes (__tl_make-array u8 size)]
    (for [i (iterator.range 0 size)]
      (set! (array-ref bytes i) fill))
    (graph.add-section! g (graph.LinkSection ".rdata$k" 2 4 size bytes -1 -1 0))
    (- g.sections.len 1)))

(define (outcome [choice : rc.Choice]) : String
  (match choice
    [(Lead) "lead"]
    [(Lose _) "lose"]
    [(Replace _) "replace"]
    [(Conflict _ why) (cat.str-cat "conflict: " why)]))

;; A leader of `kind` and `size`, then one candidate; the candidate's outcome.
(define (pair
  [kind : i64]
  [size : i64]
  [fill : i64]
  [relocations : String]
  [other : i64]
  [other-size : i64]
  [other-fill : i64]
  [other-relocations : String]) : String
  (let
    [g (graph.new)]
    [p (rc.new)]
    [first (section! (&mut g) size (cast fill : u8))]
    [second (section! (&mut g) other-size (cast other-fill : u8))]
    (test.assert-string-eq
      (& (outcome (rc.choose! (&mut p) (& g) "k" first kind relocations)))
      "lead"
      "the first candidate leads")
    (outcome (rc.choose! (&mut p) (& g) "k" second other other-relocations))))

(define (row [want : (& str)] [got : String] [label : (& str)]) : unit
  (test.assert-string-eq (& got) want (string.copy label)))

(define (comdat-table) : unit
  (row "lose" (pair rc.any 8 1 "" rc.any 16 2 "") "ANY keeps the first")
  (row
    "replace"
    (pair rc.any 8 1 "" rc.largest 16 2 "")
    "ANY then larger LARGEST")
  (row
    "lose"
    (pair rc.largest 16 1 "" rc.any 8 2 "")
    "LARGEST then smaller ANY")
  (row
    "lose"
    (pair rc.largest 8 1 "" rc.largest 8 2 "")
    "LARGEST tie keeps the first")
  (row "replace" (pair rc.largest 8 1 "" rc.largest 16 2 "") "LARGEST grows")
  (row
    "conflict: NODUPLICATES COMDAT defined twice"
    (pair rc.no-duplicates 8 1 "" rc.no-duplicates 8 1 "")
    "NODUPLICATES")
  (row "lose" (pair rc.same-size 8 1 "" rc.same-size 8 2 "") "SAME_SIZE equal")
  (row
    "conflict: SAME_SIZE COMDAT sizes differ"
    (pair rc.same-size 8 1 "" rc.same-size 16 1 "")
    "SAME_SIZE differs")
  (row
    "lose"
    (pair rc.exact-match 8 1 "0:4=x+0;" rc.exact-match 8 1 "0:4=x+0;")
    "EXACT_MATCH equal")
  (row
    "conflict: EXACT_MATCH COMDAT contents differ"
    (pair rc.exact-match 8 1 "" rc.exact-match 8 2 "")
    "EXACT_MATCH bytes differ")
  (row
    "conflict: EXACT_MATCH COMDAT contents differ"
    (pair rc.exact-match 8 1 "0:4=x+0;" rc.exact-match 8 1 "0:4=y+0;")
    "EXACT_MATCH relocations differ")
  (row
    "conflict: COMDAT selections differ: ANY and SAME_SIZE"
    (pair rc.any 8 1 "" rc.same-size 8 1 "")
    "ANY and SAME_SIZE")
  (row
    "conflict: COMDAT selections differ: NODUPLICATES and ANY"
    (pair rc.no-duplicates 8 1 "" rc.any 8 1 "")
    "NODUPLICATES and ANY")
  (row
    "conflict: COMDAT selections differ: LARGEST and EXACT_MATCH"
    (pair rc.largest 8 1 "" rc.exact-match 8 1 "")
    "LARGEST and EXACT_MATCH"))

;; ANY mixed with LARGEST leaves a LARGEST leader: a later larger ANY wins.
(define (mixed-chain) : unit
  (let
    [g (graph.new)]
    [p (rc.new)]
    [a (section! (&mut g) 8 (cast 1 : u8))]
    [b (section! (&mut g) 16 (cast 2 : u8))]
    [c (section! (&mut g) 32 (cast 3 : u8))]
    (row
      "lead"
      (outcome (rc.choose! (&mut p) (& g) "k" a rc.largest ""))
      "LARGEST leads")
    (row
      "replace"
      (outcome (rc.choose! (&mut p) (& g) "k" b rc.any ""))
      "larger ANY")
    (row
      "replace"
      (outcome (rc.choose! (&mut p) (& g) "k" c rc.any ""))
      "largest ANY")
    (row
      "lead"
      (outcome (rc.choose! (&mut p) (& g) "other" a rc.any ""))
      "another key")))

(define (status [s : graph.Status]) : String
  (match s
    [(Ok) "ok"]
    [(Err why) why]))

(define (directives) : unit
  (let
    [g (graph.new)]
    [p (rc.new)]
    (rc.link-library! (&mut p) "C:\\SDK\\Lib\\Kernel32.LIB")
    (test.assert-true
      (rc.default-library? (& p) "kernel32")
      "a library on the link")
    (test.assert-true
      (rc.default-library? (& p) "KERNEL32.lib")
      "case and suffix ignored")
    (test.assert-true
      (not (rc.default-library? (& p) "libcmt"))
      "not on the link")
    (rc.suppress! (&mut p) "LIBCMT.lib")
    (test.assert-true (rc.default-library? (& p) "libcmt") "suppressed by name")
    (test.assert-true
      (not (rc.default-library? (& p) "oldnames"))
      "only that name")
    (rc.suppress! (&mut p) "")
    (test.assert-true (rc.default-library? (& p) "oldnames") "/NODEFAULTLIB")
    (row
      "ok"
      (status (rc.mismatch! (&mut p) (&mut g) "mode" "1" -1))
      "first pair")
    (row
      "ok"
      (status (rc.mismatch! (&mut p) (&mut g) "mode" "1" -1))
      "same pair")
    (test.assert-true
      (string.is-string-prefix-at
        (& (status (rc.mismatch! (&mut p) (&mut g) "mode" "2" -1)))
        "/FAILIFMISMATCH: mismatch detected for \"mode\": "
        0)
      "different value")
    (row
      "ok"
      (status (rc.alternate! (&mut p) (&mut g) "a" "b" -1))
      "alternate name")
    (row
      "ok"
      (status (rc.alternate! (&mut p) (&mut g) "a" "b" -1))
      "same alternate")
    (test.assert-true
      (string.is-string-prefix-at
        (& (status (rc.alternate! (&mut p) (&mut g) "a" "c" -1)))
        "duplicate symbol: \"a\" (/ALTERNATENAME conflicts: \"a\"=\"b\" and \"a\"=\"c\")"
        0)
      "conflicting alternate")
    (rc.include! (&mut p) "first" -1)
    (rc.include! (&mut p) "second" -1)
    (row "first" (rc.next-include! (&mut p)) "includes in order")
    (row "second" (rc.next-include! (&mut p)) "second include")
    (row "" (rc.next-include! (&mut p)) "includes drained")))

;; Input text in a diagnostic is quoted, escaped and bounded.
(define (quoting) : unit
  (row "\"plain\"" (explain.quoted "plain") "plain text")
  (row "\"a\\x0ab\\x22\\x5c\\x09\"" (explain.quoted "a\nb\"\\\t") "escapes")
  (row
    "\"0123456789012345678901234567890123456789012345678901234567890123\"...(+6 bytes)"
    (explain.quoted
      "0123456789012345678901234567890123456789012345678901234567890123456789")
    "bounded"))

(define (main) : i64
  (comdat-table)
  (mixed-chain)
  (directives)
  (quoting)
  42)