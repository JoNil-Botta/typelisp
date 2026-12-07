(import compiler_backend as backend)
(import compiler_backend_scalar as scalar)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_backend_state as state)
(import compiler_backend_source_tests as source_tests)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as builtins)
(import compiler_intern as intern)
(import compiler_lower as lower)
(import compiler_profile_state as profile)
(import compiler_linux_asm_reader as reader)
(import compiler_linux_asm_symbols as sym)
(import compiler_linux_asm_layout as asm)
(import compiler_object_layout as layout)
(import compiler_object_elf as elf)
(import stdlib.byte_buf_core as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(define (coff-section [obj : (& str)] [name : (& str)]) : i64
  (for [i (iterator.range 0 (layout.compiler-object-layout-u16-at obj 2))]
    (let
      [at (+ 20 (* i 40))]
      (when (string.is-string-prefix-at obj name at) (return at))))
  -1)

(define (elf-section [obj : (& str)] [name : (& str)]) : i64
  (let
    [names
      (elf.compiler-object-elf-section-field
        obj
        (layout.compiler-object-layout-u16-at obj 62)
        24)]
    [name-len (string.string-length name)]
    (for [i (iterator.range 1 (layout.compiler-object-layout-u16-at obj 60))]
      (let
        [at (+ names (elf.compiler-object-elf-section-field obj i 0))]
        (when
          (and
            (string.is-string-prefix-at obj name at)
            (= (layout.compiler-object-layout-u8-at obj (+ at name-len)) 0))
          (return i)))))
  -1)

(define (coff-symbol-name-matches?
  [obj : (& str)]
  [symbol : i64]
  [strtab : i64]
  [name : (& str)]) : bool
  (let
    [n (string.string-length name)]
    [short? (!= (layout.compiler-object-layout-u32-at obj symbol) 0)]
    [at
      (if short?
        symbol
        (+ strtab (layout.compiler-object-layout-u32-at obj (+ symbol 4))))]
    (and
      (or (not short?) (<= n 8))
      (string.is-string-prefix-at obj name at)
      (or
        (and short? (= n 8))
        (= (layout.compiler-object-layout-u8-at obj (+ at n)) 0)))))

(define (common-symbol-size
  [obj : (& str)]
  [name : (& str)]
  [target : state.CompilerBackendTarget]) : i64
  (match target
    [(Linux)
      (let
        [table (elf-section obj ".symtab")]
        [strings (elf-section obj ".strtab")]
        (when (or (< table 0) (< strings 0)) (return -1))
        (let
          [start (elf.compiler-object-elf-section-field obj table 24)]
          [size (elf.compiler-object-elf-section-field obj table 32)]
          [strtab (elf.compiler-object-elf-section-field obj strings 24)]
          (for [i
            (iterator.range 0 (/ size elf.compiler-object-elf-symbol-size))]
            (let
              [row (+ start (* i elf.compiler-object-elf-symbol-size))]
              [at (+ strtab (layout.compiler-object-layout-u32-at obj row))]
              (when
                (and
                  (=
                    (layout.compiler-object-layout-u16-at obj (+ row 6))
                    0xfff2)
                  (string.is-string-prefix-at obj name at)
                  (=
                    (layout.compiler-object-layout-u8-at
                      obj
                      (+ at (string.string-length name)))
                    0))
                (return
                  (bit-or
                    (layout.compiler-object-layout-u32-at obj (+ row 16))
                    (shl
                      (layout.compiler-object-layout-u32-at obj (+ row 20))
                      32))))))))]
    [(Windows)
      (let
        [symbols (layout.compiler-object-layout-u32-at obj 8)]
        [count (layout.compiler-object-layout-u32-at obj 12)]
        [strtab (+ symbols (* 18 count))]
        [i : i64 0]
        (while (< i count)
          (let
            [row (+ symbols (* 18 i))]
            (when
              (and
                (= (layout.compiler-object-layout-u16-at obj (+ row 12)) 0)
                (= (layout.compiler-object-layout-u8-at obj (+ row 16)) 2)
                (coff-symbol-name-matches? obj row strtab name))
              (return (layout.compiler-object-layout-u32-at obj (+ row 8))))
            (+= i (+ 1 (layout.compiler-object-layout-u8-at obj (+ row 17)))))))])
  -1)

(define (coff-text-relocation-to? [obj : (& str)] [name : (& str)]) : bool
  (let
    [symbols (layout.compiler-object-layout-u32-at obj 8)]
    [strtab (+ symbols (* 18 (layout.compiler-object-layout-u32-at obj 12)))]
    (for [section
      (iterator.range 0 (layout.compiler-object-layout-u16-at obj 2))]
      (let
        [header (+ 20 (* section 40))]
        ;; COMDAT code can give the object multiple .text sections.
        (when
          (string.is-string-prefix-at obj ".text" header)
          (let
            [relocs (layout.compiler-object-layout-u32-at obj (+ header 24))]
            (for [i
              (iterator.range
                0
                (layout.compiler-object-layout-u16-at obj (+ header 32)))]
              (let
                [row (+ relocs (* i 10))]
                [symbol
                  (+
                    symbols
                    (* 18 (layout.compiler-object-layout-u32-at obj (+ row 4))))]
                (when
                  (and
                    (= (layout.compiler-object-layout-u16-at obj (+ row 8)) 4)
                    (=
                      (layout.compiler-object-layout-u16-at obj (+ symbol 12))
                      0)
                    (coff-symbol-name-matches? obj symbol strtab name))
                  (return true)))))))))
  false)

(define (bytes-from-hex [hex : (& str)]) : String
  (let
    [out (buf.byte-buf-builder-new)]
    (layout.compiler-object-layout-push-hex! (&mut out) hex)
    (buf.byte-buf-builder-finish-string (& out))))

(define (assembled-text [text : (& str)] [target : state.CompilerBackendTarget]) : String
  (match (source_tests.assemble-for-target text target)
    [(Err message) (io.panic message)]
    [(Ok obj)
      (match target
        [(Linux)
          (let
            [section (elf-section (& obj) ".text")]
            (if (< section 0)
              ""
              (string.substring
                (& obj)
                (elf.compiler-object-elf-section-field (& obj) section 24)
                (elf.compiler-object-elf-section-field (& obj) section 32))))]
        [(Windows)
          (let
            [header (coff-section (& obj) ".text")]
            (if (< header 0)
              ""
              (string.substring
                (& obj)
                (layout.compiler-object-layout-u32-at (& obj) (+ header 20))
                (layout.compiler-object-layout-u32-at (& obj) (+ header 16)))))])]))

(define (startup-text
  [target : state.CompilerBackendTarget]
  [emit-entry : bool]
  [crt-entry : bool]
  [bridges : bool]) : String
  (let
    [src
      (if bridges
        "(extern (image) : i64 (:symbol \"tl_tlci_call_image_entry\"))
(extern (macro-entry) : i64 (:symbol \"tl_tlci_call_macro_entry\"))
(define (main) : i64 (+ (image) (macro-entry)))"
        "(define (main) : i64 42)")]
    (match (backend.compiler-backend-lower-source-for-target src target)
      [(Err _) (io.panic "startup fixture failed to lower")]
      [(Ok program spans owner)
        (let
          [backend-state
            (state.compiler-backend-state-new
              (intern.intern-compat-state-capture-active))]
          [result
            (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
              backend-state
              (ast.ast-node-pool-context-capture-active)
              program
              target
              (Scalar)
              spans
              emit-entry
              crt-entry
              (profile.compiler-profile-state-new))]
          (backend.compiler-backend-state-release-final-arenas! backend-state)
          (lower.compiler-lower-arena-state-release!
            (lower.compiler-lower-state-arenas owner))
          (match result
            [(Ok text) text]
            [(Err _) (io.panic "startup fixture failed to emit")]))])))

(define (runtime-resource-ok? [obj : (& str)]) : bool
  (let
    [header (coff-section obj ".rsrc")]
    (when (< header 0) (return false))
    (let
      [data (layout.compiler-object-layout-u32-at obj (+ header 20))]
      [reloc (layout.compiler-object-layout-u32-at obj (+ header 24))]
      [symbol-table (layout.compiler-object-layout-u32-at obj 8)]
      [symbol
        (+
          symbol-table
          (* 18 (layout.compiler-object-layout-u32-at obj (+ reloc 4))))]
      (and
        (= (layout.compiler-object-layout-u32-at obj (+ header 16)) 464)
        (= (layout.compiler-object-layout-u16-at obj (+ header 32)) 1)
        (= (layout.compiler-object-layout-u32-at obj (+ header 36)) 0x40300040)
        (= (layout.compiler-object-layout-u32-at obj reloc) 72)
        (= (layout.compiler-object-layout-u16-at obj (+ reloc 8)) 3)
        (=
          (layout.compiler-object-layout-u16-at obj (+ symbol 12))
          (+ 1 (/ (- header 20) 40)))
        (=
          (+
            (layout.compiler-object-layout-u32-at obj (+ symbol 8))
            (layout.compiler-object-layout-u32-at obj (+ data 72)))
          88)
        (= (layout.compiler-object-layout-u32-at obj (+ data 76)) 376)
        (= (layout.compiler-object-layout-u32-at obj (+ data 80)) 0)
        (= (layout.compiler-object-layout-u32-at obj (+ data 84)) 0)
        (string.is-string-prefix-at obj "<?xml" (+ data 88))
        (string.contains obj "UTF-8</activeCodePage>")))))

(define (coff-relocated-offset
  [obj : (& str)]
  [header : i64]
  [field : i64]
  [relocation : i64]
  [target : i64]) : i64
  (let
    [symbols (layout.compiler-object-layout-u32-at obj 8)]
    [symbol
      (+
        symbols
        (* 18 (layout.compiler-object-layout-u32-at obj (+ relocation 4))))]
    (if (and
      (= (layout.compiler-object-layout-u32-at obj relocation) field)
      (= (layout.compiler-object-layout-u16-at obj (+ relocation 8)) 3)
      (=
        (layout.compiler-object-layout-u16-at obj (+ symbol 12))
        (+ 1 (/ (- target 20) 40))))
      (+
        (layout.compiler-object-layout-u32-at obj (+ symbol 8))
        (layout.compiler-object-layout-u32-at
          obj
          (+ (layout.compiler-object-layout-u32-at obj (+ header 20)) field)))
      -1)))

;; The file offset of the `.xdata` byte named by the relocated field: a record
;; may sit in the plain `.xdata` or in a COMDAT `.xdata` of its own, so the
;; relocation's symbol selects the section. -1 for any other target.
(define (coff-relocated-xdata
  [obj : (& str)]
  [header : i64]
  [field : i64]
  [relocation : i64]) : i64
  (let
    [symbols (layout.compiler-object-layout-u32-at obj 8)]
    [symbol
      (+
        symbols
        (* 18 (layout.compiler-object-layout-u32-at obj (+ relocation 4))))]
    [section (layout.compiler-object-layout-u16-at obj (+ symbol 12))]
    [target (+ 20 (* 40 (- section 1)))]
    (when
      (or
        (< section 1)
        (>= section 0xfffe)
        (not (string.is-string-prefix-at obj ".xdata" target)))
      (return -1))
    (let
      [offset (coff-relocated-offset obj header field relocation target)]
      (if (< offset 0)
        -1
        (+ (layout.compiler-object-layout-u32-at obj (+ target 20)) offset)))))

(define (coff-symbol-section [obj : (& str)] [name : (& str)]) : i64
  (let
    [symbols (layout.compiler-object-layout-u32-at obj 8)]
    [count (layout.compiler-object-layout-u32-at obj 12)]
    [strtab (+ symbols (* 18 count))]
    [i : i64 0]
    (while (< i count)
      (let
        [row (+ symbols (* 18 i))]
        [section (layout.compiler-object-layout-u16-at obj (+ row 12))]
        (when
          (and
            (> section 0)
            (< section 0xfffe)
            (coff-symbol-name-matches? obj row strtab name))
          (return (+ 20 (* 40 (- section 1)))))
        (+= i (+ 1 (layout.compiler-object-layout-u8-at obj (+ row 17)))))))
  -1)

(define (startup-ranges-ok? [text : (& str)] [obj : (& str)]) : bool
  (let
    [parser (reader.new-windows-reader)]
    [names : (Array String 5)
      (array
        "_tl_start"
        ".L_tl_main_fiber"
        ".L_tl_stack_overflow_filter"
        "tl_tlci_call_image_entry"
        "tl_tlci_call_macro_entry")]
    ;; Each runtime helper is its own COMDAT `.text`; the local fiber and
    ;; filter frames share `_tl_start`'s section.
    [owners : (Array String 5)
      (array
        "_tl_start"
        "_tl_start"
        "_tl_start"
        "tl_tlci_call_image_entry"
        "tl_tlci_call_macro_entry")]
    ;; Mark the byte after each fixture's terminal instruction independently of
    ;; the emitted unwind directives. Labels consume no bytes. A body that ends
    ;; in a noreturn call is closed by a `ud2`, so the call's return address
    ;; stays inside the range.
    (let
      [marked (string.copy text)]
      (for [i (iterator.range 0 5)]
        (let
          [label
            (str_cat.str-cat "\n" (string.copy (& (array-ref names i))) ":\n")]
          [terminal : String
            (if (< i 2)
              "    call ExitProcess\n    ud2\n"
              "    ret\n")]
          [start
            (backend.compiler-backend-string-find-from (& marked) (& label) 0)]
          (when (< start 0) (return false))
          (let
            [at
              (backend.compiler-backend-string-find-from
                (& marked)
                (& terminal)
                start)]
            (when (< at 0) (return false))
            (let
              [end (+ at (string.string-length (& terminal)))]
              (set!
                marked
                (str_cat.str-cat
                  (string.substring (& marked) 0 end)
                  ".L_expected_end_"
                  (string.int->string i)
                  ":\n"
                  (string.substring
                    (& marked)
                    end
                    (- (string.string-length (& marked)) end))))))))
      (match (reader.parse-final! (&mut parser) (& marked))
        [(Ok _) unit]
        [(Err _) (return false)]))
    (for [i (iterator.range 0 parser.image.items.len)]
      (match (asm.relax!
        (&mut (array-ref parser.image.items.slots i))
        i
        (& parser.image.table))
        [(Ok _) unit]
        [(Err _) (return false)]))
    (let
      [sections (layout.compiler-object-layout-u16-at obj 2)]
      [shared-record : i64 -1]
      (for [i (iterator.range 0 5)]
        (let
          [id (sym.lookup (& parser.image.table) (& (array-ref names i)))]
          (when (< id 0) (return false))
          (let
            [position
              (& (array-ref parser.image.table.entries.slots id).position)]
            [start
              (asm.label-address
                (& (array-ref parser.image.items.slots position.section))
                position)]
            [end-id
              (sym.lookup
                (& parser.image.table)
                (str_cat.str-cat ".L_expected_end_" (string.int->string i)))]
            [code (coff-symbol-section obj (& (array-ref owners i)))]
            [matches 0]
            (when (or (< end-id 0) (< code 0)) (return false))
            (let
              [pos
                (& (array-ref parser.image.table.entries.slots end-id).position)]
              [expected-end
                (asm.label-address
                  (& (array-ref parser.image.items.slots pos.section))
                  pos)]
              (for [section (iterator.range 0 sections)]
                (let
                  [pdata (+ 20 (* section 40))]
                  [pdata-reloc
                    (layout.compiler-object-layout-u32-at obj (+ pdata 24))]
                  [count
                    (/
                      (layout.compiler-object-layout-u32-at obj (+ pdata 16))
                      12)]
                  (when
                    (string.is-string-prefix-at obj ".pdata" pdata)
                    (for [row (iterator.range 0 count)]
                      (let
                        [field (* row 12)]
                        [reloc (+ pdata-reloc (* row 30))]
                        (when
                          (=
                            (coff-relocated-offset obj pdata field reloc code)
                            start)
                          (let
                            [end
                              (coff-relocated-offset
                                obj
                                pdata
                                (+ field 4)
                                (+ reloc 10)
                                code)]
                            ;; The record's file offset, so rows share a
                            ;; record exactly when they name the same bytes.
                            [record
                              (coff-relocated-xdata
                                obj
                                pdata
                                (+ field 8)
                                (+ reloc 20))]
                            [at record]
                            [action : i64
                              (if (= i 4)
                                0x6204
                                0x4204)]
                            (unless
                              (and
                                (= end expected-end)
                                (>= record 0)
                                (=
                                  (layout.compiler-object-layout-u32-at obj at)
                                  (+ 0x10001 (* 4 256)))
                                (=
                                  (layout.compiler-object-layout-u32-at
                                    obj
                                    (+ at 4))
                                  action))
                              (return false))
                            (when
                              (< i 4)
                              (if (= i 0)
                                (set! shared-record record)
                                (unless (= record shared-record) (return false))))
                            (+= matches 1))))))))
              (unless (= matches 1) (return false))))))
      true)))

(define (startup-ok?) : bool
  (let
    [linux (startup-text (Linux) true false true)]
    [windows (startup-text (Windows) true false true)]
    (and
      (string.contains (& linux) "_tl_start:")
      (string.contains (& linux) "    syscall\n")
      (string.contains (& linux) "tl_tlci_call_image_entry:")
      (string.contains (& linux) "tl_tlci_call_macro_entry:")
      (string.contains (& windows) "    call ConvertThreadToFiber\n")
      (string.contains (& windows) "    call CreateFiberEx\n")
      (string.contains (& windows) "    call SwitchToFiber\n")
      (string.contains (& windows) "    call SetThreadStackGuarantee\n")
      (string.contains (& windows) "    cmpl $0xc00000fd, (%rax)\n")
      (match (source_tests.assemble-for-target (& windows) (Windows))
        [(Ok obj)
          (and
            (runtime-resource-ok? (& obj))
            (startup-ranges-ok? (& windows) (& obj)))]
        [(Err _) false]))))

(define (entry-policy-ok?) : bool
  (let
    [linux (startup-text (Linux) true true false)]
    [windows (startup-text (Windows) true true false)]
    [library (startup-text (Windows) false false false)]
    (and
      (not (string.contains (& linux) "_tl_start:"))
      (not (string.contains (& windows) "_tl_start:"))
      (not (string.contains (& library) "_tl_start:"))
      (not (string.contains (& windows) "tl_setup_argv:"))
      (string.contains
        (& windows)
        "    leaq .L_tl_null_arena(%rip), %rax
    movq %rax, %gs:0x28
    movl %ecx, %eax
    movq %rax, .L_tl_argc(%rip)
    movq %rdx, .L_tl_argv(%rip)
")
      (match (source_tests.assemble-for-target (& windows) (Windows))
        [(Ok obj)
          (and
            (< (coff-section (& obj) ".rsrc") 0)
            (coff-defined-symbol-once? (& obj) "__chkstk")
            (coff-defined-symbol-once? (& obj) "__tl_argc")
            (coff-defined-symbol-once? (& obj) "__tl_argv"))]
        [(Err _) false])
      (match (source_tests.assemble-for-target (& library) (Windows))
        [(Ok obj)
          (and
            (< (coff-section (& obj) ".rsrc") 0)
            (not (coff-defined-symbol-once? (& obj) "__chkstk")))]
        [(Err _) false])
      (match (source_tests.assemble-for-target (& linux) (Linux))
        [(Ok _) true]
        [(Err _) false]))))

(define (compiler-backend-final-tests-main) : i64
  (builtins.compiler-builtin-initialize-for-parse!)
  (test.assert-true
    (startup-ok?)
    "native entry, TLCI bridges, and COFF unwind/resource rows")
  (test.assert-true (entry-policy-ok?) "CRT and library entry policies")
  42)

(test backend-final-native-entry (compiler-backend-final-tests-main) unit)

(define (coff-defined-symbol-once? [obj : (& str)] [name : (& str)]) : bool
  (let
    [symbols (layout.compiler-object-layout-u32-at obj 8)]
    [count (layout.compiler-object-layout-u32-at obj 12)]
    [strtab (+ symbols (* 18 count))]
    [i : i64 0]
    [matches : i64 0]
    (while (< i count)
      (let
        [row (+ symbols (* 18 i))]
        (when
          (coff-symbol-name-matches? obj row strtab name)
          (when
            (= (layout.compiler-object-layout-u16-at obj (+ row 12)) 0)
            (return false))
          (+= matches 1))
        (+= i (+ 1 (layout.compiler-object-layout-u8-at obj (+ row 17))))))
    (= matches 1)))

(define (coff-probe-unwind [frame : i64]) : String
  (let
    [policy (state.compiler-backend-target-policy-new (Windows))]
    [text
      (str_cat.str-cat
        ".text\n.seh_proc bridge\nbridge:\n    pushq %rsi\n    .seh_pushreg %rsi\n    pushq %rdi\n    .seh_pushreg %rdi\n"
        (scalar.compiler-backend-emit-stack-sub policy frame)
        "    .seh_stackalloc "
        (string.int->string frame)
        "\n    .seh_endprologue\n    ret\n    .seh_endproc\n")]
    (match (source_tests.assemble-for-target (& text) (Windows))
      [(Err message) (io.panic message)]
      [(Ok obj)
        (let
          [header (coff-section (& obj) ".xdata")]
          (when (< header 0) (io.panic "missing unwind section"))
          (string.substring
            (& obj)
            (layout.compiler-object-layout-u32-at (& obj) (+ header 20))
            (layout.compiler-object-layout-u32-at (& obj) (+ header 16))))])))