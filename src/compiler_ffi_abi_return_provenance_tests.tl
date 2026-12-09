;; compiler_ffi_abi_return_provenance_tests.tl - Inline tests for the canonical
;; return-provenance summary codec (#7690). The analysis itself is exercised
;; through `typelisp header` in header_cli_core_tests.tl and
;; tests/cli/ffi-return-provenance.cases.
(import stdlib.test)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_ffi_abi_return_provenance as provenance)

(define (provenance-test-round-trip
  [summary : provenance.FfiAbiReturnProvenance]
  [expected : String]) : unit
  (let
    [encoded : String (provenance.ffi-abi-return-provenance-encode (& summary))]
    (test.assert-string-eq (& encoded) (& expected) "canonical encoding")
    (match (provenance.ffi-abi-return-provenance-decode (& encoded))
      [(Ok decoded)
        (test.assert-string-eq
          (& (provenance.ffi-abi-return-provenance-encode (& decoded)))
          (& expected)
          "byte-identical round trip")]
      [(Err message) (test.assert-true false message)])))

(define (provenance-test-rejects [text : String] [expected : String]) : unit
  (match (provenance.ffi-abi-return-provenance-decode (& text))
    [(Ok _)
      (test.assert-true
        false
        (str_cat.str-cat "decoded malformed summary: " text))]
    [(Err message)
      (test.assert-string-eq
        (& message)
        (& (str_cat.str-cat "return provenance: " expected))
        text)]))

(define (provenance-test-text
  [schema : String]
  [origin : String]
  [param : String]
  [nullable : String]) : String
  (str_cat.str-cat
    schema
    "\nroot geo.keep\norigin "
    origin
    "\nparam "
    param
    "\nnullable "
    nullable
    "\n"))

(test
  return-provenance-codec-round-trips
  (provenance-test-round-trip
    (provenance.FfiAbiReturnProvenance
      "geo.keep"
      provenance.ffi-prov-caller
      1
      true)
    "typelisp-ffi-return-provenance 1\nroot geo.keep\norigin caller\nparam 1\nnullable 1\n")
  (provenance-test-round-trip
    (provenance.FfiAbiReturnProvenance
      "geo.name"
      provenance.ffi-prov-static
      -1
      false)
    "typelisp-ffi-return-provenance 1\nroot geo.name\norigin static\nparam -1\nnullable 0\n")
  (provenance-test-round-trip
    (provenance.FfiAbiReturnProvenance
      "geo.leak"
      provenance.ffi-prov-stack
      -1
      false)
    "typelisp-ffi-return-provenance 1\nroot geo.leak\norigin stack\nparam -1\nnullable 0\n"))

(test
  return-provenance-codec-rejects-malformed-summaries
  (provenance-test-rejects
    (provenance-test-text "typelisp-ffi-return-provenance 2" "caller" "0" "0")
    "unknown or missing schema")
  (provenance-test-rejects
    (provenance-test-text "typelisp-ffi-return-provenance 1" "heap" "-1" "0")
    "unknown origin category")
  (provenance-test-rejects
    (provenance-test-text "typelisp-ffi-return-provenance 1" "caller" "-1" "0")
    "invalid parameter ordinal")
  (provenance-test-rejects
    (provenance-test-text "typelisp-ffi-return-provenance 1" "static" "0" "0")
    "invalid parameter ordinal")
  (provenance-test-rejects
    (provenance-test-text "typelisp-ffi-return-provenance 1" "caller" "01" "0")
    "invalid parameter ordinal")
  (provenance-test-rejects
    (provenance-test-text "typelisp-ffi-return-provenance 1" "stack" "-1" "1")
    "contradictory nullable join")
  (provenance-test-rejects
    (provenance-test-text "typelisp-ffi-return-provenance 1" "caller" "0" "yes")
    "malformed nullability")
  (provenance-test-rejects
    "typelisp-ffi-return-provenance 1\nroot geo.keep\norigin caller\nparam 0\n"
    "malformed nullability")
  (provenance-test-rejects
    "typelisp-ffi-return-provenance 1\nroot geo.keep\nroot geo.keep\norigin caller\nparam 0\nnullable 0\n"
    "unknown origin category")
  (provenance-test-rejects
    (str_cat.str-cat
      (provenance-test-text "typelisp-ffi-return-provenance 1" "caller" "0" "0")
      "cwd /tmp\n")
    "truncated, duplicated or trailing data")
  (provenance-test-rejects
    "typelisp-ffi-return-provenance 1\nroot \norigin caller\nparam 0\nnullable 0\n"
    "missing or malformed root"))