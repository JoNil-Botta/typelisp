;; compiler_ffi_abi_tests.tl - Inline tests for the canonical C ABI records:
;; C identifier rules, table canonicalization and serialization.
(import stdlib.io)
(import stdlib.test)
(import stdlib.string)
(import stdlib.vector)
(import compiler_abi)
(import compiler_diagnostic as cdiag)
(import compiler_ffi_abi as abi)
(import (vector.vector String) as test_svec)
(import (vector.vector abi.FfiAbiField core) as test_field_vec)
(import (vector.vector abi.FfiAbiType core) as test_type_vec)
(import (vector.vector abi.FfiAbiStruct core) as test_struct_vec)
(import (vector.vector abi.FfiAbiExport core) as test_export_vec)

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
(define (ffi-abi-test-field
  [name : String]
  [ty : abi.FfiAbiType]
  [offset : i64]) : abi.FfiAbiField
  (abi.FfiAbiField name ty offset 0))

(define (ffi-abi-test-export
  [name : String]
  [link : String]
  [line : i64]
  [path : String]
  [ret : abi.FfiAbiType]
  [params : test_type_vec.Vec]) : abi.FfiAbiExport
  (abi.FfiAbiExport name link ret params path (abi.FfiAbiSpan line 1 line 9)))

(define (ffi-abi-test-order-table) : abi.FfiAbiTable
  (let
    [opaques : test_svec.Vec (test_svec.new)]
    [z-fields : test_field_vec.Vec (test_field_vec.new)]
    [a-fields : test_field_vec.Vec (test_field_vec.new)]
    [structs : test_struct_vec.Vec (test_struct_vec.new)]
    [zz-params : test_type_vec.Vec (test_type_vec.new)]
    [exports : test_export_vec.Vec (test_export_vec.new)]
    (test_svec.push-ref! (&mut opaques) "Zeta")
    (test_svec.push-ref! (&mut opaques) "Alpha")
    (test_field_vec.push-ref!
      (&mut z-fields)
      (ffi-abi-test-field "a" (abi.FfiAbiType.Struct "A") 0))
    (test_field_vec.push-ref!
      (&mut z-fields)
      (ffi-abi-test-field
        "p"
        (abi.FfiAbiType.Ptr false (box (abi.FfiAbiType.Struct "Z")))
        8))
    (test_field_vec.push-ref!
      (&mut a-fields)
      (ffi-abi-test-field "n" (abi.FfiAbiType.Int 64 false) 0))
    (test_struct_vec.push-ref!
      (&mut structs)
      (abi.FfiAbiStruct "Z" 16 8 z-fields))
    (test_struct_vec.push-ref!
      (&mut structs)
      (abi.FfiAbiStruct "A" 8 8 a-fields))
    (test_type_vec.push-ref!
      (&mut zz-params)
      (abi.FfiAbiType.Ptr true (box (abi.FfiAbiType.Opaque "Zeta"))))
    (test_export_vec.push-ref!
      (&mut exports)
      (ffi-abi-test-export
        "zz"
        "zz"
        3
        "order.tl"
        (abi.FfiAbiType.Void)
        zz-params))
    (test_export_vec.push-ref!
      (&mut exports)
      (ffi-abi-test-export
        "aa"
        "aa"
        1
        "order.tl"
        (abi.FfiAbiType.Ptr
          false
          (box (abi.FfiAbiType.Ptr false (box (abi.FfiAbiType.Void)))))
        (test_type_vec.new)))
    (abi.FfiAbiTable
      abi.ffi-abi-schema-version
      compiler_abi.CompilerRegTargetAbi.Linux
      "order"
      opaques
      structs
      exports)))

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
  (let
    [table : abi.FfiAbiTable (ffi-abi-test-order-table)]
    (ffi-abi-test-eq
      (abi.ffi-abi-table-serialize (& table))
      (ffi-abi-test-table-text)
      "serialize keeps the order it is given")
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
              "finish is idempotent")])])))

(define (ffi-abi-test-dup-table) : abi.FfiAbiTable
  (let
    [opaques : test_svec.Vec (test_svec.new)]
    [exports : test_export_vec.Vec (test_export_vec.new)]
    (test_svec.push-ref! (&mut opaques) "Db")
    (test_export_vec.push-ref!
      (&mut exports)
      (ffi-abi-test-export
        "f"
        "f$typelisp"
        1
        "dup.tl"
        (abi.FfiAbiType.Void)
        (test_type_vec.new)))
    (test_export_vec.push-ref!
      (&mut exports)
      (ffi-abi-test-export
        "f"
        "f$typelisp"
        2
        "dup.tl"
        (abi.FfiAbiType.Void)
        (test_type_vec.new)))
    (test_export_vec.push-ref!
      (&mut exports)
      (ffi-abi-test-export
        "Db"
        "Db$typelisp"
        3
        "dup.tl"
        (abi.FfiAbiType.Void)
        (test_type_vec.new)))
    (abi.FfiAbiTable
      abi.ffi-abi-schema-version
      compiler_abi.CompilerRegTargetAbi.Windows
      "dup"
      opaques
      (test_struct_vec.new)
      exports)))

(test
  ffi-abi-finish-rejects-duplicate-and-colliding-names
  (match (abi.ffi-abi-table-finish (ffi-abi-test-dup-table))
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
        "type collision")]))