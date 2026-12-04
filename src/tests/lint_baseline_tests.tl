(import stdlib.test)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import stdlib.str_cat_runtime as cat)
(import lint_core)
(import compiler_ast_types as ast)
(import compiler_semantic_lint_facts as facts)
(import lint_baseline_core as base)
(import compiler_ir_types as ir)
(import lint_baseline_identity as identity)

(define (sample [rule : (& str)]) : String
  (base.key
    "src/café.tl"
    "file-v1"
    rule
    "tokens-v1"
    "12/3:a\"b"
    "editable-source"))

(define (run
  [current : (&mut base.Census)]
  [old : (& strings.Vec)]
  [generate : bool]
  [strict : bool]) : base.Outcome
  (match (base.evaluate current old "fixture" generate strict)
    [(Ok result) result]
    [(Err _) (io.panic "evaluate failed")]))

(define (invalid? [bytes : (& str)]) : bool
  (match (base.decode bytes "fixture")
    [(Invalid _) true]
    [_ false]))

(test
  baseline-registry-codec
  (let
    [rules (lint_core.lint-rule-registry)]
    [current (base.new)]
    [empty (strings.new)]
    (for [i (iterator.range 0 rules.len)]
      (base.record!
        (&mut current)
        (sample (& (array-ref rules.slots i).rule-id))
        Warn
        0))
    (let
      [first (run (&mut current) (& empty) true false)]
      [again (run (&mut current) (& empty) true false)]
      (test.assert-owned-string-eq
        (string.copy (& first.artifact))
        again.artifact
        "canonical output for the whole registry")
      (match (base.decode (& first.artifact) "fixture")
        [(Valid rows)
          (let
            [result (run (&mut current) (& rows) false true)]
            (test.assert-i64-eq result.matched rules.len "every rule matches")
            (test.assert-false result.failed "clean check"))]
        [_ (test.assert-true false "round trip")]))))

(test
  baseline-policy-and-stale
  (let
    [current (base.new)]
    [old (strings.new)]
    [id (sample "nested-let")]
    (strings.push-ref! (&mut old) (string.copy (& id)))
    (base.record! (&mut current) (string.copy (& id)) Allow 0)
    (let
      [stale (run (&mut current) (& old) false false)]
      (test.assert-i64-eq stale.stale 1 "allow cannot consume debt")
      (test.assert-false stale.failed "stale report"))
    (test.assert-true
      (run (&mut current) (& old) false true).failed
      "strict stale")
    (base.record! (&mut current) (string.copy (& id)) Deny 0)
    (test.assert-false
      (run (&mut current) (& old) false true).failed
      "matched deny")
    (base.record! (&mut current) (string.copy (& id)) Deny 0)
    (let
      [result (run (&mut current) (& old) false true)]
      (test.assert-i64-eq result.fresh 1 "one new occurrence")
      (test.assert-true result.failed "new deny"))
    (let
      [absolute (base.new)]
      (base.record! (&mut absolute) (string.copy (& id)) Forbid 0)
      (test.assert-true
        (run (&mut absolute) (& old) false false).failed
        "matched forbid")
      (test.assert-true
        (run (&mut absolute) (& old) true false).failed
        "generate forbid"))
    (let
      [uncertain (base.new)]
      (base.record! (&mut uncertain) "" Warn 0)
      (let
        [result (run (&mut uncertain) (& old) false false)]
        (test.assert-i64-eq result.stale 1 "ambiguous cannot consume a row")
        (test.assert-i64-eq result.ambiguous 1 "ambiguous visible")
        (test.assert-false result.failed "new warn"))
      (test.assert-true
        (run (&mut uncertain) (& old) true false).failed
        "cannot generate ambiguous")
      (base.record! (&mut uncertain) "" Deny 0)
      (test.assert-true
        (run (&mut uncertain) (& old) false false).failed
        "ambiguous deny"))))

(test
  baseline-invalid-streams
  (let
    [header (base.header "fixture")]
    [id (sample "nested-let")]
    [line (base.row (& id) 0)]
    (test.assert-true
      (invalid? "{\"version\":2,\"package\":\"fixture\"}\n")
      "version")
    (test.assert-true (invalid? (& (base.header "other"))) "package")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (string.copy (& line))
            (string.copy (& line)))))
      "duplicate occurrence")
    (test.assert-true
      (invalid? (& (cat.str-cat (string.copy (& header)) (base.row (& id) 2))))
      "non-dense occurrence")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (base.row (& (sample "unknown-rule")) 0))))
      "unknown rule")
    (test.assert-true
      (invalid?
        (& (cat.str-cat (string.copy (& header)) (string.copy (& line)) "x")))
      "trailing bytes")
    (test.assert-true
      (invalid? (& (cat.str-cat (string.copy (& header)) "{}\n")))
      "missing fields")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (string.replace (string.copy (& line)) "file-v1" "file-v1\\q"))))
      "escape")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (string.replace
              (string.copy (& line))
              "src/café.tl"
              "../escape.tl"))))
      "escape root")
    (test.assert-false (base.valid-path? "C:\\src\\x.tl") "drive")
    (test.assert-false (base.valid-path? "a/../x.tl") "noncanonical")
    (test.assert-owned-string-eq
      (identity.relative-path
        (&
          (identity.paths
            "."
            "C:\\other\\pkg"
            (ir.CompilerDebugPathRemap "" "")))
        "C:\\other\\pkg\\src\\a.tl")
      "src/a.tl"
      "Windows remap")
    (test.assert-owned-string-eq
      (identity.relative-path
        (& (identity.paths "." "/one/root" (ir.CompilerDebugPathRemap "" "")))
        "/one/rooted/src/a.tl")
      ""
      "component boundary")))

(test
  baseline-strict-records
  (let
    [header (base.header "fixture")]
    [id (sample "nested-let")]
    [line (base.row (& id) 0)]
    [bad
      (byte_buf.to-string
        (byte_buf.from-array (__tl_make-array (cast 255 : u8))))]
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (string.replace (string.copy (& line)) "src/café.tl" bad))))
      "invalid UTF-8")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (string.replace
              (string.copy (& line))
              "\"occurrence\":0"
              "\"occurrence\":-1"))))
      "negative occurrence")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (string.replace
              (string.copy (& line))
              "\"path\":"
              "\"extra\":0,\"path\":"))))
      "unknown field")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (string.replace
              (string.copy (& line))
              "\"path\":"
              "\"path\":\"dup\",\"path\":"))))
      "duplicate field")
    (test.assert-true
      (invalid?
        (&
          (cat.str-cat
            (string.copy (& header))
            (base.row (& id) 0)
            (base.row (& (sample "dead-code")) 0))))
      "noncanonical order")
    (test.assert-false
      (base.valid-owner? "decl-v1/6:define8:/outside")
      "absolute owner leakage")
    (test.assert-false
      (base.valid-owner? "semantic-v1/file-v1")
      "unframed owner")))

(define (source-id [src : (& str)] [line : i32] [col : i32]) : String
  (match (identity.index-source "lib.tl" src)
    [(Ok indexed)
      (identity.source-key
        (& indexed)
        "no-effect"
        (ast.AstSourceSpan line col line col)
        "editable-source"
        "")]
    [(Invalid) ""]))

(test
  baseline-source-mutations
  (let
    [synthetic : facts.CompilerSemanticFactProvenance Synthetic]
    [unknown : facts.CompilerSemanticFactProvenance Unknown]
    [id (source-id "(define (f) : i64\n (let [x 1]\n  x 0))" 3 3)]
    (test.assert-false (string.eq (& id) "") "physical token anchor")
    (test.assert-owned-string-eq
      (string.copy (& id))
      (source-id
        "; extra\n(define (f) : i64\n (let [_unrelated 4] [x 1]\n  x 0))"
        4
        3)
      "earlier local insertion and line motion")
    (test.assert-false
      (string.eq
        (& id)
        (source-id "(define (g) : i64\n (let [x 1]\n  x 0))" 3 3))
      "renamed owner")
    (test.assert-owned-string-eq
      (source-id "(define (g) : i64 0)" 0 0)
      ""
      "missing span")
    (test.assert-owned-string-eq
      (identity.provenance (& synthetic))
      ""
      "synthetic origin unmatchable")
    (test.assert-owned-string-eq
      (identity.provenance (& unknown))
      ""
      "unreliable origin unmatchable")))

(test
  baseline-admission-limits
  (let
    [current (base.new)]
    [old (strings.new)]
    (set! current.bytes base.max-bytes)
    (base.record! (&mut current) (sample "nested-let") Warn 0)
    (test.assert-true current.overflow "refuse before allocating another key")
    (test.assert-i64-eq current.rows.len 0 "limit does not grow the row set")
    (test.assert-true
      (match (base.evaluate (&mut current) (& old) "fixture" true false)
        [(Err _) true]
        [_ false])
      "limit failure is explicit")))

(test
  baseline-occurrences-follow-source-order
  (let
    [current (base.new)]
    [old (strings.new)]
    [id (sample "nested-let")]
    (strings.push-ref! (&mut old) (string.copy (& id)))
    (base.record! (&mut current) (string.copy (& id)) Warn 100)
    (base.record! (&mut current) (string.copy (& id)) Deny 50)
    (let
      [result (run (&mut current) (& old) false false)]
      (test.assert-false
        result.failed
        "earlier deny matched even when discovered later")
      (test.assert-i64-eq result.fresh 1 "later warning stays visible"))))