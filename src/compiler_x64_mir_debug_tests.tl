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
(import compiler_x64_mir_object as mir_obj)
(import linker_elf_object_reader as elf_reader)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.text_buf)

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

(define (emit-debug-source-parity!
  [source : (& str)]
  [target : be_state.CompilerBackendTarget]
  [unoptimized? : bool]) : unit
  (let
    [coff? : bool (be_state.compiler-backend-target-coff? target)]
    [request : lower.CompilerLowerRequest
      (lower.compiler-lower-request
        (backend.compiler-backend-lower-mode-for-target
          target
          (be_state.CompilerBackendMode.Scalar)))]
    (set! request.executable true)
    (set! request.debug-info true)
    (let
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
              (be_state.compiler-backend-state-set-opt-level!
                bs
                (if unoptimized?
                  0
                  1))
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
                ;; -O1 debug functions run on MIR, each with its own record.
                (unless
                  unoptimized?
                  (test.assert-true
                    (> (mir_obj.mir-object-unit-function-count (& mir-out)) 0)
                    "-O1 debug build must lower functions through MIR")
                  (test.assert-i64-eq
                    mir-out.debug.fns.len
                    (mir_obj.mir-object-unit-function-count (& mir-out))
                    "every -O1 debug MIR function carries a debug record"))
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
              (be_state.compiler-backend-state-set-opt-level!
                bs
                (if unoptimized?
                  0
                  1))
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
      ;; Optimized debug builds lower functions through MIR, whose line rows
      ;; are checked against reference assembly above, so only -O0 (all
      ;; legacy functions) keeps whole-object byte parity.
      (when
        unoptimized?
        (test.assert-true
          (string.eq (& direct-bytes) (& legacy-bytes))
          "End-to-end debug object must match legacy text assembly byte-for-byte")))))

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
    (emit-debug-source-parity!
      (& src)
      (be_state.CompilerBackendTarget.Linux)
      true)
    (emit-debug-source-parity!
      (& src)
      (be_state.CompilerBackendTarget.Linux)
      false)
    (emit-debug-source-parity!
      (& src)
      (be_state.CompilerBackendTarget.Windows)
      true)))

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
    (mir_obj.mir-fn-builder-commit! sink "f" false 1 (& b))
    (mir_obj.mir-data-sink-finish sink (text_buf.empty))))

(define (elf-section-offset [obj : (& str)] [wanted : (& str)]) : i64
  (let
    [bytes (buf.to-array (buf.from-string (string.copy obj)))]
    [request
      (elf_reader.ElfReadRequest
        (elf_reader.ElfIdentity 1 2)
        (elf_reader.default-limits))]
    (match (elf_reader.read-object (& bytes) (& request))
      [(ReadFailed _) (io.panic "ELF reader rejected MIR debug object")]
      [(ReadObject parsed)
        (for [i (iterator.range 0 (array-length parsed.sections))]
          (let
            [name (array-ref parsed.sections i).name]
            (when
              (string.eq
                (& (string.substring obj name.offset name.size))
                wanted)
              (return (cast (array-ref parsed.sections i).file-offset : i64)))))])
    (io.panic "missing ELF section")))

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

;; Decode the (address, line) rows of a DWARF 3 `.debug_line` program with
;; the standard opcodes the assembler writes, as `address << 32 | line`.
(define (decode-line-rows [obj : (& str)]) : (__tl_dyn-array i64)
  (let
    [base : i64 (elf-section-offset obj ".debug_line")]
    [end : i64 (+ base (+ 4 (layout.compiler-object-layout-u32-at obj base)))]
    [at : i64
      (+ base (+ 10 (layout.compiler-object-layout-u32-at obj (+ base 6))))]
    [rows : (__tl_dyn-array i64) (__tl_make-array i64 16)]
    [n : i64 0]
    [address : i64 0]
    [line : i64 1]
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at obj (+ base 4))
      3
      "MIR line table is DWARF 3")
    (while (< at end)
      (let
        [op (layout.compiler-object-layout-u8-at obj at)]
        (+= at 1)
        (cond
          [(= op 0)
            (let
              [len : i64 (uleb obj (&mut at))]
              [sub (layout.compiler-object-layout-u8-at obj at)]
              (when (= sub 1) (set! address 0) (set! line 1))
              (+= at len))]
          [(= op 1)
            (set! (array-ref rows n) (bit-or (shl address 32) line))
            (+= n 1)]
          [(= op 2) (+= address (uleb obj (&mut at)))]
          [(= op 3) (+= line (sleb obj (&mut at)))]
          [(or (= op 4) (= op 5))
            (uleb obj (&mut at))
            unit]
          [(= op 10) unit]
          [else (io.panic "unexpected DWARF line opcode")])))
    (let
      [out : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      (for [i (iterator.range 0 n)]
        (set! (array-ref out i) (array-ref rows i)))
      out)))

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
    [rows (decode-line-rows (& obj.bytes))]
    (test.assert-i64-eq
      (array-length rows)
      3
      "one DWARF row per MIR location change")
    ;; push %rbp (1) + mov (3) + push %rbx (1); addq (3).
    (test.assert-i64-eq (array-ref rows 0) 7 "prologue row at f+0")
    (test.assert-i64-eq
      (array-ref rows 1)
      (bit-or (shl 5 32) 8)
      "first body row after the prologue")
    (test.assert-i64-eq
      (array-ref rows 2)
      (bit-or (shl 8 32) 9)
      "second body row after addq")
    (test.assert-true
      (string.eq (& obj.bytes) (& ref.bytes))
      "MIR .loc rows, .cfi frame and backtrace row must match reference assembly")))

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
      [at : i64 (+ start 4)]
      [lines : i64 -1]
      (while (< at (+ start size))
        (when
          (= (layout.compiler-object-layout-u32-at bytes at) 0xf2)
          (set! lines at))
        (set!
          at
          (+
            at
            (+
              8
              (bit-and
                (+ (layout.compiler-object-layout-u32-at bytes (+ at 4)) 3)
                -4)))))
      (test.assert-true (>= lines 0) "MIR function has a CodeView line table")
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