;; compiler_x64_mir_debug_tests.tl - Direct module-level DWARF & CodeView
;; metadata parity and legacy text-directive omission tests (#7055).
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_ast_types as ast)
(import compiler_backend as backend)
(import compiler_backend_state as be_state)
(import compiler_intern as ci)
(import compiler_lower as lower)
(import compiler_object_archive as archive)
(import compiler_profile_state as profile_state)
(import compiler_x64_mir_debug as mir_dbg)
(import compiler_x64_mir_object as mir_obj)
(import stdlib.io)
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
      (test.assert-true
        (string.eq (& direct-bytes) (& legacy-bytes))
        "End-to-end debug object must match legacy text assembly byte-for-byte"))))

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