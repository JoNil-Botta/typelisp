;; compiler_ffi_abi_tests.tl - Inline tests for the canonical C ABI records:
;; C identifier rules, table canonicalization and the versioned codec.
(import stdlib.io)
(import stdlib.test)
(import stdlib.string)
(import compiler_abi)
(import compiler_diagnostic as cdiag)
(import compiler_ffi_abi as abi)

(define (ffi-abi-test-eq
  [actual : String]
  [expected : String]
  [message : String]) : unit
  (test.assert-string-eq (& actual) (& expected) message))

(test
  ffi-abi-c-identifier-rules
  (ffi-abi-test-eq
    (abi.ffi-abi-c-identifier-problem "geo_open2")
    ""
    "plain name")
  (ffi-abi-test-eq
    (abi.ffi-abi-c-identifier-problem "")
    "is not a C identifier ([A-Za-z_][A-Za-z0-9_]*)"
    "empty")
  (ffi-abi-test-eq
    (abi.ffi-abi-c-identifier-problem "9lives")
    "is not a C identifier ([A-Za-z_][A-Za-z0-9_]*)"
    "leading digit")
  (ffi-abi-test-eq
    (abi.ffi-abi-c-identifier-problem "a$b")
    "is not a C identifier ([A-Za-z_][A-Za-z0-9_]*)"
    "dollar")
  (ffi-abi-test-eq
    (abi.ffi-abi-c-identifier-problem "_x")
    "starts with '_', which C reserves"
    "leading underscore")
  (ffi-abi-test-eq
    (abi.ffi-abi-c-identifier-problem "a__b")
    "contains '__', which C reserves"
    "double underscore")
  (test.assert-true
    (string.contains
      (& (abi.ffi-abi-c-identifier-problem "static_assert"))
      "keyword")
    "C keyword")
  (test.assert-true
    (string.contains
      (& (abi.ffi-abi-c-identifier-problem "namespace"))
      "keyword")
    "C++ keyword")
  (test.assert-true
    (string.contains (& (abi.ffi-abi-c-identifier-problem "uint8_t")) "keyword")
    "standard include name")
  (ffi-abi-test-eq
    (abi.ffi-abi-c-identifier-problem "uint8_tx")
    ""
    "prefix of a reserved word")
  (ffi-abi-test-eq
    (abi.ffi-abi-c-spelling "is-live-now")
    "is_live_now"
    "kebab mapping"))

(test
  ffi-abi-link-identity-per-target
  (ffi-abi-test-eq
    (abi.ffi-abi-link-identity
      compiler_abi.CompilerRegTargetAbi.Linux
      "geo_open")
    "geo_open"
    "System V shares the C entry")
  (ffi-abi-test-eq
    (abi.ffi-abi-link-identity
      compiler_abi.CompilerRegTargetAbi.Windows
      "geo_open")
    "geo_open$typelisp"
    "Win64 has a distinct internal body"))

;; Z contains A by value, so it must follow A although its name sorts first.
(define (ffi-abi-test-table-text) : String
  "typelisp-ffi-abi 1
target linux-x86_64
module order
opaque Zeta
opaque Alpha
struct Z 16 8
field a 0 0 struct A
field p 8 0 ptr struct Z
end
struct A 8 8
field n 0 0 u64
end
export zz zz
at 3 1 3 9 order.tl
ret void
param mutptr opaque Zeta
end
export aa aa
at 1 1 1 9 order.tl
ret ptr ptr void
end
")

(define (ffi-abi-test-canonical-text) : String
  "typelisp-ffi-abi 1
target linux-x86_64
module order
opaque Alpha
opaque Zeta
struct A 8 8
field n 0 0 u64
end
struct Z 16 8
field a 0 0 struct A
field p 8 0 ptr struct Z
end
export aa aa
at 1 1 1 9 order.tl
ret ptr ptr void
end
export zz zz
at 3 1 3 9 order.tl
ret void
param mutptr opaque Zeta
end
")

(test
  ffi-abi-finish-puts-the-table-in-canonical-order
  (match (abi.ffi-abi-table-parse (& (ffi-abi-test-table-text)))
    [(Err message) (io.panic message)]
    [(Ok table)
      (ffi-abi-test-eq
        (abi.ffi-abi-table-serialize (& table))
        (ffi-abi-test-table-text)
        "parse keeps the order it read")
      (match (abi.ffi-abi-table-finish table)
        [(Err _) (io.panic "finish rejected a valid table")]
        [(Ok canonical)
          (ffi-abi-test-eq
            (abi.ffi-abi-table-serialize (& canonical))
            (ffi-abi-test-canonical-text)
            "canonical order")
          (match (abi.ffi-abi-table-finish canonical)
            [(Err _) (io.panic "finish rejected a canonical table")]
            [(Ok again)
              (ffi-abi-test-eq
                (abi.ffi-abi-table-serialize (& again))
                (ffi-abi-test-canonical-text)
                "finish is idempotent")])])]))

(test
  ffi-abi-finish-rejects-duplicate-and-colliding-names
  (match (abi.ffi-abi-table-parse
    "typelisp-ffi-abi 1
target windows-x86_64
module dup
opaque Db
export f f$typelisp
at 1 1 1 2 dup.tl
ret void
end
export f f$typelisp
at 2 1 2 2 dup.tl
ret void
end
export Db Db$typelisp
at 3 1 3 2 dup.tl
ret void
end
")
    [(Err message) (io.panic message)]
    [(Ok table)
      (match (abi.ffi-abi-table-finish table)
        [(Ok _) (io.panic "duplicate names accepted")]
        [(Err diagnostics)
          (test.assert-i64-eq
            (cdiag.compiler-diagnostic-list-count diagnostics)
            2
            "two rejected exports")
          (ffi-abi-test-eq
            (cdiag.compiler-diagnostic-message
              (& (cdiag.compiler-diagnostic-list-get diagnostics 0)))
            "C export: public name `f` is exported more than once"
            "duplicate")
          (test.assert-i64-eq
            (cdiag.compiler-diagnostic-line
              (& (cdiag.compiler-diagnostic-list-get diagnostics 0)))
            2
            "duplicate span")
          (ffi-abi-test-eq
            (cdiag.compiler-diagnostic-message
              (& (cdiag.compiler-diagnostic-list-get diagnostics 1)))
            "C export: public name `Db` collides with an exported C type name"
            "type collision")])]))

(define (ffi-abi-test-parse-error [text : (& str)]) : String
  (match (abi.ffi-abi-table-parse text)
    [(Ok _) "accepted"]
    [(Err message) message]))

(test
  ffi-abi-parse-fails-closed
  (ffi-abi-test-eq
    (ffi-abi-test-parse-error
      "typelisp-ffi-abi 2\ntarget linux-x86_64\nmodule m\n")
    "ffi-abi: line 1: unsupported schema version"
    "future schema")
  (ffi-abi-test-eq
    (ffi-abi-test-parse-error "other 1\n")
    "ffi-abi: line 1: not a typelisp-ffi-abi table"
    "foreign tag")
  (ffi-abi-test-eq
    (ffi-abi-test-parse-error "typelisp-ffi-abi 1\ntarget arm64\nmodule m\n")
    "ffi-abi: line 2: bad target line"
    "unknown target")
  (ffi-abi-test-eq
    (ffi-abi-test-parse-error
      "typelisp-ffi-abi 1\ntarget linux-x86_64\nmodule m\ncallback cb\n")
    "ffi-abi: line 4: unknown record `callback`"
    "unknown record")
  (ffi-abi-test-eq
    (ffi-abi-test-parse-error
      "typelisp-ffi-abi 1\ntarget linux-x86_64\nmodule m\nexport f f\nat 1 1 1 1 m.tl\nret String\nend\n")
    "ffi-abi: line 6: unknown type token `String`"
    "unknown type")
  (ffi-abi-test-eq
    (ffi-abi-test-parse-error
      "typelisp-ffi-abi 1\ntarget linux-x86_64\nmodule m\nstruct S 4 4\nfield x 0 0 i32\n")
    "ffi-abi: line 6: bad struct block"
    "unterminated struct"))