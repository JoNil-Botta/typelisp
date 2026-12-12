;; compiler_x64_mir_debug_tests.tl - Direct DWARF & CodeView metadata parity
;; (module-level and per-MIR-function) and legacy text-directive omission
;; tests (#7055).
(import compiler_abi as abi)
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_ast_types as ast)
(import compiler_backend as backend)
(import compiler_backend_state as be_state)
(import compiler_intern as ci)
(import compiler_lower as lower)
(import compiler_object_archive as archive)
(import compiler_object_layout as layout)
(import compiler_profile_state as profile_state)
(import compiler_x64_mir_debug as mir_dbg)
(import compiler_x64_mir_leaf as mir_leaf)
(import compiler_x64_mir_object as mir_obj)
(import linker_coff_object_reader as cor)
(import linker_elf_object_reader as elf_reader)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector i64 core) as ints)
(import (vector.vector String) as names)
(import (sort.vec String) as name_sort)

(define (unwrap-object [res : archive.ResultObject]) : archive.Object
  (match res
    [(Ok obj) obj]
    [(Err reason) (io.panic reason)]))

(define (expect-err [res : archive.ResultObject] [label : (& str)]) : unit
  (match res
    [(Ok _) (test.assert-true false (string.copy label))]
    [(Err _) unit]))

(test
  mir-debug-linux-elf64-dwarf-v5-byte-parity
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "src/types.tl")
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "src/main.tl")
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "")
    (mir_dbg.mir-debug-sink-set-dwarf-primary-file! dbg-sink 2)
    ;; 0: i64 scalar, 1: bool scalar, 2: Pair struct, 3: ptr->Pair, 4: fwd->Pair, 5: opaque
    (mir_dbg.mir-debug-sink-push-dwarf-type! dbg-sink 0x24 8 5 "i64")
    (mir_dbg.mir-debug-sink-push-dwarf-type! dbg-sink 0x24 1 2 "bool")
    (mir_dbg.mir-debug-sink-push-dwarf-type! dbg-sink 0x13 16 0 "Pair")
    (mir_dbg.mir-debug-sink-push-dwarf-member! dbg-sink 0 0 "left")
    (mir_dbg.mir-debug-sink-push-dwarf-member! dbg-sink 0 8 "right")
    (mir_dbg.mir-debug-sink-push-dwarf-type! dbg-sink 0x0f 8 2 "(& Pair)")
    (mir_dbg.mir-debug-sink-push-dwarf-type! dbg-sink 0 16 2 "Pair")
    (mir_dbg.mir-debug-sink-push-dwarf-type! dbg-sink 0x3b 8 0 "Opaque")
    (let
      [body-asm
        ".text
    .globl entry_fn
    .type entry_fn,@function
entry_fn:
    .cfi_startproc
    .tl_dwarf_function 2, \"entry_fn\"
    .tl_dwarf_parameter 0, -8, 0, 0, \"x\"
    .tl_dwarf_parameter 3, -16, 0, 0, \"p\"
    .loc 2 10 1
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    .tl_dwarf_home
    .loc 2 12 3
    movq %rdi, %rax
    leave
    ret
    .cfi_endproc
    .size entry_fn, . - entry_fn
"]
      [unit-out
        (mir_obj.mir-data-sink-finish
          sink
          (text_buf.append (text_buf.empty) (string.copy (& body-asm))))]
      [legacy-text
        (str_cat.str-cat
          "    .file 1 \"src/types.tl\"
    .file 2 \"src/main.tl\"
    .file 3 \"\"
    .macro .tl_dwarf_unit file
    .endm
    .macro .tl_dwarf_function file, name
    .endm
    .macro .tl_dwarf_parameter type, offset, second, indirect, name
    .endm
    .macro .tl_dwarf_type tag, size, operand, name
    .endm
    .macro .tl_dwarf_member type, offset, name
    .endm
    .macro .tl_dwarf_home
    .endm
    .tl_dwarf_unit 2
    .tl_dwarf_type 36, 8, 5, \"i64\"
    .tl_dwarf_type 36, 1, 2, \"bool\"
    .tl_dwarf_type 19, 16, 0, \"Pair\"
    .tl_dwarf_member 0, 0, \"left\"
    .tl_dwarf_member 0, 8, \"right\"
    .tl_dwarf_type 15, 8, 2, \"(& Pair)\"
    .tl_dwarf_type 0, 16, 2, \"Pair\"
    .tl_dwarf_type 59, 8, 0, \"Opaque\"
"
          body-asm)]
      [direct
        (unwrap-object
          (mir_obj.mir-object-unit-assemble-linux (& unit-out) false))]
      [legacy
        (unwrap-object
          (linux_asm.assemble-linux-x64-object (& legacy-text) false))]
      [direct-ar
        (unwrap-object
          (mir_obj.mir-object-unit-assemble-linux (& unit-out) true))]
      [legacy-ar
        (unwrap-object
          (linux_asm.assemble-linux-x64-object (& legacy-text) true))]
      (test.assert-true
        (string.eq (& direct.bytes) (& legacy.bytes))
        "Linux ELF64 DWARF v5 direct metadata must match legacy text assembly byte-for-byte")
      (test.assert-true
        (string.eq (& direct-ar.bytes) (& legacy-ar.bytes))
        "Linux ELF64 archive DWARF v5 direct metadata must match legacy text assembly byte-for-byte"))))

(test
  mir-debug-linux-elf64-dwarf-v4-byte-parity
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "math.tl")
    (let
      [body-asm
        ".text
    .globl f
    .type f,@function
f:
    .loc 1 3 7
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    .loc 1 4 1
    popq %rbp
    ret
    .cfi_endproc
    .size f, . - f
"]
      [unit-out
        (mir_obj.mir-data-sink-finish
          sink
          (text_buf.append (text_buf.empty) (string.copy (& body-asm))))]
      [legacy-text (str_cat.str-cat "    .file 1 \"math.tl\"\n" body-asm)]
      [direct
        (unwrap-object
          (mir_obj.mir-object-unit-assemble-linux (& unit-out) false))]
      [legacy
        (unwrap-object
          (linux_asm.assemble-linux-x64-object (& legacy-text) false))]
      (test.assert-true
        (string.eq (& direct.bytes) (& legacy.bytes))
        "Linux ELF64 DWARF v4 direct file metadata must match legacy text assembly byte-for-byte"))))

(test
  mir-debug-windows-coff64-codeview-byte-parity
  (let
    [sink (mir_obj.mir-data-sink-new true false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    (mir_dbg.mir-debug-sink-set-cv-stringtable! dbg-sink)
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "a.tl")
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "")
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "sub\\b.tl")
    (mir_dbg.mir-debug-sink-push-cv-function-id! dbg-sink 0)
    (mir_dbg.mir-debug-sink-push-cv-function-id! dbg-sink 1)
    (mir_dbg.mir-debug-sink-push-cv-function-id! dbg-sink 2)
    (mir_dbg.mir-debug-sink-set-cv-checksums! dbg-sink)
    (let
      [body-asm
        ".text
    .globl f0
f0:
    .cv_loc 0 1 10 2
    nop
    .cv_loc 0 3 11 4
    ret
.Lcv_func_end_0:
    .pushsection .debug$S,\"dr\"
    .cv_linetable 0, f0, .Lcv_func_end_0
    .popsection
    .globl f2
f2:
    .cv_loc 2 1 20 1
    ret
.Lcv_func_end_2:
    .pushsection .debug$S,\"dr\"
    .cv_linetable 2, f2, .Lcv_func_end_2
    .popsection
"]
      [unit-out
        (mir_obj.mir-data-sink-finish
          sink
          (text_buf.append (text_buf.empty) (string.copy (& body-asm))))]
      [legacy-text
        (str_cat.str-cat
          "    .section .debug$S,\"dr\"
    .long 4
    .cv_stringtable
    .cv_file 1 \"a.tl\"
    .cv_file 2 \"\"
    .cv_file 3 \"sub\\\\b.tl\"
    .cv_func_id 0
    .cv_func_id 1
    .cv_func_id 2
    .text
"
          body-asm
          "    .section .debug$S,\"dr\"
    .cv_filechecksums
    .text
")]
      [direct
        (unwrap-object
          (mir_obj.mir-object-unit-assemble-windows (& unit-out) false))]
      [legacy
        (unwrap-object
          (windows_asm.assemble-windows-x64-object (& legacy-text) false))]
      [direct-ar
        (unwrap-object
          (mir_obj.mir-object-unit-assemble-windows (& unit-out) true))]
      [legacy-ar
        (unwrap-object
          (windows_asm.assemble-windows-x64-object (& legacy-text) true))]
      (test.assert-true
        (string.eq (& direct.bytes) (& legacy.bytes))
        "Windows COFF64 CodeView direct metadata must match legacy text assembly byte-for-byte")
      (test.assert-true
        (string.eq (& direct-ar.bytes) (& legacy-ar.bytes))
        "Windows COFF64 archive CodeView direct metadata must match legacy text assembly byte-for-byte"))))

(test
  mir-debug-validation-errors
  ;; Invalid DWARF primary file out of range
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "only.tl")
    (mir_dbg.mir-debug-sink-set-dwarf-primary-file! dbg-sink 2)
    (let
      [u (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      (expect-err
        (mir_obj.mir-object-unit-assemble-linux (& u) false)
        "Out-of-range DWARF primary file must be rejected")))
  ;; DWARF type without primary file
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "only.tl")
    (mir_dbg.mir-debug-sink-push-dwarf-type! dbg-sink 0x24 8 5 "i64")
    (let
      [u (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      (expect-err
        (mir_obj.mir-object-unit-assemble-linux (& u) false)
        "DWARF type without primary file must be rejected")))
  ;; Invalid CodeView function ID order
  (let
    [sink (mir_obj.mir-data-sink-new true false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    (mir_dbg.mir-debug-sink-set-cv-stringtable! dbg-sink)
    (mir_dbg.mir-debug-sink-push-cv-function-id! dbg-sink 1)
    (let
      [u (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      (expect-err
        (mir_obj.mir-object-unit-assemble-windows (& u) false)
        "Non-sequential CodeView function ID must be rejected")))
  ;; CodeView checksums without stringtable
  (let
    [sink (mir_obj.mir-data-sink-new true false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    (mir_dbg.mir-debug-sink-set-cv-checksums! dbg-sink)
    (let
      [u (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      (expect-err
        (mir_obj.mir-object-unit-assemble-windows (& u) false)
        "CodeView checksums without stringtable must be rejected"))))

;; --- Object readers for the debug-metadata equivalence checks -------------
(defstruct ElfView
  (sections (__tl_dyn-array elf_reader.ElfSection))
  (symbols (__tl_dyn-array elf_reader.ElfSymbol))
  (relocations (__tl_dyn-array elf_reader.ElfRelocation)))

(define (elf-view [obj : (& str)]) : ElfView
  (let
    [bytes (buf.to-array (buf.from-string (string.copy obj)))]
    [request
      (elf_reader.ElfReadRequest
        (elf_reader.ElfIdentity 1 2)
        (elf_reader.default-limits))]
    (match (elf_reader.read-object (& bytes) (& request))
      [(ReadFailed _) (io.panic "ELF reader rejected debug object")]
      [(ReadObject parsed)
        (for [i (iterator.range 0 (array-length parsed.sections))]
          (test.assert-i64-eq
            (array-ref parsed.sections i).id.index
            i
            "ELF sections are read in index order"))
        (ElfView parsed.sections parsed.symbols parsed.relocations)])))

(define (elf-section [obj : (& str)] [view : (& ElfView)] [wanted : (& str)]) : i64
  (for [i (iterator.range 0 (array-length view.sections))]
    (let
      [name (array-ref view.sections i).name]
      (when
        (string.eq (& (string.substring obj name.offset name.size)) wanted)
        (return i))))
  (io.panic "missing ELF section"))

(define (elf-section-bytes [obj : (& str)] [name : (& str)]) : String
  (let
    [view (elf-view obj)]
    [section : i64 (elf-section obj (& view) name)]
    (string.substring
      obj
      (elf-section-offset (& view) section)
      (cast (array-ref view.sections section).size : i64))))

(define (elf-section-offset [view : (& ElfView)] [section : i64]) : i64
  (cast (array-ref view.sections section).file-offset : i64))

;; The place the relocation at `offset` of `section` resolves to, packed as
;; `section << 32 | offset`.
(define (elf-reloc-target [view : (& ElfView)] [section : i64] [offset : i64]) : i64
  (let
    [r : i64 -1]
    (for [i (iterator.range 0 (array-length view.relocations))]
      (when
        (and
          (= (array-ref view.relocations i).target.index section)
          (= (cast (array-ref view.relocations i).offset : i64) offset))
        (set! r i)))
    (test.assert-true (>= r 0) "ELF relocation is present")
    (let
      [symbol : i64 (array-ref view.relocations r).symbol.offset]
      [addend : i64 (array-ref view.relocations r).addend]
      (for [k (iterator.range 0 (array-length view.symbols))]
        (let
          [defined : i64
            (match (array-ref view.symbols k).section
              [(DefinedSection id) id.index]
              [_ -1])]
          (when
            (and (= (array-ref view.symbols k).id.offset symbol) (>= defined 0))
            (return
              (bit-or
                (shl defined 32)
                (+ (cast (array-ref view.symbols k).value : i64) addend))))))))
  (io.panic "missing ELF relocation"))

;; The function symbol of `section` that holds `offset` (that starts at it
;; when `start?`).
(define (elf-fn-at
  [obj : (& str)]
  [view : (& ElfView)]
  [target : i64]
  [start? : bool]) : String
  (let
    [section : i64 (shr target 32)]
    [offset : i64 (bit-and target 0xffffffff)]
    (for [i (iterator.range 0 (array-length view.symbols))]
      (let
        [s (& (array-ref view.symbols i))]
        [value : i64 (cast s.value : i64)]
        (when
          (and
            (match s.symbol-type
              [(FunctionSymbol) true]
              [_ false])
            (match s.section
              [(DefinedSection id) (= id.index section)]
              [_ false])
            (if start?
              (= offset value)
              (and (>= offset value) (< offset (+ value (cast s.size : i64))))))
          (return (string.substring obj s.name.offset s.name.size)))))
    "?"))

(define (elf-text
  [obj : (& str)]
  [view : (& ElfView)]
  [target : i64]
  [len : i64]) : String
  (string.substring
    obj
    (+ (elf-section-offset view (shr target 32)) (bit-and target 0xffffffff))
    len))

(define (uleb [obj : (& str)] [at : (&mut i64)]) : i64
  (let
    [v : i64 0]
    [shift : i64 0]
    (while true
      (let
        [byte (layout.compiler-object-layout-u8-at obj (deref at))]
        (set! (deref at) (+ (deref at) 1))
        (set! v (bit-or v (shl (bit-and byte 0x7f) shift)))
        (+= shift 7)
        (when (< byte 0x80) (break))))
    v))

(define (sleb [obj : (& str)] [at : (&mut i64)]) : i64
  (let
    [start : i64 (deref at)]
    [v : i64 (uleb obj at)]
    [bits : i64 (* 7 (- (deref at) start))]
    (if (!=
      0
      (bit-and (layout.compiler-object-layout-u8-at obj (- (deref at) 1)) 0x40))
      (- v (shl 1 bits))
      v)))

(define (c-string [obj : (& str)] [at : i64]) : String
  (let
    [end : i64 at]
    (while (!= (layout.compiler-object-layout-u8-at obj end) 0)
      (+= end 1))
    (string.substring obj at (- end at))))

;; A `.debug_line` row: the place it starts (`section << 32 | offset`), its
;; file index, line and column.
(defstruct LineRow
  (address i64)
  (file i64)
  (line i64)
  (col i64))

(import (vector.vector LineRow core) as line_rows)

(defstruct LineTable
  (files names.Vec)
  (rows line_rows.Vec))

;; Decode a DWARF 3 `.debug_line` program with the standard opcodes the
;; assembler writes; `files` holds the file names by index (0 unused).
(define (decode-line-rows [obj : (& str)] [view : (& ElfView)]) : LineTable
  (let
    [section : i64 (elf-section obj view ".debug_line")]
    [base : i64 (elf-section-offset view section)]
    [end : i64 (+ base (+ 4 (layout.compiler-object-layout-u32-at obj base)))]
    [opcode-base : i64 (layout.compiler-object-layout-u8-at obj (+ base 14))]
    [at : i64 (+ base (+ 14 opcode-base))]
    [files : names.Vec (names.new)]
    [rows : line_rows.Vec (line_rows.new)]
    [address : i64 0]
    [file : i64 1]
    [line : i64 1]
    [col : i64 0]
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at obj (+ base 4))
      3
      "line table is DWARF 3")
    (names.push-ref! (&mut files) "")
    ;; include_directories, then file_names (name, directory, time, size).
    (while (!= (layout.compiler-object-layout-u8-at obj at) 0)
      (+= at (+ 1 (string.string-length (& (c-string obj at))))))
    (+= at 1)
    (while (!= (layout.compiler-object-layout-u8-at obj at) 0)
      (let
        [name (c-string obj at)]
        (+= at (+ 1 (string.string-length (& name))))
        (names.push-ref! (&mut files) name)
        (uleb obj (&mut at))
        (uleb obj (&mut at))
        (uleb obj (&mut at))
        unit))
    (set!
      at
      (+ base (+ 10 (layout.compiler-object-layout-u32-at obj (+ base 6)))))
    (while (< at end)
      (let
        [op (layout.compiler-object-layout-u8-at obj at)]
        (+= at 1)
        (cond
          [(= op 0)
            (let
              [len : i64 (uleb obj (&mut at))]
              [sub (layout.compiler-object-layout-u8-at obj at)]
              (cond
                [(= sub 1)
                  (set! address 0)
                  (set! file 1)
                  (set! line 1)
                  (set! col 0)]
                [(= sub 2)
                  (set!
                    address
                    (elf-reloc-target view section (- (+ at 1) base)))]
                [else (io.panic "unexpected DWARF extended line opcode")])
              (+= at len))]
          [(= op 1)
            (line_rows.push-ref! (&mut rows) (LineRow address file line col))]
          [(= op 2) (+= address (uleb obj (&mut at)))]
          [(= op 3) (+= line (sleb obj (&mut at)))]
          [(= op 4) (set! file (uleb obj (&mut at)))]
          [(= op 5) (set! col (uleb obj (&mut at)))]
          [(= op 10) unit]
          [else (io.panic "unexpected DWARF line opcode")])))
    (LineTable files rows)))

(define (row-word [obj : (& str)] [row : i64] [k : i64]) : i64
  (layout.compiler-object-layout-u32-at obj (+ row k)))

(define (listed? [names-in : (& names.Vec)] [name : (& str)]) : bool
  (for [n names-in]
    (when (string.eq n name) (return true)))
  false)

;; The debug metadata a function set's object records: `lines` holds one
;; "fn file:line:col" entry per line-table row, `files` its "fn file"
;; projection and `rows` one "fn name path:line:col" entry per backtrace-map
;; row.
(defstruct DebugFacts
  (lines names.Vec)
  (files names.Vec)
  (rows names.Vec))

(define (debug-facts-new) : DebugFacts
  (DebugFacts (names.new) (names.new) (names.new)))

(define (push-line-fact!
  [facts : (&mut DebugFacts)]
  [owner : (& str)]
  [file : (& str)]
  [line : i64]
  [col : i64]) : unit
  (names.push-ref!
    (&mut facts.files)
    (str_cat.str-cat (string.copy owner) " " (string.copy file)))
  (names.push-ref!
    (&mut facts.lines)
    (str_cat.str-cat
      (string.copy owner)
      " "
      (string.copy file)
      ":"
      (string.int->string line)
      ":"
      (string.int->string col))))

(define (has-prefix? [facts : (& names.Vec)] [prefix : (& str)]) : bool
  (for [f facts]
    (when (string.is-string-prefix-at f prefix 0) (return true)))
  false)

;; MIR and legacy objects of the same optimized program describe each MIR function
;; alike: the same backtrace-map row, every legacy line row (function, file,
;; line, column) and no row outside the function's legacy source files. MIR
;; may hold more rows: legacy fuses a compare into its branch terminator and
;; emits no `.loc` for the compare's own location, while MIR keeps a row
;; wherever each IR location's code starts.
(define (assert-debug-facts-equivalent!
  [mir : (&mut DebugFacts)]
  [legacy : (&mut DebugFacts)]
  [fns : (& names.Vec)]) : unit
  (let
    [mir-rows : String ""]
    [legacy-rows : String ""]
    (name_sort.sort! (&mut mir.rows) sort.string-less?)
    (name_sort.sort! (&mut legacy.rows) sort.string-less?)
    (for [f (& mir.rows)]
      (set! mir-rows (str_cat.str-cat mir-rows f "\n")))
    (for [f (& legacy.rows)]
      (set! legacy-rows (str_cat.str-cat legacy-rows f "\n")))
    (test.assert-owned-string-eq
      mir-rows
      legacy-rows
      "Optimized MIR backtrace-map rows must match legacy")
    (for [name fns]
      (let
        [prefix (str_cat.str-cat (string.copy name) " ")]
        (test.assert-true
          (has-prefix? (& mir.files) (& prefix))
          (str_cat.str-cat
            "MIR function without line rows: "
            (string.copy (& prefix))))
        (test.assert-true
          (has-prefix? (& mir.rows) (& prefix))
          (str_cat.str-cat "MIR function without a backtrace-map row: " prefix))))
    (for [f (& legacy.lines)]
      (test.assert-true
        (listed? (& mir.lines) f)
        (str_cat.str-cat "legacy line row missing from MIR: " f)))
    (for [f (& mir.files)]
      (test.assert-true
        (listed? (& legacy.files) f)
        (str_cat.str-cat "MIR line row outside the legacy source files: " f)))))

;; ELF: the (function, file, line, column) set of the `.debug_line` rows and
;; the backtrace-map rows (function, name, path, line, column) of `fns`.
(define (elf-debug-facts [obj : (& str)] [fns : (& names.Vec)]) : DebugFacts
  (let
    [view (elf-view obj)]
    [table (decode-line-rows obj (& view))]
    [facts (debug-facts-new)]
    [map : i64 (elf-section obj (& view) "tl_backtrace_map_data")]
    [map-base : i64 (elf-section-offset (& view) map)]
    [map-size : i64 (cast (array-ref view.sections map).size : i64)]
    (for [ri (iterator.range 0 table.rows.len)]
      (let
        [row : LineRow (array-ref table.rows.slots ri)]
        [owner (elf-fn-at obj (& view) row.address false)]
        (when
          (listed? fns (& owner))
          (push-line-fact!
            (&mut facts)
            (& owner)
            (& (names.get (& table.files) row.file "?"))
            row.line
            row.col))))
    (for [r (iterator.range 0 (/ map-size 64))]
      (let
        [at : i64 (* r 64)]
        [owner (elf-fn-at obj (& view) (elf-reloc-target (& view) map at) true)]
        (when
          (listed? fns (& owner))
          (names.push-ref!
            (&mut facts.rows)
            (str_cat.str-cat
              owner
              " "
              (elf-text
                obj
                (& view)
                (elf-reloc-target (& view) map (+ at 16))
                (row-word obj (+ map-base at) 24))
              " "
              (elf-text
                obj
                (& view)
                (elf-reloc-target (& view) map (+ at 32))
                (row-word obj (+ map-base at) 40))
              ":"
              (string.int->string (row-word obj (+ map-base at) 48))
              ":"
              (string.int->string (row-word obj (+ map-base at) 56)))))))
    facts))

;; Every debug MIR frame starts with push %rbp and mov %rsp, %rbp. After
;; the push the CFA is rsp+16 and saved rbp is at CFA-16. Three bytes later
;; DW_CFA_def_cfa_register must switch to rbp before any stack adjustment.
(define (check-frame-setup! [code : (& str)] [obj : (& str)] [fde : i64]) : unit
  (test.assert-i64-eq
    (layout.compiler-object-layout-u32-at code 0)
    0xe5894855
    "push rbp and establish the frame pointer")
  (let
    [cfi : (Array i64 8) (array 0x41 0x0e 16 0x86 2 0x43 0x0d 6)]
    (for [i (iterator.range 0 (length cfi))]
      (test.assert-i64-eq
        (layout.compiler-object-layout-u8-at obj (+ (+ fde 17) i))
        (array-ref cfi i)
        "CFA follows the frame pointer after the prologue"))))

;; ELF: each of `fns` has exactly one `.eh_frame` FDE over its code, and that
;; FDE covers exactly [sym, sym + size).
(define (elf-check-fn-frames! [obj : (& str)] [fns : (& names.Vec)]) : unit
  (let
    [view (elf-view obj)]
    [eh : i64 (elf-section obj (& view) ".eh_frame")]
    [base : i64 (elf-section-offset (& view) eh)]
    [size : i64 (cast (array-ref view.sections eh).size : i64)]
    (for [name fns]
      (let
        [start : i64 -1]
        [len : i64 0]
        [covering : i64 0]
        [at : i64 0]
        (for [i (iterator.range 0 (array-length view.symbols))]
          (let
            [s (& (array-ref view.symbols i))]
            (when
              (string.eq
                (& (string.substring obj s.name.offset s.name.size))
                name)
              (match s.section
                [(DefinedSection id)
                  (set! start (bit-or (shl id.index 32) (cast s.value : i64)))]
                [_ unit])
              (set! len (cast s.size : i64)))))
        (test.assert-true (>= start 0) "MIR function symbol is defined")
        (while (< at size)
          (let
            [record : i64
              (layout.compiler-object-layout-u32-at obj (+ base at))]
            (when (= record 0) (break))
            (unless
              (= (layout.compiler-object-layout-u32-at obj (+ base (+ at 4))) 0)
              (let
                [begin : i64 (elf-reloc-target (& view) eh (+ at 8))]
                [range : i64
                  (layout.compiler-object-layout-u32-at obj (+ base (+ at 12)))]
                (when
                  (and
                    (= (shr begin 32) (shr start 32))
                    (< begin (+ start len))
                    (> (+ begin range) start))
                  (+= covering 1)
                  (test.assert-i64-eq begin start "FDE starts at the function")
                  (test.assert-i64-eq range len "FDE ends at the function end")
                  (check-frame-setup!
                    (& (elf-text obj (& view) start 4))
                    obj
                    (+ base at)))))
            (+= at (+ 4 record))))
        (test.assert-i64-eq covering 1 "one FDE covers each MIR function")))))

;; CodeView subsections of `kind` in the `.debug$S` bytes [start, start+size).
(define (cv-subsections
  [bytes : (& str)]
  [start : i64]
  [size : i64]
  [kind : i64]) : ints.Vec
  (let
    [out : ints.Vec (ints.new)]
    [at : i64 (+ start 4)]
    (while (< at (+ start size))
      (when
        (= (layout.compiler-object-layout-u32-at bytes at) kind)
        (ints.push-ref! (&mut out) at))
      (set!
        at
        (+
          at
          (+
            8
            (bit-and
              (+ (layout.compiler-object-layout-u32-at bytes (+ at 4)) 3)
              -4)))))
    out))

;; The primary symbol (ordinal) of the COFF relocation at `offset` of section
;; `index`.
(define (coff-reloc-symbol
  [o : (& cor.CoffObject)]
  [index : i64]
  [offset : i64]) : i64
  (let
    [first : i64 (array-ref o.sections.slots index).first-relocation]
    (for [r
      (iterator.range
        first
        (+ first (array-ref o.sections.slots index).relocation-count))]
      (when
        (= (array-ref o.relocations.slots r).offset offset)
        (return (cor.primary-at o (array-ref o.relocations.slots r).symbol))))
    (io.panic "missing COFF relocation")))

(define (coff-reloc-name [o : (& cor.CoffObject)] [index : i64] [offset : i64]) : String
  (string.copy
    (& (array-ref o.symbols.slots (coff-reloc-symbol o index offset)).name)))

;; The text a COFF row word at `offset` of section `index` points at.
(define (coff-text
  [bytes : (& str)]
  [o : (& cor.CoffObject)]
  [index : i64]
  [offset : i64]
  [len : i64]) : String
  (let
    [target : i64 (coff-reloc-symbol o index offset)]
    [section : i64 (- (array-ref o.symbols.slots target).section 1)]
    (string.substring
      bytes
      (+
        (array-ref o.sections.slots section).offset
        (+
          (array-ref o.symbols.slots target).value
          (layout.compiler-object-layout-u32-at
            bytes
            (+ (array-ref o.sections.slots index).offset offset))))
      len)))

;; COFF: the (function, file, line, column) set of the CodeView F2 line rows
;; and the backtrace-map rows (function, name, path, line, column) of `fns`.
(define (coff-debug-facts [obj : (& str)] [fns : (& names.Vec)]) : DebugFacts
  (let
    [data (buf.to-array (buf.from-string (string.copy obj)))]
    [facts (debug-facts-new)]
    (match (cor.read (& data) (& (cor.default-limits)))
      [(Object o)
        (for [i (iterator.range 0 o.sections.len)]
          (let
            [s (& (array-ref o.sections.slots i))]
            (when
              (string.eq (& s.name) ".debug$S")
              (let
                [strings : ints.Vec (cv-subsections obj s.offset s.size 0xf3)]
                [checksums : ints.Vec (cv-subsections obj s.offset s.size 0xf4)]
                [tables : ints.Vec (cv-subsections obj s.offset s.size 0xf2)]
                (for [t (iterator.range 0 tables.len)]
                  (let
                    [f2 : i64 (array-ref tables.slots t)]
                    [owner (coff-reloc-name (& o) i (- (+ f2 8) s.offset))]
                    [columns? : bool
                      (!=
                        0
                        (bit-and
                          (layout.compiler-object-layout-u16-at obj (+ f2 14))
                          1))]
                    [at : i64 (+ f2 20)]
                    [end : i64
                      (+
                        f2
                        (+
                          8
                          (layout.compiler-object-layout-u32-at obj (+ f2 4))))]
                    (while (< at end)
                      (let
                        [file
                          (c-string
                            obj
                            (+
                              (+ (array-ref strings.slots 0) 8)
                              (layout.compiler-object-layout-u32-at
                                obj
                                (+
                                  (+ (array-ref checksums.slots 0) 8)
                                  (layout.compiler-object-layout-u32-at obj at)))))]
                        [n : i64
                          (layout.compiler-object-layout-u32-at obj (+ at 4))]
                        (for [k (iterator.range 0 n)]
                          (when
                            (listed? fns (& owner))
                            (push-line-fact!
                              (&mut facts)
                              (& owner)
                              (& file)
                              (bit-and
                                (layout.compiler-object-layout-u32-at
                                  obj
                                  (+ at (+ 16 (* k 8))))
                                0xffffff)
                              (if columns?
                                (layout.compiler-object-layout-u16-at
                                  obj
                                  (+ at (+ 12 (+ (* n 8) (* k 4)))))
                                0))))
                        (+=
                          at
                          (layout.compiler-object-layout-u32-at obj (+ at 8)))))))))
            (when
              (string.eq (& s.name) ".rdata$TLBTM")
              (for [r (iterator.range 0 (/ s.size 64))]
                (let
                  [at : i64 (* r 64)]
                  [owner (coff-reloc-name (& o) i at)]
                  (when
                    (listed? fns (& owner))
                    (names.push-ref!
                      (&mut facts.rows)
                      (str_cat.str-cat
                        owner
                        " "
                        (coff-text
                          obj
                          (& o)
                          i
                          (+ at 16)
                          (row-word obj (+ s.offset at) 24))
                        " "
                        (coff-text
                          obj
                          (& o)
                          i
                          (+ at 32)
                          (row-word obj (+ s.offset at) 40))
                        ":"
                        (string.int->string (row-word obj (+ s.offset at) 48))
                        ":"
                        (string.int->string (row-word obj (+ s.offset at) 56))))))))))]
      [_ (io.panic "COFF reader rejected debug object")])
    facts))

(define (emit-debug-source-parity!
  [source : (& str)]
  [target : be_state.CompilerBackendTarget]
  [level : i64]
  [mir-count : i64]) : unit
  (let
    [unoptimized? : bool (= level 0)]
    [coff? : bool (be_state.compiler-backend-target-coff? target)]
    [request : lower.CompilerLowerRequest
      (lower.compiler-lower-request
        (backend.compiler-backend-lower-mode-for-target
          target
          (be_state.CompilerBackendMode.Scalar)))]
    (set! request.executable true)
    (set! request.debug-info true)
    (let
      [mir-fns : names.Vec (names.new)]
      [direct-bytes : String
        (match (lower.lower-compiler-source-with-request
          "debug_parity.tl"
          (string.copy source)
          (& request))
          [(Ok prog spans owner)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs level)
              (when
                (and (not coff?) unoptimized?)
                (be_state.compiler-backend-state-set-debug-formals!
                  bs
                  (lower.compiler-lower-state-debug-formals owner)
                  (be_state.CompilerBackendDebugTypes.Graph
                    (lower.compiler-lower-state-debug-type-graph owner))))
              (let
                [mir-out
                  (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
                    bs
                    pools
                    prog
                    target
                    (be_state.CompilerBackendMode.Scalar)
                    spans
                    (not coff?)
                    false
                    ps)
                    [(Ok u) u]
                    [(Err _) (io.panic "mir debug emit failed")])]
                [obj
                  (unwrap-object
                    (mir_obj.mir-object-unit-assemble (& mir-out) false))]
                (for [k (iterator.range 0 mir-out.fn-units.len)]
                  (names.push-ref!
                    (&mut mir-fns)
                    (mir_obj.mir-unquote-symbol
                      (& (array-ref mir-out.fn-units.slots k).symbol))))
                (if coff?
                  (begin
                    (test.assert-true
                      mir-out.debug.cv-stringtable
                      "Windows MirDebugUnit must enable CodeView stringtable")
                    (test.assert-true
                      mir-out.debug.cv-checksums
                      "Windows MirDebugUnit must enable CodeView checksums")
                    (test.assert-true
                      (> mir-out.debug.files.len 0)
                      "Windows MirDebugUnit must record debug files")
                    (test.assert-true
                      (> mir-out.debug.cv-function-ids.len 0)
                      "Windows MirDebugUnit must record CodeView function IDs")
                    (test.assert-true
                      (not (string.contains (& mir-out.legacy-asm) ".cv_file "))
                      "Windows legacy-asm must omit .cv_file directives")
                    (test.assert-true
                      (not
                        (string.contains (& mir-out.legacy-asm) ".cv_func_id "))
                      "Windows legacy-asm must omit .cv_func_id directives")
                    (test.assert-true
                      (not
                        (string.contains
                          (& mir-out.legacy-asm)
                          ".cv_stringtable"))
                      "Windows legacy-asm must omit .cv_stringtable directives")
                    (test.assert-true
                      (not
                        (string.contains
                          (& mir-out.legacy-asm)
                          ".cv_filechecksums"))
                      "Windows legacy-asm must omit .cv_filechecksums directives"))
                  (begin
                    (test.assert-true
                      (> mir-out.debug.files.len 0)
                      "Linux MirDebugUnit must record debug files")
                    (test.assert-true
                      (not
                        (string.contains (& mir-out.legacy-asm) "    .file "))
                      "Linux legacy-asm must omit module .file directives")
                    (test.assert-true
                      (not
                        (string.contains
                          (& mir-out.legacy-asm)
                          ".macro .tl_dwarf_"))
                      "Linux legacy-asm must omit .macro .tl_dwarf_* definitions")
                    (test.assert-true
                      (not
                        (string.contains
                          (& mir-out.legacy-asm)
                          ".tl_dwarf_unit "))
                      "Linux legacy-asm must omit .tl_dwarf_unit directives")
                    (test.assert-true
                      (not
                        (string.contains
                          (& mir-out.legacy-asm)
                          ".tl_dwarf_type "))
                      "Linux legacy-asm must omit .tl_dwarf_type directives")
                    (test.assert-true
                      (not
                        (string.contains
                          (& mir-out.legacy-asm)
                          ".tl_dwarf_member "))
                      "Linux legacy-asm must omit .tl_dwarf_member directives")
                    (when
                      unoptimized?
                      (test.assert-true
                        (> mir-out.debug.dwarf-primary-file 0)
                        "Linux unoptimized MirDebugUnit must set DWARF primary file")
                      (test.assert-true
                        (> mir-out.debug.dwarf-types.len 0)
                        "Linux unoptimized MirDebugUnit must record DWARF types")
                      (test.assert-true
                        (> mir-out.debug.dwarf-members.len 0)
                        "Linux unoptimized MirDebugUnit must record DWARF members"))))
                ;; Optimized debug functions run on MIR, each with its own record.
                (unless
                  unoptimized?
                  (test.assert-i64-eq
                    mir-out.debug.fns.len
                    (mir_obj.mir-object-unit-function-count (& mir-out))
                    "every optimized debug MIR function carries a debug record"))
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))
                obj.bytes))]
          [(Err _) (io.panic "lower failed in mir debug parity test")])]
      [legacy-bytes : String
        (match (lower.lower-compiler-source-with-request
          "debug_parity.tl"
          (string.copy source)
          (& request))
          [(Ok prog spans owner)
            (let
              [pools (ast.ast-node-pool-reader-context-current)]
              [ps (profile_state.compiler-profile-state-new)]
              [bs
                (be_state.compiler-backend-state-new
                  (ci.intern-compat-state-capture-active))]
              (be_state.compiler-backend-state-set-opt-level! bs level)
              (when
                (and (not coff?) unoptimized?)
                (be_state.compiler-backend-state-set-debug-formals!
                  bs
                  (lower.compiler-lower-state-debug-formals owner)
                  (be_state.CompilerBackendDebugTypes.Graph
                    (lower.compiler-lower-state-debug-type-graph owner))))
              (let
                [txt-out
                  (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
                    bs
                    pools
                    prog
                    target
                    (be_state.CompilerBackendMode.Scalar)
                    spans
                    (not coff?)
                    false
                    ps)
                    [(Ok s) s]
                    [(Err _) (io.panic "legacy debug emit failed")])]
                [obj
                  (unwrap-object
                    (if coff?
                      (windows_asm.assemble-windows-x64-object
                        (& txt-out)
                        false)
                      (linux_asm.assemble-linux-x64-object (& txt-out) false)))]
                (if coff?
                  (begin
                    (test.assert-true
                      (string.contains (& txt-out) ".cv_stringtable")
                      "Legacy Windows text assembly must retain .cv_stringtable")
                    (test.assert-true
                      (string.contains (& txt-out) ".cv_filechecksums")
                      "Legacy Windows text assembly must retain .cv_filechecksums"))
                  (begin
                    (test.assert-true
                      (string.contains (& txt-out) "    .file ")
                      "Legacy Linux text assembly must retain .file")
                    (when
                      unoptimized?
                      (test.assert-true
                        (string.contains (& txt-out) ".tl_dwarf_unit ")
                        "Legacy Linux text assembly must retain .tl_dwarf_unit")
                      (test.assert-true
                        (string.contains (& txt-out) ".tl_dwarf_type ")
                        "Legacy Linux text assembly must retain .tl_dwarf_type"))))
                (lower.compiler-lower-arena-state-release!
                  (lower.compiler-lower-state-arenas owner))
                obj.bytes))]
          [(Err _) (io.panic "lower failed in legacy debug parity test")])]
      ;; -O0 emits every function through legacy text: whole-object byte
      ;; parity. Optimized code lowers functions through MIR, whose code differs from
      ;; legacy, so each MIR function's debug metadata is compared instead
      ;; (`assert-debug-facts-equivalent!`), and on ELF one FDE must cover
      ;; exactly its code.
      (test.assert-i64-eq mir-fns.len mir-count "functions lowered through MIR")
      (if unoptimized?
        (test.assert-true
          (string.eq (& direct-bytes) (& legacy-bytes))
          "End-to-end debug object must match legacy text assembly byte-for-byte")
        (let
          [direct-facts : DebugFacts
            (if coff?
              (coff-debug-facts (& direct-bytes) (& mir-fns))
              (elf-debug-facts (& direct-bytes) (& mir-fns)))]
          [legacy-facts : DebugFacts
            (if coff?
              (coff-debug-facts (& legacy-bytes) (& mir-fns))
              (elf-debug-facts (& legacy-bytes) (& mir-fns)))]
          (assert-debug-facts-equivalent!
            (&mut direct-facts)
            (&mut legacy-facts)
            (& mir-fns))
          (unless coff? (elf-check-fn-frames! (& direct-bytes) (& mir-fns))))))))

(test
  mir-debug-end-to-end-linux-and-windows-parity
  (let
    [src
      "(defstruct Pair
  (left i64)
  (right i64))
(defstruct Node
  (value i64)
  (next (Ptr Node)))
(define (sum-pair [p : Pair] [node : (& Node)]) : i64
  (+ p.left p.right node.value))
(define (main) : i64
  (let
    [leaf (Node 7 (unsafe (int->ptr (cast 0 : u64) : (Ptr Node))))]
    (sum-pair (Pair 10 25) (& leaf))))
"]
    ;; At -O2 only the nonrecursive caller has a frame with no call-free exit.
    [o2-src
      "(define (descend [n : i64]) : i64
  (if (= n 0) 0 (descend (- n 1))))
(define (caller [x : i64]) : i64
  (let [n (descend x)]
    (+ n x)))
(define (main) : i64
  (caller 3))
"]
    ;; The seventh argument forces outgoing stack space. Only the caller
    ;; uses MIR, and its frame pointer has no ordinary register uses.
    [stack-src
      "(define (pick [n : i64] [a : i64] [b : i64] [c : i64] [d : i64] [e : i64] [f : i64]) (:cold) : i64
  (if (= n 0) (+ a (+ b (+ c (+ d (+ e f))))) (+ n (pick (- n 1) b c d e f n))))
(define (caller [x : i64]) (:cold) : i64 (+ (pick x x x x x x x) x))
(define (main) : i64 (caller 3))
"]
    ;; -O1: all but main lower through MIR; `checked` ends in a noreturn call.
    ;; `shifted` guards both counts with a cold abort stub; a COFF object gives
    ;; each function its own section, where one with an abort row stays legacy.
    [o1-src
      "(import stdlib.core_macros)
(defstruct Pair
  (left i64)
  (right i64))
(defstruct Node
  (value i64)
  (next (Ptr Node)))
(define (sum-pair [p : Pair] [node : (& Node)]) : i64
  (+ p.left p.right node.value))
(define (clamp [x : i64] [lo : i64] [hi : i64]) : i64
  (cond
    [(< x lo) lo]
    [(> x hi)
      (- hi 1)]
    [else
      x]))
(define (count-up [n : i64] [step : i64]) : i64
  (let
    [acc : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! acc
        (+ acc (clamp (* i step) 2 40)))
      (+= i 1))
    (if (> acc 100)
      (- acc 100)
      acc)))
(define (die [code : i64]) : never
  (die (+ code 1)))
(define (checked [x : i64] [y : i64]) : i64
  (let
    [a : i64 (clamp x 1 9)]
    [b : i64 (clamp y 2 8)]
    (if (> (+ a b) 0)
      (+ (clamp a b x)
        (* y b))
      (die (* a b)))))
(define (shifted [x : i64] [n : i64]) : i64
  (let
    [hi : i64 (shl x n)]
    (bit-xor hi
      (shr x (+ n 1)))))
(define (main) : i64
  (let
    [leaf (Node 7 (unsafe (int->ptr (cast 0 : u64) : (Ptr Node))))]
    (+
      (sum-pair (Pair 10 25) (& leaf))
      (count-up 9 3)
      (checked 4 5)
      (shifted 6 3))))
"]
    (emit-debug-source-parity!
      (& src)
      (be_state.CompilerBackendTarget.Linux)
      0
      0)
    (emit-debug-source-parity!
      (& src)
      (be_state.CompilerBackendTarget.Windows)
      0
      0)
    (emit-debug-source-parity!
      (& o1-src)
      (be_state.CompilerBackendTarget.Linux)
      1
      6)
    (emit-debug-source-parity!
      (& o1-src)
      (be_state.CompilerBackendTarget.Windows)
      1
      5)
    (emit-debug-source-parity!
      (& o2-src)
      (be_state.CompilerBackendTarget.Linux)
      2
      1)
    (emit-debug-source-parity!
      (& o2-src)
      (be_state.CompilerBackendTarget.Windows)
      2
      1)
    (emit-debug-source-parity!
      (& stack-src)
      (be_state.CompilerBackendTarget.Linux)
      2
      1)
    (emit-debug-source-parity!
      (& stack-src)
      (be_state.CompilerBackendTarget.Windows)
      2
      1)))

;; --- Per-MIR-function line rows, call frame and backtrace-map row ---------
(define (packed-loc [file : i64] [line : i64] [col : i64]) : i64
  (bit-or (shl file 40) (bit-or (shl line 16) col)))

(define (push-rr!
  [b : (&mut mir_obj.MirFnBuilder)]
  [op : i64]
  [cc : i64]
  [dst : i64]
  [src : i64]) : unit
  (mir_obj.mir-fn-builder-push-instr! b op 8 cc dst src 0 0 0 0))

;; `f` (a.tl:7:3): on Linux the debug %rbp frame with a saved %rbx, rows at
;; the prologue and at each add; `ret` closes it.
(define (debug-fn-unit [coff : bool]) : mir_obj.MirObjectUnit
  (let
    [sink (mir_obj.mir-data-sink-new coff false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    [b (mir_obj.mir-fn-builder-new)]
    [rbp : i64 abi.compiler-reg-id-rbp]
    [rbx : i64 abi.compiler-reg-id-rbx]
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "a.tl")
    (when
      coff
      (mir_dbg.mir-debug-sink-set-cv-stringtable! dbg-sink)
      (mir_dbg.mir-debug-sink-push-cv-function-id! dbg-sink 0)
      (mir_dbg.mir-debug-sink-set-cv-checksums! dbg-sink))
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 7 3))
    (unless
      coff
      (push-rr! (&mut b) mir_obj.mir-op-push-r 0 0 rbp)
      (push-rr! (&mut b) mir_obj.mir-op-mov-rr 0 rbp abi.compiler-reg-id-rsp)
      (push-rr! (&mut b) mir_obj.mir-op-push-r 0 0 rbx))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 8 5))
    (push-rr!
      (&mut b)
      mir_obj.mir-op-alu-rr
      mir_obj.mir-alu-add
      abi.compiler-reg-id-rdi
      abi.compiler-reg-id-rsi)
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 9 5))
    (push-rr!
      (&mut b)
      mir_obj.mir-op-alu-rr
      mir_obj.mir-alu-add
      abi.compiler-reg-id-rax
      abi.compiler-reg-id-rdi)
    (unless
      coff
      (push-rr! (&mut b) mir_obj.mir-op-pop-r 0 rbx 0)
      (push-rr! (&mut b) mir_obj.mir-op-pop-r 0 rbp 0))
    (push-rr! (&mut b) mir_obj.mir-op-ret 0 0 0)
    (set!
      b.debug-fn
      (mir_dbg.mir-debug-sink-push-fn!
        dbg-sink
        (& (mir_dbg.MirDebugFn 0 "f" "a.tl" 7 3 (not coff) 0 0))))
    (mir_obj.mir-fn-builder-commit! sink "f" false false 1 (& b))
    (mir_obj.mir-data-sink-finish sink (text_buf.empty))))

(define (assert-line-row!
  [table : (& LineTable)]
  [index : i64]
  [offset : i64]
  [line : i64]
  [col : i64]
  [label : String]) : unit
  (let
    [row : LineRow (array-ref table.rows.slots index)]
    (test.assert-i64-eq
      row.address
      (bit-or (shl 1 32) offset)
      (string.copy (& label)))
    (test.assert-owned-string-eq
      (names.get (& table.files) row.file "?")
      "a.tl"
      (string.copy (& label)))
    (test.assert-i64-eq row.line line (string.copy (& label)))
    (test.assert-i64-eq row.col col label)))

(test
  mir-debug-linux-function-lines-frame-and-backtrace-row
  (let
    [unit-out (debug-fn-unit false)]
    [obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-linux (& unit-out) false))]
    [ref-asm
      ".file 1 \"a.tl\"
.text
.globl f
.type f,@function
f:
    .cfi_startproc
    .loc 1 7 3
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    pushq %rbx
    .cfi_offset %rbx, -24
    .loc 1 8 5
    addq %rsi, %rdi
    .loc 1 9 5
    addq %rdi, %rax
    popq %rbx
    popq %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 8
    ret
.Lf_end:
    .cfi_endproc
    .size f, .-f
    .section tl_backtrace_string_data,\"a\",@progbits
.Lf_name:
    .ascii \"f\"
.Lf_path:
    .ascii \"a.tl\"
    .section tl_backtrace_map_data,\"ao\",@progbits,.text
    .balign 8
    .quad f
    .quad .Lf_end
    .quad .Lf_name
    .quad 1
    .quad .Lf_path
    .quad 4
    .quad 7
    .quad 3
"]
    [ref
      (unwrap-object (linux_asm.assemble-linux-x64-object (& ref-asm) false))]
    [table (decode-line-rows (& obj.bytes) (& (elf-view (& obj.bytes))))]
    (test.assert-i64-eq
      table.rows.len
      3
      "one DWARF row per MIR location change")
    ;; push %rbp (1) + mov (3) + push %rbx (1); addq (3).
    (assert-line-row! (& table) 0 0 7 3 "prologue row at f+0")
    (assert-line-row! (& table) 1 5 8 5 "first body row after the prologue")
    (assert-line-row! (& table) 2 8 9 5 "second body row after addq")
    (test.assert-true
      (string.eq (& obj.bytes) (& ref.bytes))
      "MIR .loc rows, .cfi frame and backtrace row must match reference assembly")))

(define (push-branch!
  [b : (&mut mir_obj.MirFnBuilder)]
  [cc : i64]
  [block : i64]) : unit
  (mir_obj.mir-fn-builder-push-instr! b mir_obj.mir-op-jcc 8 cc 0 0 0 0 0 block))

;; `pop %rbx; pop %rbp` then `ret` or a tail `jmp`.
(define (push-epilogue!
  [b : (&mut mir_obj.MirFnBuilder)]
  [exit : i64]
  [sym : i64]) : unit
  (push-rr! b mir_obj.mir-op-pop-r 0 abi.compiler-reg-id-rbx 0)
  (push-rr! b mir_obj.mir-op-pop-r 0 abi.compiler-reg-id-rbp 0)
  (mir_obj.mir-fn-builder-push-instr! b exit 8 0 0 0 0 0 0 sym))

;; `f` (a.tl:7:3) on Linux: the debug %rbp frame with a saved %rbx, two
;; duplicated `ret` tails, body blocks after each epilogue, a tail-call
;; epilogue and a noreturn end without one.
(define (multi-exit-fn-unit) : mir_obj.MirObjectUnit
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    [b (mir_obj.mir-fn-builder-new)]
    [g : i64 (mir_obj.mir-fn-builder-intern-sym! (&mut b) "g")]
    [h : i64 (mir_obj.mir-fn-builder-intern-sym! (&mut b) "h")]
    [rax : i64 abi.compiler-reg-id-rax]
    [rbp : i64 abi.compiler-reg-id-rbp]
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "a.tl")
    ;; 0: prologue, then branch past the first return.
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 7 3))
    (push-rr! (&mut b) mir_obj.mir-op-push-r 0 0 rbp)
    (push-rr! (&mut b) mir_obj.mir-op-mov-rr 0 rbp abi.compiler-reg-id-rsp)
    (push-rr! (&mut b) mir_obj.mir-op-push-r 0 0 abi.compiler-reg-id-rbx)
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 8 5))
    (push-rr!
      (&mut b)
      mir_obj.mir-op-alu-rr
      mir_obj.mir-alu-add
      rax
      abi.compiler-reg-id-rdi)
    (push-branch! (&mut b) 5 2)
    ;; 1: the first `ret` tail.
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (push-epilogue! (&mut b) mir_obj.mir-op-ret 0)
    ;; 2: framed again after the first epilogue.
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 9 5))
    (push-rr!
      (&mut b)
      mir_obj.mir-op-alu-rr
      mir_obj.mir-alu-add
      rax
      abi.compiler-reg-id-rsi)
    (push-branch! (&mut b) 4 4)
    ;; 3: the duplicated `ret` tail.
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (push-epilogue! (&mut b) mir_obj.mir-op-ret 0)
    ;; 4: framed again; the tail call `pop %rbp; jmp g`.
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 10 5))
    (push-rr!
      (&mut b)
      mir_obj.mir-op-alu-rr
      mir_obj.mir-alu-add
      rax
      abi.compiler-reg-id-rdx)
    (push-branch! (&mut b) 5 6)
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (push-epilogue! (&mut b) mir_obj.mir-op-jmp-sym g)
    ;; 6: framed again; a noreturn call ends the function.
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 11 5))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-call-sym
      8
      0
      0
      0
      0
      0
      0
      h)
    (set!
      b.debug-fn
      (mir_dbg.mir-debug-sink-push-fn!
        dbg-sink
        (& (mir_dbg.MirDebugFn 0 "f" "a.tl" 7 3 true 0 0))))
    (mir_obj.mir-fn-builder-commit! sink "f" false false 1 (& b))
    (mir_obj.mir-data-sink-finish sink (text_buf.empty))))

(test
  mir-debug-linux-function-multi-exit-frame
  (let
    [unit-out (multi-exit-fn-unit)]
    [obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-linux (& unit-out) false))]
    [ref-asm
      ".file 1 \"a.tl\"
.text
.globl f
.type f,@function
f:
    .cfi_startproc
    .loc 1 7 3
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    pushq %rbx
    .cfi_offset %rbx, -24
    .loc 1 8 5
    addq %rdi, %rax
    jne .Lb2
    popq %rbx
    popq %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 8
    ret
.Lb2:
    .cfi_def_cfa_register %rbp
    .cfi_def_cfa_offset 16
    .loc 1 9 5
    addq %rsi, %rax
    je .Lb4
    popq %rbx
    popq %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 8
    ret
.Lb4:
    .cfi_def_cfa_register %rbp
    .cfi_def_cfa_offset 16
    .loc 1 10 5
    addq %rdx, %rax
    jne .Lb6
    popq %rbx
    popq %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 8
    jmp g
.Lb6:
    .cfi_def_cfa_register %rbp
    .cfi_def_cfa_offset 16
    .loc 1 11 5
    call h
.Lf_end:
    .cfi_endproc
    .size f, .-f
    .section tl_backtrace_string_data,\"a\",@progbits
.Lf_name:
    .ascii \"f\"
.Lf_path:
    .ascii \"a.tl\"
    .section tl_backtrace_map_data,\"ao\",@progbits,.text
    .balign 8
    .quad f
    .quad .Lf_end
    .quad .Lf_name
    .quad 1
    .quad .Lf_path
    .quad 4
    .quad 7
    .quad 3
"]
    [ref
      (unwrap-object (linux_asm.assemble-linux-x64-object (& ref-asm) false))]
    ;; The text assembler records the relaxable `jmp g` fixup after `call
    ;; h`, so `.rela.text` order differs; every other section matches.
    [sections : (Array String 6)
      (array
        ".text"
        ".eh_frame"
        ".rela.eh_frame"
        ".debug_line"
        "tl_backtrace_map_data"
        ".relatl_backtrace_map_data")]
    (for [name (& sections)]
      (test.assert-owned-string-eq
        (elf-section-bytes (& obj.bytes) name)
        (elf-section-bytes (& ref.bytes) name)
        (str_cat.str-cat
          "MIR "
          (string.copy name)
          " across ret tails, re-framed blocks, a tail call and a noreturn end must match reference assembly")))))

;; `f` (a.tl:7:3) on Linux, its %rbp frame and %rbx saved: three copies of
;; one return, each behind the `jcc` that skips it, then a noreturn end.
;; `merge-tails!` folds the first two into the third.
(define (merged-exit-fn-unit) : mir_obj.MirObjectUnit
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [dbg-sink (mir_obj.mir-data-sink-debug sink)]
    [b (mir_obj.mir-fn-builder-new)]
    [h : i64 (mir_obj.mir-fn-builder-intern-sym! (&mut b) "h")]
    [ends (mir_leaf.tail-ends-new)]
    [srcs : (Array i64 3)
      (array
        abi.compiler-reg-id-rdi
        abi.compiler-reg-id-rsi
        abi.compiler-reg-id-rdx)]
    (mir_dbg.mir-debug-sink-push-file! dbg-sink "a.tl")
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 7 3))
    (push-rr! (&mut b) mir_obj.mir-op-push-r 0 0 abi.compiler-reg-id-rbp)
    (push-rr!
      (&mut b)
      mir_obj.mir-op-mov-rr
      0
      abi.compiler-reg-id-rbp
      abi.compiler-reg-id-rsp)
    (push-rr! (&mut b) mir_obj.mir-op-push-r 0 0 abi.compiler-reg-id-rbx)
    (for [k (iterator.range 0 3)]
      ;; Block 2k: a framed body.
      (when (> k 0) (mir_obj.mir-fn-builder-begin-block! (&mut b)))
      (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 (+ 8 k) 5))
      (push-rr!
        (&mut b)
        mir_obj.mir-op-alu-rr
        mir_obj.mir-alu-add
        abi.compiler-reg-id-rax
        (array-ref srcs k))
      (push-branch! (&mut b) 5 (+ (* 2 k) 2))
      ;; Block 2k + 1: `mov %rbx, %rax`, the epilogue and `ret`.
      (mir_obj.mir-fn-builder-begin-block! (&mut b))
      (ints.push-ref! (&mut ends.lo) b.instrs.len)
      (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 (+ 20 k) 7))
      (push-rr!
        (&mut b)
        mir_obj.mir-op-mov-rr
        0
        abi.compiler-reg-id-rax
        abi.compiler-reg-id-rbx)
      (push-epilogue! (&mut b) mir_obj.mir-op-ret 0)
      (ints.push-ref! (&mut ends.at) (- b.instrs.len 1)))
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-note-loc! (&mut b) (packed-loc 1 11 5))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-call-sym
      8
      0
      0
      0
      0
      0
      0
      h)
    (mir_leaf.merge-tails! (&mut b) (& ends) false)
    (set!
      b.debug-fn
      (mir_dbg.mir-debug-sink-push-fn!
        dbg-sink
        (& (mir_dbg.MirDebugFn 0 "f" "a.tl" 7 3 true 0 0))))
    (mir_obj.mir-fn-builder-commit! sink "f" false false 1 (& b))
    (mir_obj.mir-data-sink-finish sink (text_buf.empty))))

(test
  mir-debug-linux-function-merged-exit-frame
  ;; A dropped copy takes its call-frame and line rows along: the body runs on
  ;; framed, and only the kept `ret` is followed by a re-framed block.
  (let
    [unit-out (merged-exit-fn-unit)]
    [obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-linux (& unit-out) false))]
    [ref-asm
      ".file 1 \"a.tl\"
.text
.globl f
.type f,@function
f:
    .cfi_startproc
    .loc 1 7 3
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    pushq %rbx
    .cfi_offset %rbx, -24
    .loc 1 8 5
    addq %rdi, %rax
    je .Lkept
    .loc 1 9 5
    addq %rsi, %rax
    je .Lkept
    .loc 1 10 5
    addq %rdx, %rax
    jne .Lb6
.Lkept:
    .loc 1 22 7
    movq %rbx, %rax
    popq %rbx
    popq %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 8
    ret
.Lb6:
    .cfi_def_cfa_register %rbp
    .cfi_def_cfa_offset 16
    .loc 1 11 5
    call h
    .cfi_endproc
    .size f, .-f
"]
    [ref
      (unwrap-object (linux_asm.assemble-linux-x64-object (& ref-asm) false))]
    [sections : (Array String 4)
      (array ".text" ".eh_frame" ".rela.eh_frame" ".debug_line")]
    (for [name (& sections)]
      (test.assert-owned-string-eq
        (elf-section-bytes (& obj.bytes) name)
        (elf-section-bytes (& ref.bytes) name)
        (str_cat.str-cat
          "MIR "
          (string.copy name)
          " after tail merging must match reference assembly")))))

(test
  mir-debug-windows-function-codeview-lines-and-backtrace-row
  (let
    [unit-out (debug-fn-unit true)]
    [obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-windows (& unit-out) false))]
    [ref-asm
      ".section .debug$S,\"dr\"
.long 4
.cv_stringtable
.cv_file 1 \"a.tl\"
.cv_func_id 0
.text
.globl f
f:
    .cv_loc 0 1 8 5
    addq %rsi, %rdi
    .cv_loc 0 1 9 5
    addq %rdi, %rax
    ret
.Lf_end:
    .section .rdata$TLBSM,\"dr\"
.Lf_name:
    .ascii \"f\"
.Lf_path:
    .ascii \"a.tl\"
    .section .rdata$TLBTM,\"dr\"
    .balign 8
    .quad f
    .quad .Lf_end
    .quad .Lf_name
    .quad 1
    .quad .Lf_path
    .quad 4
    .quad 7
    .quad 3
    .section .debug$S,\"dr\"
    .cv_linetable 0, f, .Lf_end
    .cv_filechecksums
"]
    [ref
      (unwrap-object
        (windows_asm.assemble-windows-x64-object (& ref-asm) false))]
    [bytes (& obj.bytes)]
    [section : i64 -1]
    (for [i (iterator.range 0 (layout.compiler-object-layout-u16-at bytes 2))]
      (when
        (string.is-string-prefix-at bytes ".debug$S" (+ 20 (* i 40)))
        (set! section (+ 20 (* i 40)))))
    (test.assert-true (>= section 0) "MIR COFF object has .debug$S")
    (let
      [start (layout.compiler-object-layout-u32-at bytes (+ section 20))]
      [size (layout.compiler-object-layout-u32-at bytes (+ section 16))]
      [tables : ints.Vec (cv-subsections bytes start size 0xf2)]
      [lines : i64 (array-ref tables.slots 0)]
      (test.assert-i64-eq tables.len 1 "MIR function has a CodeView line table")
      ;; F2: code offset, segment, flags, code size, then one file block.
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at bytes (+ lines 16))
        7
        "line table covers both addq and ret")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at bytes (+ lines 24))
        2
        "two CodeView line rows")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at bytes (+ lines 32))
        0
        "first row at f+0")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at bytes (+ lines 36))
        8
        "first row line")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at bytes (+ lines 40))
        3
        "second row after addq")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at bytes (+ lines 44))
        9
        "second row line"))
    (test.assert-true
      (string.eq (& obj.bytes) (& ref.bytes))
      "MIR .cv_loc rows, line table and backtrace row must match reference assembly")))