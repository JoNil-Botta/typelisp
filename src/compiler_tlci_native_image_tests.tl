;; compiler_tlci_native_image_tests.tl - layout, emitter and rejection tests
;; for the native TLCI image builder, kept out of the production module.
(import stdlib.str_cat_runtime as str_cat)
(import tlci_core)
(import stdlib.byte_le)
(import stdlib.string)
(import stdlib.test)
(import stdlib.text_buf)
(import stdlib.io)
(import compiler_tlci_native_image as native_image)
(import compiler_x64_mir_object as mir_obj)

(define (compiler-tlci-native-test-assembly
  [import-name : (& str)]
  [direct-extern-call : bool]
  [rva32 : bool]
  [windows-target : bool]) : native_image.ResultCompilerTlciNativeAssembly
  (native_image.compiler-tlci-native-assemble
    (&
      (mir_obj.mir-object-unit-from-legacy-text
        windows-target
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
          ".bss\n_zero:\n.zero 16\n")))))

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

(define (compiler-tlci-native-test-common!
  [windows-target : bool]
  [mixed : bool]) : unit
  (let
    [source
      (str_cat.str-cat
        ".text\n_entry:\nmovq cell(%rip), %rax\nmovq other(%rip), %rdx\nret\n"
        ".data\n.quad cell+8\n"
        (if mixed
          ".quad ordinary\n.bss\nordinary:\n.zero 9\n.local local\n.comm local,5,4\n"
          ".quad cell\n")
        ".globl cell\n"
        (if windows-target
          ".comm cell,24,4\n.comm other,3,3\n"
          ".comm cell,24,16\n.comm other,3,8\n"))]
    (match (native_image.compiler-tlci-native-assemble
      (& (mir_obj.mir-object-unit-from-legacy-text windows-target source)))
      [(Err message) (test.assert-true false message)]
      [(Ok assembly)
        (match (native_image.compiler-tlci-native-layout-image
          (&mut assembly.image)
          (&mut assembly.values))
          [(Err message) (test.assert-true false message)]
          [(Ok layout)
            (let
              [cell
                (+
                  layout.size
                  (if mixed
                    32
                    0))]
              [other (+ cell 24)]
              [other-size : i64
                (if windows-target
                  8
                  3)]
              (test.assert-i64-eq layout.size 2080 "BSS follows callback slots")
              (test.assert-i64-eq
                (+ layout.size layout.bss-size)
                (+ other other-size)
                "BSS covers aligned commons and COFF rounds up small extents")
              (test.assert-i64-eq
                (+ 7 (byte_le.read-u32 (& layout.bytes) 3))
                cell
                "first RIP load addresses the 16-byte-aligned common")
              (test.assert-i64-eq
                (+ 14 (byte_le.read-u32 (& layout.bytes) 10))
                other
                "second RIP load addresses the next common")
              (test.assert-i64-eq layout.import-count 0 "commons are internal")
              (test.assert-i64-eq
                layout.fixup-count
                2
                "both pointers need rebasing")
              (test.assert-i64-eq
                (array-ref layout.fixup-offsets 0)
                16
                "common pointer fixup slot")
              (test.assert-i64-eq
                (array-ref layout.fixup-offsets 1)
                24
                "second pointer fixup slot")
              (test.assert-i64-eq
                (byte_le.read-u32 (& layout.bytes) 16)
                (+ cell 8)
                "common pointer includes its addend")
              (test.assert-i64-eq
                (byte_le.read-u32 (& layout.bytes) 24)
                (if mixed
                  layout.size
                  cell)
                "ordinary BSS retains its position")
              (test.assert-i64-eq
                (native_image.compiler-tlci-native-entry-offset
                  (& assembly)
                  (& layout)
                  "cell")
                -1
                "a common is not a text entry"))])])))

(test
  compiler-tlci-native-common
  (compiler-tlci-native-test-common! false false)
  (compiler-tlci-native-test-common! true false)
  (compiler-tlci-native-test-common! false true)
  (compiler-tlci-native-test-common! true true))

;; The residual entry calls a typed function. Only the function references
;; the optional pointer, which in turn names a common with an addend.
(define (native-mixed-object! [coff : bool]) : unit
  (let
    [sink (mir_obj.mir-data-sink-new coff (not coff))]
    [b (mir_obj.mir-fn-builder-new)]
    [slot (mir_obj.mir-fn-builder-intern-sym! (&mut b) "slot")]
    [root (mir_obj.mir-data-sink-begin-unit sink)]
    (mir_obj.mir-data-sink-push-global! sink "cell")
    (mir_obj.mir-data-sink-push-common! sink "cell" 16 8)
    (mir_obj.mir-data-sink-end-unit!
      sink
      (& (mir_obj.MirSectionSpec.NoSection))
      0
      root)
    (let
      [start (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-label! sink "slot")
      (mir_obj.mir-data-sink-push-word-symbol! sink "cell" 8 8)
      (mir_obj.mir-data-sink-end-unit!
        sink
        (& (mir_obj.MirSectionSpec.Rodata))
        1
        start))
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-lea-sym
      8
      0
      0
      0
      0
      0
      0
      slot)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-ret
      0
      0
      0
      0
      0
      0
      0
      0)
    (mir_obj.mir-fn-builder-commit! sink "helper" false false 1 (& b))
    (let
      [obj
        (mir_obj.mir-data-sink-finish
          sink
          (text_buf.append (text_buf.empty) ".text\nentry:\ncall helper\nret\n"))]
      [assembly
        (match (native_image.compiler-tlci-native-assemble (& obj))
          [(Err message) (io.panic message)]
          [(Ok result) result])]
      [layout
        (match (native_image.compiler-tlci-native-layout-image
          (&mut assembly.image)
          (&mut assembly.values))
          [(Err message) (io.panic message)]
          [(Ok result) result])]
      [helper
        (native_image.compiler-tlci-native-entry-offset
          (& assembly)
          (& layout)
          "helper")]
      (test.assert-i64-eq
        (+ 5 (byte_le.read-u32 (& layout.bytes) 1))
        helper
        "call to MIR")
      (test.assert-i64-eq
        layout.import-count
        0
        "all references resolve locally")
      (test.assert-i64-eq layout.bss-size 16 "typed common")
      (test.assert-i64-eq layout.fixup-count 1 "typed pointer survives pruning")
      (let
        [at (array-ref layout.fixup-offsets 0)]
        (test.assert-i64-eq
          (+ helper 7 (byte_le.read-u32 (& layout.bytes) (+ helper 3)))
          at
          "MIR addresses the fixup slot")
        (test.assert-i64-eq
          (byte_le.read-u64 (& layout.bytes) at)
          (+ layout.size 8)
          "the pointer targets the second word of BSS")))))

(test
  compiler-tlci-native-mixed-object
  (native-mixed-object! false)
  (native-mixed-object! true))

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