;; compiler_tlci_native_image_tests.tl - layout, emitter and rejection tests
;; for the native TLCI image builder, kept out of the production module.
(import stdlib.str_cat_runtime as str_cat)
(import tlci_core)
(import stdlib.byte_le)
(import stdlib.string)
(import stdlib.test)
(import compiler_tlci_native_image as native_image)

(define (compiler-tlci-native-test-assembly
  [import-name : (& str)]
  [direct-extern-call : bool]
  [rva32 : bool]
  [windows-target : bool]) : native_image.ResultCompilerTlciNativeAssembly
  (native_image.compiler-tlci-native-assemble
    (&
      (str_cat.str-cat
        ".text\n_entry:\ncall "
        (if direct-extern-call
          (str_cat.str-cat "\"" (string.copy import-name) "\"")
          "_helper")
        "\nmovq \""
        (string.copy import-name)
        "\"(%rip), %rax\n_helper:\nret\n"
        (if windows-target
          ".section .rdata\n"
          ".section .rodata\n")
        "_constant:\n.asciz \"x\"\n"
        ".data\n_pointer:\n"
        (if rva32
          ".rva _constant\n"
          ".quad _constant\n")
        ".bss\n_zero:\n.zero 16\n"))
    windows-target))

(define (compiler-tlci-native-test-layout
  [import-name : (& str)]
  [direct-extern-call : bool]
  [rva32 : bool]
  [windows-target : bool]) : native_image.ResultCompilerTlciNativeLayout
  (let
    [assembly
      (try
        (compiler-tlci-native-test-assembly
          import-name
          direct-extern-call
          rva32
          windows-target))]
    (native_image.compiler-tlci-native-layout-image
      (&mut assembly.image)
      (&mut assembly.values))))

(define (compiler-tlci-native-test-host-import-names-ok?) : bool
  (let
    [question : String "_tl_comptime_host_operand_expr_call_question"]
    [arrow : String "_tl_comptime_host_int__gtstring"]
    (and
      (string.eq
        (native_image.compiler-tlci-native-host-import-name (& question))
        "operand-expr-call?")
      (string.eq
        (native_image.compiler-tlci-native-host-import-name (& arrow))
        "int->string"))))

(define (compiler-tlci-native-test-emitters-ok?) : bool
  (and
    (compiler-tlci-native-test-host-import-names-ok?)
    (match (compiler-tlci-native-test-layout
      "_tl_comptime_host_fuel-check"
      false
      false
      false)
      [(Err _) false]
      [(Ok layout)
        (let
          [fixups : (__tl_dyn-array u8)
            (native_image.compiler-tlci-native-emit-fixups (& layout))]
          (and
            (= (array-length fixups) tlci_core.tlci-section-fixup-record-size)
            (= (tlci_core.tlci-read-u64 fixups 0) 32)
            (match (native_image.compiler-tlci-native-emit-imports (& layout))
              [(Err _) false]
              [(Ok imports)
                (and
                  (=
                    (array-length imports)
                    (+
                      tlci_core.tlci-section-import-header-size
                      (+ tlci_core.tlci-section-import-record-size 10)))
                  (= (tlci_core.tlci-read-u64 imports 0) 1)
                  (=
                    (tlci_core.tlci-read-u64
                      imports
                      tlci_core.tlci-section-import-header-size)
                    40)
                  (string.eq
                    (tlci_core.tlci-bytes->string
                      imports
                      (tlci_core.tlci-read-u64
                        imports
                        (+ tlci_core.tlci-section-import-header-size 8))
                      (tlci_core.tlci-read-u64
                        imports
                        (+ tlci_core.tlci-section-import-header-size 16)))
                    "fuel-check"))])
            (match (compiler-tlci-native-test-layout "host-a" false false false)
              [(Err _) false]
              [(Ok other)
                (match (native_image.compiler-tlci-native-emit-imports
                  (& other))
                  [(Err message)
                    (string.eq
                      message
                      "tlci native image: unknown host import host-a")]
                  [(Ok _) false])])))])))

(define (compiler-tlci-native-test-layout-ok? [windows-target : bool]) : bool
  (match (compiler-tlci-native-test-layout "host-a" false false windows-target)
    [(Ok layout)
      (let
        [entry
          (match (compiler-tlci-native-test-assembly
            "host-a"
            false
            false
            windows-target)
            [(Err _) -1]
            [(Ok assembly)
              (native_image.compiler-tlci-native-entry-offset
                (& assembly)
                (& layout)
                "_entry")])]
        [bytes : (__tl_dyn-array u8) layout.bytes]
        (and
          (= layout.size 2096)
          (= (array-length bytes) 2112)
          (= layout.bss-size 16)
          (= layout.import-count 1)
          (string.eq (array-ref layout.import-names 0) "host-a")
          (= (array-ref layout.import-offsets 0) 40)
          (= layout.fixup-count 1)
          (= (array-ref layout.fixup-offsets 0) 32)
          (= (byte_le.read-u32 (& bytes) 1) 7)
          (= (byte_le.read-u32 (& bytes) 8) 28)
          (= (byte_le.read-u32 (& bytes) 32) 16)
          (= (byte_le.read-u32 (& bytes) 36) 0)
          (= entry 0)))]
    [(Err _) false]))

(define (compiler-tlci-native-test-results-independent?) : bool
  (match (compiler-tlci-native-test-layout "host-a" false false false)
    [(Ok first)
      (match (compiler-tlci-native-test-layout "host-b" false false false)
        [(Ok second)
          (and
            (string.eq (array-ref first.import-names 0) "host-a")
            (string.eq (array-ref second.import-names 0) "host-b"))]
        [(Err _) false])]
    [(Err _) false]))

(define (compiler-tlci-native-test-error?
  [direct-extern-call : bool]
  [rva32 : bool]
  [windows-target : bool]
  [expected : String]) : bool
  (match (compiler-tlci-native-test-layout
    "host-call"
    direct-extern-call
    rva32
    windows-target)
    [(Err message) (string.eq message expected)]
    [(Ok _) false]))

(test
  compiler-tlci-native-layout
  (test.assert-true
    (compiler-tlci-native-test-layout-ok? false)
    "ELF dialect: internal call, GOT import, base fixup, and BSS alignment")
  (test.assert-true
    (compiler-tlci-native-test-layout-ok? true)
    "COFF dialect: internal call, GOT import, base fixup, and BSS alignment")
  (test.assert-true
    (compiler-tlci-native-test-emitters-ok?)
    "fixup and import section emitters, with unknown-import rejection")
  (test.assert-true
    (compiler-tlci-native-test-results-independent?)
    "layout results own their import metadata")
  (test.assert-true
    (compiler-tlci-native-test-error?
      true
      false
      false
      "tlci native image: direct extern call host-call")
    "ELF dialect rejects direct extern calls")
  (test.assert-true
    (compiler-tlci-native-test-error?
      true
      false
      true
      "tlci native image: direct extern call host-call")
    "COFF dialect rejects direct extern calls")
  (test.assert-true
    (compiler-tlci-native-test-error?
      false
      true
      true
      "tlci native image: unsupported relocation")
    "SymbolRva32 is rejected"))