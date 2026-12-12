;; compiler_x64_mir_object_tests.tl - Direct binary static data and ELF64/COFF64
;; parity tests for MirObjectUnit (#11277/#7055).
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_ast_types as ast)
(import compiler_backend as backend)
(import compiler_backend_runtime_prune as runtime_prune)
(import compiler_backend_state as be_state)
(import compiler_intern as ci)
(import compiler_lower as lower)
(import compiler_object_archive as archive)
(import compiler_profile_state as profile_state)
(import compiler_linux_asm_layout as asm_layout)
(import compiler_linux_asm_reader as reader)
(import compiler_linux_asm_symbols as sym)
(import compiler_x64_mir_leaf as mir_leaf)
(import compiler_x64_mir_object as mir_obj)
(import compiler_x64_mir_shrink as mir_shrink)
(import linker_elf_object_reader as elf_reader)
(import stdlib.byte_buf as buf)
(import stdlib.byte_buf_core as buf_core)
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

(define (make-nasty-string) : String
  (let
    [b (buf_core.byte-buf-builder-new)]
    (buf_core.byte-buf-builder-push (&mut b) (cast 65 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 10 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 9 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 34 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 92 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 0 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 255 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 90 : u8))
    (buf_core.byte-buf-builder-finish-string (& b))))

(define (make-blob-bytes) : String
  (let
    [b (buf_core.byte-buf-builder-new)]
    (buf_core.byte-buf-builder-push (&mut b) (cast 0 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 1 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 127 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 128 : u8))
    (buf_core.byte-buf-builder-push (&mut b) (cast 255 : u8))
    (buf_core.byte-buf-builder-finish-string (& b))))

(define (build-shared-parity-sink [coff? : bool]) : mir_obj.MirObjectUnit
  (let
    [sink (mir_obj.mir-data-sink-new coff? false)]
    [nasty (make-nasty-string)]
    [blob (make-blob-bytes)]
    [data-sec (mir_obj.MirSectionSpec.Data)]
    [rodata-sec (mir_obj.MirSectionSpec.Rodata)]
    [no-sec (mir_obj.MirSectionSpec.NoSection)]
    ;; 1. Globals in .data and .comm
    (let
      [u0 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-global! sink "g_init")
      (mir_obj.mir-data-sink-push-label! sink "g_init")
      (mir_obj.mir-data-sink-push-word-const! sink 42 8)
      (mir_obj.mir-data-sink-push-label! sink "g_priv")
      (unless coff? (mir_obj.mir-data-sink-push-type-object! sink "g_priv"))
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_str_0" 0 8)
      (mir_obj.mir-data-sink-push-word-const! sink 8 8)
      ;; StaticArray with raw bytes + string reloc + align 8
      (mir_obj.mir-data-sink-push-global! sink "g_arr")
      (mir_obj.mir-data-sink-push-label! sink "g_arr")
      (mir_obj.mir-data-sink-push-word-symbol!
        sink
        ".L_tl_array_data_g_arr"
        0
        8)
      (mir_obj.mir-data-sink-push-label! sink ".L_tl_array_data_g_arr")
      (let
        [r0 (mir_obj.mir-data-sink-append-raw-str! sink (& blob))]
        (mir_obj.mir-data-sink-push-bytes! sink r0 5))
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_str_alias" 0 8)
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-end-unit! sink (& data-sec) 0 u0))
    ;; .comm global
    (let
      [uc (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-global! sink "g_comm")
      (mir_obj.mir-data-sink-push-common! sink "g_comm" 24 8)
      (mir_obj.mir-data-sink-end-unit! sink (& no-sec) 0 uc))
    ;; 2. Byte blobs (non-empty + empty) in .data
    (let
      [ub (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_bytes_0")
      (let
        [rb (mir_obj.mir-data-sink-append-raw-str! sink (& blob))]
        (mir_obj.mir-data-sink-push-bytes! sink rb 5))
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_bytes_fat_0")
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_bytes_0" 0 8)
      (mir_obj.mir-data-sink-push-word-const! sink 5 8)
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_bytes_empty")
      (mir_obj.mir-data-sink-push-word-const! sink 0 1)
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_bytes_fat_empty")
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_bytes_empty" 0 8)
      (mir_obj.mir-data-sink-push-word-const! sink 0 8)
      (mir_obj.mir-data-sink-end-unit! sink (& data-sec) 0 ub))
    ;; 3. String literal with escapes/NULs + interior alias in .rodata/.rdata
    (let
      [us (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-label! sink ".L_str_0")
      (mir_obj.mir-data-sink-push-alias! sink ".L_str_alias" ".L_str_0" 3)
      (let
        [rs (mir_obj.mir-data-sink-append-raw-str! sink (& nasty))]
        (mir_obj.mir-data-sink-push-bytes! sink rs 8))
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 2 us))
    ;; 4. String descriptor {ptr, len} in .rodata/.rdata
    (let
      [ud (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_str_desc_0")
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_str_0" 0 8)
      (mir_obj.mir-data-sink-push-word-const! sink 8 8)
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 1 ud))
    ;; 5. Floats (f64 + f32 + sign bits) in .rodata/.rdata
    (let
      [uf (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_f64_0")
      (mir_obj.mir-data-sink-push-word-const! sink 4614256656552045848 8)
      (mir_obj.mir-data-sink-push-align! sink 4)
      (mir_obj.mir-data-sink-push-label! sink ".L_f32_0")
      (mir_obj.mir-data-sink-push-word-const! sink 1078530011 4)
      (mir_obj.mir-data-sink-push-align! sink 16)
      (mir_obj.mir-data-sink-push-label! sink ".L_f64_sign")
      (mir_obj.mir-data-sink-push-word-const! sink (shl (cast 1 : i64) 63) 8)
      (mir_obj.mir-data-sink-push-word-const! sink 0 8)
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 0 uf))
    (mir_obj.mir-data-sink-finish
      sink
      (text_buf.append
        (text_buf.empty)
        ".text
    .globl entry_fn
entry_fn:
    leaq .L_str_desc_0(%rip), %rax
    leaq .L_bytes_fat_0(%rip), %rcx
    movsd .L_f64_0(%rip), %xmm0
    movss .L_f32_0(%rip), %xmm1
    xorpd .L_f64_sign(%rip), %xmm0
    movq g_init(%rip), %rdx
    movq g_comm(%rip), %rsi
    ret
"))))

(test
  mir-object-linux-elf64-static-data-byte-parity
  (let
    [unit-out (build-shared-parity-sink false)]
    [legacy-text
      ".text
    .globl entry_fn
entry_fn:
    leaq .L_str_desc_0(%rip), %rax
    leaq .L_bytes_fat_0(%rip), %rcx
    movsd .L_f64_0(%rip), %xmm0
    movss .L_f32_0(%rip), %xmm1
    xorpd .L_f64_sign(%rip), %xmm0
    movq g_init(%rip), %rdx
    movq g_comm(%rip), %rsi
    ret
    .data
    .balign 8
    .globl g_init
g_init:
    .quad 42
g_priv:
    .type g_priv, @object
    .quad .L_str_0
    .quad 8
    .globl g_arr
g_arr:
    .quad .L_tl_array_data_g_arr
.L_tl_array_data_g_arr:
    .byte 0,1,127,128,255
    .quad .L_str_alias
    .balign 8
    .globl g_comm
    .comm g_comm, 24, 8
    .data
    .balign 8
.L_bytes_0:
    .byte 0,1,127,128,255
    .balign 8
.L_bytes_fat_0:
    .quad .L_bytes_0
    .quad 5
    .balign 8
.L_bytes_empty:
    .byte 0
    .balign 8
.L_bytes_fat_empty:
    .quad .L_bytes_empty
    .quad 0
    .section .rodata
.L_str_0:
    .set .L_str_alias, .L_str_0 + 3
    .ascii \"A\\n\\t\\\"\\\\\\000\\377Z\"
    .balign 8
.L_str_desc_0:
    .quad .L_str_0
    .quad 8
    .balign 8
.L_f64_0:
    .quad 4614256656552045848
    .balign 4
.L_f32_0:
    .long 1078530011
    .balign 16
.L_f64_sign:
    .quad 0x8000000000000000
    .quad 0
"]
    [direct
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-linux (& unit-out) false))]
    [legacy
      (unwrap-object
        (linux_asm.assemble-linux-x64-object (& legacy-text) false))]
    [direct-ar
      (unwrap-object (mir_obj.mir-object-unit-assemble-linux (& unit-out) true))]
    [legacy-ar
      (unwrap-object (linux_asm.assemble-linux-x64-object (& legacy-text) true))]
    (test.assert-true
      (string.eq (& direct.bytes) (& legacy.bytes))
      "Linux ELF64 direct static data object must match legacy text assembly byte-for-byte")
    (test.assert-true
      (string.eq (& direct-ar.bytes) (& legacy-ar.bytes))
      "Linux ELF64 archive direct object must match legacy text assembly byte-for-byte")
    (test.assert-i64-eq
      direct-ar.exports.symbols.len
      legacy-ar.exports.symbols.len
      "Linux ELF64 archive export count must match")))

(test
  mir-object-windows-coff64-static-data-byte-parity
  (let
    [unit-out (build-shared-parity-sink true)]
    [legacy-text
      ".text
    .globl entry_fn
entry_fn:
    leaq .L_str_desc_0(%rip), %rax
    leaq .L_bytes_fat_0(%rip), %rcx
    movsd .L_f64_0(%rip), %xmm0
    movss .L_f32_0(%rip), %xmm1
    xorpd .L_f64_sign(%rip), %xmm0
    movq g_init(%rip), %rdx
    movq g_comm(%rip), %rsi
    ret
    .section .data,\"dw\"
    .balign 8
    .globl g_init
g_init:
    .quad 42
g_priv:
    .quad .L_str_0
    .quad 8
    .globl g_arr
g_arr:
    .quad .L_tl_array_data_g_arr
.L_tl_array_data_g_arr:
    .byte 0,1,127,128,255
    .quad .L_str_alias
    .balign 8
    .globl g_comm
    .comm g_comm, 24, 3
    .section .data,\"dw\"
    .balign 8
.L_bytes_0:
    .byte 0,1,127,128,255
    .balign 8
.L_bytes_fat_0:
    .quad .L_bytes_0
    .quad 5
    .balign 8
.L_bytes_empty:
    .byte 0
    .balign 8
.L_bytes_fat_empty:
    .quad .L_bytes_empty
    .quad 0
    .section .rdata,\"dr\"
.L_str_0:
    .set .L_str_alias, .L_str_0 + 3
    .ascii \"A\\n\\t\\\"\\\\\\000\\377Z\"
    .balign 8
.L_str_desc_0:
    .quad .L_str_0
    .quad 8
    .balign 8
.L_f64_0:
    .quad 4614256656552045848
    .balign 4
.L_f32_0:
    .long 1078530011
    .balign 16
.L_f64_sign:
    .quad 0x8000000000000000
    .quad 0
"]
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
      "Windows COFF64 direct static data object must match legacy text assembly byte-for-byte")
    (test.assert-true
      (string.eq (& direct-ar.bytes) (& legacy-ar.bytes))
      "Windows COFF64 archive direct object must match legacy text assembly byte-for-byte")
    (test.assert-i64-eq
      direct-ar.exports.symbols.len
      legacy-ar.exports.symbols.len
      "Windows COFF64 archive export count must match")))

(test
  mir-object-sectioned-elf-and-comdat-coff-parity
  ;; ELF library sectioned rodata/data/bss
  (let
    [elf-sink (mir_obj.mir-data-sink-new false false)]
    (let
      [u1 (mir_obj.mir-data-sink-begin-unit elf-sink)]
      (mir_obj.mir-data-sink-push-align! elf-sink 8)
      (mir_obj.mir-data-sink-push-type-object! elf-sink "priv_ro")
      (mir_obj.mir-data-sink-push-label! elf-sink "priv_ro")
      (mir_obj.mir-data-sink-push-word-const! elf-sink 7 8)
      (let
        [sec (mir_obj.MirSectionSpec.ElfSectionedRodata "priv_ro")]
        (mir_obj.mir-data-sink-end-unit! elf-sink (& sec) 0 u1)))
    (let
      [u2 (mir_obj.mir-data-sink-begin-unit elf-sink)]
      (mir_obj.mir-data-sink-push-align! elf-sink 8)
      (mir_obj.mir-data-sink-push-global! elf-sink "pub_data")
      (mir_obj.mir-data-sink-push-label! elf-sink "pub_data")
      (mir_obj.mir-data-sink-push-word-const! elf-sink 99 8)
      (let
        [sec (mir_obj.MirSectionSpec.ElfSectionedData "pub_data")]
        (mir_obj.mir-data-sink-end-unit! elf-sink (& sec) 0 u2)))
    (let
      [u3 (mir_obj.mir-data-sink-begin-unit elf-sink)]
      (mir_obj.mir-data-sink-push-align! elf-sink 16)
      (mir_obj.mir-data-sink-push-global! elf-sink "pub_bss")
      (mir_obj.mir-data-sink-push-label! elf-sink "pub_bss")
      (mir_obj.mir-data-sink-push-zero! elf-sink 32)
      (let
        [sec (mir_obj.MirSectionSpec.ElfSectionedBss "pub_bss")]
        (mir_obj.mir-data-sink-end-unit! elf-sink (& sec) 0 u3)))
    (let
      [elf-unit (mir_obj.mir-data-sink-finish elf-sink (text_buf.empty))]
      [elf-legacy
        ".section \".rodata.priv_ro\",\"a\",@progbits
    .balign 8
    .type priv_ro,@object
priv_ro:
    .quad 7
.section \".data.pub_data\",\"aw\",@progbits
    .balign 8
    .globl pub_data
pub_data:
    .quad 99
.section \".bss.pub_bss\",\"aw\",@nobits
    .balign 16
    .globl pub_bss
pub_bss:
    .zero 32
"]
      [direct
        (unwrap-object
          (mir_obj.mir-object-unit-assemble-linux (& elf-unit) true))]
      [legacy
        (unwrap-object
          (linux_asm.assemble-linux-x64-object (& elf-legacy) true))]
      (test.assert-true
        (string.eq (& direct.bytes) (& legacy.bytes))
        "ELF sectioned rodata/data/bss must match legacy assembly byte-for-byte")))
  ;; Windows COFF COMDAT one_only rdata/data/bss
  (let
    [coff-sink (mir_obj.mir-data-sink-new true false)]
    (let
      [u1 (mir_obj.mir-data-sink-begin-unit coff-sink)]
      (mir_obj.mir-data-sink-push-align! coff-sink 8)
      (mir_obj.mir-data-sink-push-label! coff-sink "priv_ro")
      (mir_obj.mir-data-sink-push-word-const! coff-sink 7 8)
      (let
        [sec (mir_obj.MirSectionSpec.CoffComdatRdata "priv_ro")]
        (mir_obj.mir-data-sink-end-unit! coff-sink (& sec) 0 u1)))
    (let
      [u2 (mir_obj.mir-data-sink-begin-unit coff-sink)]
      (mir_obj.mir-data-sink-push-align! coff-sink 8)
      (mir_obj.mir-data-sink-push-global! coff-sink "pub_data")
      (mir_obj.mir-data-sink-push-label! coff-sink "pub_data")
      (mir_obj.mir-data-sink-push-word-const! coff-sink 99 8)
      (let
        [sec (mir_obj.MirSectionSpec.CoffComdatData "pub_data")]
        (mir_obj.mir-data-sink-end-unit! coff-sink (& sec) 0 u2)))
    (let
      [u3 (mir_obj.mir-data-sink-begin-unit coff-sink)]
      (mir_obj.mir-data-sink-push-align! coff-sink 16)
      (mir_obj.mir-data-sink-push-global! coff-sink "pub_bss")
      (mir_obj.mir-data-sink-push-label! coff-sink "pub_bss")
      (mir_obj.mir-data-sink-push-zero! coff-sink 32)
      (let
        [sec (mir_obj.MirSectionSpec.CoffComdatBss "pub_bss")]
        (mir_obj.mir-data-sink-end-unit! coff-sink (& sec) 0 u3)))
    (let
      [coff-unit (mir_obj.mir-data-sink-finish coff-sink (text_buf.empty))]
      [coff-legacy
        ".section .rdata,\"dr\",one_only,priv_ro
    .balign 8
priv_ro:
    .quad 7
.section .data,\"dw\",one_only,pub_data
    .balign 8
    .globl pub_data
pub_data:
    .quad 99
.section .bss,\"bw\",one_only,pub_bss
    .balign 16
    .globl pub_bss
pub_bss:
    .zero 32
"]
      [direct
        (unwrap-object
          (mir_obj.mir-object-unit-assemble-windows (& coff-unit) true))]
      [legacy
        (unwrap-object
          (windows_asm.assemble-windows-x64-object (& coff-legacy) true))]
      (test.assert-true
        (string.eq (& direct.bytes) (& legacy.bytes))
        "Windows COFF COMDAT rdata/data/bss must match legacy assembly byte-for-byte"))))

(define (build-prune-test-unit [prune? : bool]) : mir_obj.MirObjectUnit
  (let
    [sink (mir_obj.mir-data-sink-new false prune?)]
    [data-sec (mir_obj.MirSectionSpec.Data)]
    [rodata-sec (mir_obj.MirSectionSpec.Rodata)]
    ;; Root global referencing .L_str_from_global
    (let
      [ug (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-global! sink "root_g")
      (mir_obj.mir-data-sink-push-label! sink "root_g")
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_str_from_global" 0 8)
      (mir_obj.mir-data-sink-end-unit! sink (& data-sec) 0 ug))
    ;; Tier 1 optional descriptors: one live, one dead
    (let
      [ud1 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_str_desc_live")
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_str_from_desc" 0 8)
      (mir_obj.mir-data-sink-push-word-const! sink 12 8)
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 1 ud1))
    (let
      [ud2 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-align! sink 8)
      (mir_obj.mir-data-sink-push-label! sink ".L_str_desc_dead")
      (mir_obj.mir-data-sink-push-word-symbol! sink ".L_str_only_dead_desc" 0 8)
      (mir_obj.mir-data-sink-push-word-const! sink 22 8)
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 1 ud2))
    ;; Tier 2 optional string byte units
    (let
      [us1 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-label! sink ".L_str_from_desc")
      (let
        [r (mir_obj.mir-data-sink-append-raw-str! sink "LIVE_DESC_OK")]
        (mir_obj.mir-data-sink-push-bytes! sink r 12))
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 2 us1))
    (let
      [us2 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-label! sink ".L_str_alias_base")
      (mir_obj.mir-data-sink-push-alias!
        sink
        ".L_str_alias_hit"
        ".L_str_alias_base"
        5)
      (let
        [r (mir_obj.mir-data-sink-append-raw-str! sink "PREF_ALIAS_OK")]
        (mir_obj.mir-data-sink-push-bytes! sink r 13))
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 2 us2))
    (let
      [us3 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-label! sink ".L_str_from_global")
      (let
        [r (mir_obj.mir-data-sink-append-raw-str! sink "GLOBAL_LIVE")]
        (mir_obj.mir-data-sink-push-bytes! sink r 11))
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 2 us3))
    (let
      [us4 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-label! sink ".L_str_only_dead_desc")
      (let
        [r
          (mir_obj.mir-data-sink-append-raw-str! sink "DEAD_TRANSITIVE_STRING")]
        (mir_obj.mir-data-sink-push-bytes! sink r 22))
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 2 us4))
    (let
      [us5 (mir_obj.mir-data-sink-begin-unit sink)]
      (mir_obj.mir-data-sink-push-label! sink ".L_str_completely_dead")
      (let
        [r (mir_obj.mir-data-sink-append-raw-str! sink "DEAD_DIRECT_STRING")]
        (mir_obj.mir-data-sink-push-bytes! sink r 18))
      (mir_obj.mir-data-sink-end-unit! sink (& rodata-sec) 2 us5))
    (mir_obj.mir-data-sink-finish
      sink
      (text_buf.append
        (text_buf.empty)
        ".text
    .globl entry_fn
entry_fn:
    leaq .L_str_desc_live(%rip), %rax
    leaq .L_str_alias_hit(%rip), %rcx
    ret
"))))

(test
  mir-object-closed-elf-optional-literal-pruning
  (let
    [pruned-unit (build-prune-test-unit true)]
    [kept-unit (build-prune-test-unit false)]
    [pruned-obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-linux (& pruned-unit) false))]
    [kept-obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-linux (& kept-unit) false))]
    [elf-bytes
      (buf.to-array (buf.from-string (string.copy (& pruned-obj.bytes))))]
    [req
      (elf_reader.ElfReadRequest
        (elf_reader.ElfIdentity 1 2)
        (elf_reader.default-limits))]
    (match (elf_reader.read-object (& elf-bytes) (& req))
      [(ReadFailed _)
        (test.assert-true false "pruned ELF64 object must parse cleanly")]
      [(ReadObject _) unit])
    (test.assert-true
      (string.contains (& pruned-obj.bytes) "LIVE_DESC_OK")
      "transitive string referenced by live descriptor must survive pruning")
    (test.assert-true
      (string.contains (& pruned-obj.bytes) "PREF_ALIAS_OK")
      "string unit referenced via interior .set alias must survive pruning")
    (test.assert-true
      (string.contains (& pruned-obj.bytes) "GLOBAL_LIVE")
      "string referenced by root global must survive pruning")
    (test.assert-true
      (not (string.contains (& pruned-obj.bytes) "DEAD_TRANSITIVE_STRING"))
      "string referenced only by pruned descriptor must be dropped")
    (test.assert-true
      (not (string.contains (& pruned-obj.bytes) "DEAD_DIRECT_STRING"))
      "unreferenced string literal must be dropped")
    (test.assert-true
      (string.contains (& kept-obj.bytes) "DEAD_DIRECT_STRING")
      "non-pruned build retains optional literals")))

(define (emit-source-mir-and-legacy-parity!
  [source : (& str)]
  [target : be_state.CompilerBackendTarget]
  [closed-elf? : bool]) : unit
  (match (backend.compiler-backend-lower-source-for-target
    (string.copy source)
    target)
    [(Ok prog spans owner)
      (let
        [pools (ast.ast-node-pool-reader-context-current)]
        [ps (profile_state.compiler-profile-state-new)]
        [bs-mir
          (be_state.compiler-backend-state-new
            (ci.intern-compat-state-capture-active))]
        (when
          closed-elf?
          (be_state.compiler-backend-state-set-closed-link! bs-mir true))
        (let
          [mir-out
            (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
              bs-mir
              pools
              prog
              target
              (be_state.CompilerBackendMode.Scalar)
              spans
              false
              false
              ps)
              [(Ok u) u]
              [(Err _) (io.panic "mir object emit failed")])]
          [mir-obj-bytes
            (unwrap-object (mir_obj.mir-object-unit-assemble (& mir-out) false))]
          (test.assert-true
            (> mir-out.units.len 0)
            "MirObjectUnit must contain direct static data units")
          (test.assert-true
            (> mir-out.raw-bytes.len 0)
            "MirObjectUnit must contain raw static data bytes")
          (test.assert-true
            (not
              (string.contains (& mir-out.legacy-asm) "DIRECT_BYPASS_SENTINEL"))
            "MirObjectUnit legacy-asm must not serialize user static string bytes")
          (test.assert-true
            (string.contains (& mir-obj-bytes.bytes) "DIRECT_BYPASS_SENTINEL")
            "Assembled MirObjectUnit binary must contain raw user string bytes")
          (lower.compiler-lower-arena-state-release!
            (lower.compiler-lower-state-arenas owner))))]
    [(Err _) (io.panic "lower failed in mir parity test")])
  (match (backend.compiler-backend-lower-source-for-target
    (string.copy source)
    target)
    [(Ok prog spans owner)
      (let
        [pools (ast.ast-node-pool-reader-context-current)]
        [ps (profile_state.compiler-profile-state-new)]
        [bs-txt
          (be_state.compiler-backend-state-new
            (ci.intern-compat-state-capture-active))]
        (when
          closed-elf?
          (be_state.compiler-backend-state-set-closed-link! bs-txt true))
        (let
          [txt-out
            (match (backend.compiler-backend-emit-program-target-with-mode-with-pools-and-crt-and-profile-state-backend-state
              bs-txt
              pools
              prog
              target
              (be_state.CompilerBackendMode.Scalar)
              spans
              false
              false
              ps)
              [(Ok s) s]
              [(Err _) (io.panic "legacy text emit failed")])]
          [txt-obj-bytes
            (unwrap-object
              (if (be_state.compiler-backend-target-coff? target)
                (windows_asm.assemble-windows-x64-object (& txt-out) false)
                (linux_asm.assemble-linux-x64-object (& txt-out) false)))]
          (test.assert-true
            (string.contains (& txt-out) "DIRECT_BYPASS_SENTINEL")
            "Legacy text emit must remain unchanged")
          (test.assert-true
            (string.contains (& txt-obj-bytes.bytes) "DIRECT_BYPASS_SENTINEL")
            "Assembled legacy binary must contain user string bytes")
          (lower.compiler-lower-arena-state-release!
            (lower.compiler-lower-state-arenas owner))))]
    [(Err _) (io.panic "lower failed in legacy parity test")]))

(test
  mir-object-end-to-end-backend-parity-linux-and-windows
  (let
    [src
      "(define g_num : i64 123)
(define g_str : String \"DIRECT_BYPASS_SENTINEL\\n\\t\\\"\")
(define g_flt : f64 3.5)
(define g_arr : (Array String 2) (array \"ARR_STR_0\" \"ARR_STR_1\"))
(define (take-str [_s : (& str)]) : i64 7)
(define (main) : i64
  (let [f : f32 (cast 1.25 : f32)]
    (+ g_num (+ (cast f : i64) (+ (cast g_flt : i64) (take-str (& \"BORROWED_DESC_STR\")))))))
"]
    (emit-source-mir-and-legacy-parity!
      (& src)
      (be_state.CompilerBackendTarget.Linux)
      false)
    (emit-source-mir-and-legacy-parity!
      (& src)
      (be_state.CompilerBackendTarget.Linux)
      true)
    (emit-source-mir-and-legacy-parity!
      (& src)
      (be_state.CompilerBackendTarget.Windows)
      false)))

(test
  mir-object-call-jmp-and-win64-seh-pdata-xdata
  (let
    [build-fn
      (lambda ([coff : bool] [big? : bool]) : mir_obj.MirObjectUnit
        (let
          [sink (mir_obj.mir-data-sink-new coff false)]
          [b (mir_obj.mir-fn-builder-new)]
          [cal-sid (mir_obj.mir-fn-builder-intern-sym! (&mut b) "ext_callee")]
          [tail-sid (mir_obj.mir-fn-builder-intern-sym! (&mut b) "ext_tail")]
          [frame : i64
            (if big?
              4104
              40)]
          (mir_obj.mir-fn-builder-begin-block! (&mut b))
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-push-r
            8
            0
            0
            3
            0
            0
            0
            0)
          (if (and coff big?)
            (let
              [chk (mir_obj.mir-fn-builder-intern-sym! (&mut b) "__chkstk")]
              (mir_obj.mir-fn-builder-push-instr!
                (&mut b)
                mir_obj.mir-op-mov-ri
                8
                0
                0
                0
                0
                0
                0
                frame)
              (mir_obj.mir-fn-builder-push-instr!
                (&mut b)
                mir_obj.mir-op-call-sym
                0
                0
                0
                0
                0
                0
                0
                chk)
              (mir_obj.mir-fn-builder-push-instr!
                (&mut b)
                mir_obj.mir-op-alu-rr
                8
                mir_obj.mir-alu-sub
                4
                0
                0
                0
                0
                0))
            (mir_obj.mir-fn-builder-push-instr!
              (&mut b)
              mir_obj.mir-op-alu-ri
              8
              mir_obj.mir-alu-sub
              4
              0
              0
              0
              0
              frame))
          (when
            coff
            (mir_obj.mir-fn-builder-set-seh! (&mut b) 1 frame b.instrs.len))
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-call-sym
            0
            0
            0
            0
            0
            0
            0
            cal-sid)
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-inc
            8
            0
            0
            0
            0
            0
            0
            0)
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-dec
            8
            0
            0
            0
            0
            0
            0
            0)
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-alu-ri
            8
            mir_obj.mir-alu-add
            4
            0
            0
            0
            0
            frame)
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-pop-r
            8
            0
            3
            0
            0
            0
            0
            0)
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-jmp-sym
            0
            0
            0
            0
            0
            0
            0
            tail-sid)
          (mir_obj.mir-fn-builder-commit! sink "mir_caller" false false 1 (& b))
          (mir_obj.mir-data-sink-finish sink (text_buf.empty))))]
    [lin-mir (build-fn false false)]
    [lin-obj
      (unwrap-object (mir_obj.mir-object-unit-assemble-linux (& lin-mir) false))]
    [lin-ref-asm
      ".text\n.globl mir_caller\n.type mir_caller,@function\nmir_caller:\n    pushq %rbx\n    subq $40, %rsp\n    call ext_callee\n    incq %rax\n    decq %rax\n    addq $40, %rsp\n    popq %rbx\n    jmp ext_tail\n.size mir_caller, .-mir_caller\n"]
    [lin-ref
      (unwrap-object
        (linux_asm.assemble-linux-x64-object (& lin-ref-asm) false))]
    [win-sm (build-fn true false)]
    [win-sm-obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-windows (& win-sm) false))]
    [win-sm-ref-asm
      ".text\n.globl mir_caller\n.seh_proc mir_caller\nmir_caller:\n    pushq %rbx\n    .seh_pushreg %rbx\n    subq $40, %rsp\n    .seh_stackalloc 40\n    .seh_endprologue\n    call ext_callee\n    incq %rax\n    decq %rax\n    addq $40, %rsp\n    popq %rbx\n    jmp ext_tail\n    .seh_endproc\n"]
    [win-sm-ref
      (unwrap-object
        (windows_asm.assemble-windows-x64-object (& win-sm-ref-asm) false))]
    [win-big (build-fn true true)]
    [win-big-obj
      (unwrap-object
        (mir_obj.mir-object-unit-assemble-windows (& win-big) false))]
    [win-big-ref-asm
      ".text\n.globl mir_caller\n.seh_proc mir_caller\nmir_caller:\n    pushq %rbx\n    .seh_pushreg %rbx\n    movl $4104, %eax\n    call __chkstk\n    subq %rax, %rsp\n    .seh_stackalloc 4104\n    .seh_endprologue\n    call ext_callee\n    incq %rax\n    decq %rax\n    addq $4104, %rsp\n    popq %rbx\n    jmp ext_tail\n    .seh_endproc\n"]
    [win-big-ref
      (unwrap-object
        (windows_asm.assemble-windows-x64-object (& win-big-ref-asm) false))]
    (test.assert-true
      (string.eq (& lin-obj.bytes) (& lin-ref.bytes))
      "Linux ELF64 call/jmp/push/pop/inc/dec MIR must match reference assembly byte-for-byte")
    (test.assert-true
      (string.eq (& win-sm-obj.bytes) (& win-sm-ref.bytes))
      "Windows COFF64 SEH (.pdata/.xdata) MIR must match reference assembly byte-for-byte")
    (test.assert-true
      (string.eq (& win-big-obj.bytes) (& win-big-ref.bytes))
      "Windows COFF64 __chkstk SEH MIR must match reference assembly byte-for-byte")))

;; Compare the whole object, including ELF addends and COFF REL32 fields.
;; The displacement of a memory-immediate instruction precedes its immediate.
(test
  mir-rip-memory-relocations-match-elf-and-coff
  (for [i (iterator.range 0 4)]
    (let
      [win? : bool (= (bit-and i 1) 1)]
      [host? : bool (>= i 2)]
      [sink (mir_obj.mir-data-sink-new win? false)]
      [b (mir_obj.mir-fn-builder-new)]
      [x (mir_obj.mir-fn-builder-intern-sym! (&mut b) "ext_x")]
      [y (mir_obj.mir-fn-builder-intern-sym! (&mut b) "ext_y")]
      [rip : i64 mir_obj.mir-rip-reg]
      [nr : i64 mir_obj.mir-no-reg]
      (mir_obj.mir-fn-builder-begin-block! (&mut b))
      ;; The conditional branch grows from short to near when the host
      ;; needs separate address instructions. Its target stays at the ret.
      (mir_leaf.br! (&mut b) mir_obj.mir-op-jcc-local 4 0)
      (mir_leaf.mem! (&mut b) mir_obj.mir-op-cmp-mr 8 9 rip nr 11 0 (shl x 32))
      (test.assert-i64-eq
        (mir_obj.mir-fn-builder-clobber-gp (& b))
        0
        "a plain symbol comparison has no scratch clobber")
      (for [_ (iterator.range 0 2)]
        (mir_leaf.mem!
          (&mut b)
          mir_obj.mir-op-load
          1
          0
          rip
          nr
          10
          1
          (mir_obj.mir-pack-disp-imm x -7))
        (mir_leaf.mem!
          (&mut b)
          mir_obj.mir-op-store-r
          8
          nr
          rip
          9
          10
          0
          (mir_obj.mir-pack-disp-imm y 16))
        (mir_leaf.mem-imm!
          (&mut b)
          mir_obj.mir-op-cmp-mi
          8
          rip
          nr
          10
          (shl x 32)
          -1)
        (mir_leaf.mem-imm!
          (&mut b)
          mir_obj.mir-op-store-i
          4
          rip
          nr
          10
          (shl y 32)
          4294967295)
        ;; Raw disp32 limits remain encodable even though the selector needs
        ;; additional headroom for the final link.
        (mir_leaf.mem!
          (&mut b)
          mir_obj.mir-op-load
          8
          0
          rip
          nr
          10
          0
          (mir_obj.mir-pack-disp-imm x -2147483648))
        (mir_leaf.mem!
          (&mut b)
          mir_obj.mir-op-store-r
          8
          nr
          rip
          9
          10
          0
          (mir_obj.mir-pack-disp-imm y 2147483647)))
      (mir_leaf.br! (&mut b) mir_obj.mir-op-local 0 0)
      (mir_leaf.br! (&mut b) mir_obj.mir-op-ret 0 0)
      (test.assert-i64-eq
        (mir_obj.mir-fn-builder-clobber-gp (& b))
        1025
        "account for both the load destination and host LEA scratch")
      (mir_obj.mir-fn-builder-commit! sink "probe" false false 1 (& b))
      (let
        [u (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
        [_host (set! u.host-link host?)]
        [obj (unwrap-object (mir_obj.mir-object-unit-assemble (& u) false))]
        [part
          (if host?
            "    leaq ext_x(%rip), %rax
    movsbq -7(%rax), %rax
    leaq ext_y(%rip), %r10
    movq %r9, 16(%r10)
    leaq ext_x(%rip), %r10
    cmpq $-1, (%r10)
    leaq ext_y(%rip), %r10
    movl $4294967295, (%r10)
    leaq ext_x(%rip), %rax
    movq -2147483648(%rax), %rax
    leaq ext_y(%rip), %r10
    movq %r9, 2147483647(%r10)
"
            "    movsbq ext_x-7(%rip), %rax
    movq %r9, ext_y+16(%rip)
    cmpq $-1, ext_x(%rip)
    movl $4294967295, ext_y(%rip)
    movq ext_x-2147483648(%rip), %rax
    movq %r9, ext_y+2147483647(%rip)
")]
        [body
          (str_cat.str-cat
            ".text\n.globl probe\nprobe:\n    je .Lmir_l0\n    cmpq %r9, ext_x(%rip)\n"
            (& part)
            (& part)
            ".Lmir_l0:\n    ret\n")]
        [reference
          (unwrap-object
            (if win?
              (windows_asm.assemble-windows-x64-object (& body) false)
              (linux_asm.assemble-linux-x64-object
                (&
                  (str_cat.str-cat
                    (& body)
                    ".type probe,@function\n.size probe, .-probe\n"))
                false)))]
        (test.assert-true
          (string.eq (& obj.bytes) (& reference.bytes))
          (if win?
            "COFF RIP relocations"
            "ELF RIP relocations"))))))

(test
  mir-rip-folds-and-tails-compare-symbol-addend-and-immediate
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [names : (Array String 5) (array "fa" "fb" "fc" "fd" "fe")]
    [rip : i64 mir_obj.mir-rip-reg]
    [nr : i64 mir_obj.mir-no-reg]
    (for [i (iterator.range 0 5)]
      (let
        [b (mir_obj.mir-fn-builder-new)]
        [x
          (mir_obj.mir-fn-builder-intern-sym!
            (&mut b)
            (if (= i 2)
              "y"
              "x"))]
        [z (mir_obj.mir-fn-builder-intern-sym! (&mut b) "z")]
        (mir_obj.mir-fn-builder-begin-block! (&mut b))
        (mir_leaf.mem!
          (&mut b)
          mir_obj.mir-op-load
          8
          0
          rip
          nr
          0
          0
          (mir_obj.mir-pack-disp-imm
            x
            (if (= i 3)
              8
              -8)))
        (mir_leaf.mem-imm!
          (&mut b)
          mir_obj.mir-op-store-i
          8
          rip
          nr
          0
          (shl z 32)
          (if (= i 4)
            1
            -1))
        (mir_leaf.br! (&mut b) mir_obj.mir-op-ret 0 0)
        (mir_obj.mir-fn-builder-commit!
          sink
          (& (array-ref names i))
          false
          false
          1
          (& b))))
    (mir_shrink.fold-identical-functions!
      sink.address
      (& (__tl_make-array i64 0)))
    (mir_shrink.merge-tails! sink.address true)
    (let
      [u (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      (test.assert-i64-eq u.fn-fold.len 5 "a pair folded")
      (test.assert-i64-eq
        (array-ref u.fn-fold.slots 1)
        0
        "equal after symbol rebasing")
      (test.assert-i64-eq u.fn-tail.len 15 "partial match")
      (for [i (iterator.range 2 5)]
        (test.assert-i64-eq
          (array-ref u.fn-fold.slots i)
          -1
          "distinct operands")
        (test.assert-i64-eq
          (array-ref u.fn-tail.slots (* 3 i))
          0
          "keep distinct load")
        (test.assert-i64-eq
          (array-ref u.fn-tail.slots (+ (* 3 i) 1))
          (if (= i 4)
            0
            -3)
          "share only matching stores"))
      (test.assert-i64-eq
        (mir_obj.mir-instr-sym (& (array-ref u.fn-instrs.slots 12)))
        8
        "negative addend leaves the high half intact")
      (test.assert-i64-eq
        (mir_obj.mir-instr-disp (array-ref u.fn-instrs.slots 12))
        -8
        "sign-extended addend"))))

;; `head`, then a 10-byte tail: addq $9, %rax; call ext; ret. An `abort?`
;; call carries an abort row.
(define (shrink-test-commit!
  [sink : mir_obj.MirDataSinkHandle]
  [name : (& str)]
  [head : i64]
  [abort? : bool]) : unit
  (let
    [b (mir_obj.mir-fn-builder-new)]
    [ext (mir_obj.mir-fn-builder-intern-sym! (&mut b) "ext")]
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-mov-ri
      8
      0
      0
      0
      0
      0
      0
      head)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-alu-ri
      8
      mir_obj.mir-alu-add
      0
      0
      0
      0
      0
      9)
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-call-sym
      0
      0
      0
      0
      0
      0
      0
      ext)
    (when
      abort?
      (mir_obj.mir-fn-builder-add-abort-row! (&mut b) 1 1 "shrink.tl" "abort"))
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
    (mir_obj.mir-fn-builder-commit! sink name false false 16 (& b))))

;; `fd`: leaq target(%rip), %rax; ret.
(define (shrink-test-commit-taker!
  [sink : mir_obj.MirDataSinkHandle]
  [target : (& str)]) : unit
  (let
    [b (mir_obj.mir-fn-builder-new)]
    [t (mir_obj.mir-fn-builder-intern-sym! (&mut b) target)]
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
      t)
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
    (mir_obj.mir-fn-builder-commit! sink "fd" false false 16 (& b))))

;; The twins fa and fb, folded with `exports`: fb's fold, or -1.
(define (shrink-test-fold-fb
  [sink : mir_obj.MirDataSinkHandle]
  [exports : (& (__tl_dyn-array i64))]) : i64
  (mir_shrink.fold-identical-functions! sink.address exports)
  (let
    [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
    (if (> ou.fn-fold.len 1)
      (array-ref ou.fn-fold.slots 1)
      -1)))

(define (shrink-test-position [image : (& asm_layout.Image)] [name : (& str)]) : i64
  (let
    [id : i64 (sym.lookup-named (& image.table) name)]
    [pos (array-ref image.table.entries.slots id).position]
    (+ (* pos.section 1000000) (+ (* pos.fragment 1000) pos.delta))))

(test
  mir-shrink-folds-identical-functions-and-shares-tails
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [exports : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (shrink-test-commit! sink "fa" 7 false)
    (shrink-test-commit! sink "fb" 7 false)
    (shrink-test-commit! sink "fc" 5 false)
    (mir_shrink.fold-identical-functions! sink.address (& exports))
    (mir_shrink.merge-tails! sink.address true)
    (let
      [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      [parser (reader.new-reader)]
      (test.assert-true
        (and
          (= ou.fn-fold.len 3)
          (= (array-ref ou.fn-fold.slots 0) -1)
          (= (array-ref ou.fn-fold.slots 1) 0)
          (= (array-ref ou.fn-fold.slots 2) -1))
        "fb folds into its identical twin fa; fc keeps its body")
      (test.assert-true
        (and
          (= ou.fn-tail.len 12)
          (= (array-ref ou.fn-tail.slots 1) 1)
          (= (array-ref ou.fn-tail.slots 9) -3))
        "fc's 10-byte addq/call/ret tail jumps into fa's copy")
      (match (mir_obj.mir-emit-all-functions!
        (&mut parser.image)
        (&mut parser.unwind)
        (&mut parser.debug)
        (&mut parser.codeview)
        (& ou))
        [(Ok _) unit]
        [(Err reason) (io.panic reason)])
      (test.assert-true
        (=
          (shrink-test-position (& parser.image) "fa")
          (shrink-test-position (& parser.image) "fb"))
        "the folded symbol is defined at its twin's body")
      (unwrap-object (mir_obj.mir-object-unit-assemble-linux (& ou) false))
      (unwrap-object (mir_obj.mir-object-unit-assemble-windows (& ou) false))
      unit)))

(test
  mir-shrink-keeps-observable-addresses-and-abort-calls
  (let
    [none : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [lea-sink (mir_obj.mir-data-sink-new false false)]
    [word-sink (mir_obj.mir-data-sink-new false false)]
    [export-sink (mir_obj.mir-data-sink-new false false)]
    [exports : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (set! (array-ref exports 0) (runtime_prune.fold-symbol-hash "fb"))
    (shrink-test-commit! lea-sink "fa" 7 false)
    (shrink-test-commit! lea-sink "fb" 7 false)
    (shrink-test-commit-taker! lea-sink "fb")
    (test.assert-i64-eq
      (shrink-test-fold-fb lea-sink (& none))
      -1
      "a leaq of fb keeps its own body")
    (shrink-test-commit! word-sink "fa" 7 false)
    (shrink-test-commit! word-sink "fb" 7 false)
    (mir_obj.mir-data-sink-push-word-symbol! word-sink "fb" 0 8)
    (test.assert-i64-eq
      (shrink-test-fold-fb word-sink (& none))
      -1
      "a data word holding fb keeps its own body")
    (shrink-test-commit! export-sink "fa" 7 false)
    (shrink-test-commit! export-sink "fb" 7 false)
    (test.assert-i64-eq
      (shrink-test-fold-fb export-sink (& exports))
      -1
      "an exported fb keeps its own body"))
  ;; The plan folds fb, but the legacy text takes its address.
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    [none : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (shrink-test-commit! sink "fa" 7 false)
    (shrink-test-commit! sink "fb" 7 false)
    (mir_shrink.fold-identical-functions! sink.address (& none))
    (let
      [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      [parser (reader.new-reader)]
      (test.assert-true
        (and (= ou.fn-fold.len 2) (= (array-ref ou.fn-fold.slots 1) 0))
        "the MIR plan folds fb into fa")
      (match (reader.parse-final!
        (&mut parser)
        ".text\nuser:\n\tleaq fb(%rip), %rax\n\tret\n")
        [(Ok _) unit]
        [(Err reason) (io.panic reason)])
      (match (mir_obj.mir-emit-all-functions!
        (&mut parser.image)
        (&mut parser.unwind)
        (&mut parser.debug)
        (&mut parser.codeview)
        (& ou))
        [(Ok _) unit]
        [(Err reason) (io.panic reason)])
      (test.assert-true
        (!=
          (shrink-test-position (& parser.image) "fa")
          (shrink-test-position (& parser.image) "fb"))
        "a legacy-text leaq of fb keeps its own body at encode")))
  ;; The 10-byte suffixes match, but their calls carry abort rows (keyed by
  ;; return pc): only the 1-byte `ret` could be shared.
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    (shrink-test-commit! sink "fa" 7 true)
    (shrink-test-commit! sink "fc" 5 true)
    (mir_shrink.merge-tails! sink.address true)
    (let
      [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      (test.assert-i64-eq
        ou.fn-tail.len
        0
        "a call with an abort row ends a shared tail")
      (unwrap-object (mir_obj.mir-object-unit-assemble-linux (& ou) false))
      unit)))

;; `movq %rbx, %rdi`, three `movq off(%rsp), %rax`-style loads from `base`,
;; `call callee`, ret.
(define (outline-test-commit!
  [sink : mir_obj.MirDataSinkHandle]
  [name : (& str)]
  [cold? : bool]) : unit
  (let
    [b (mir_obj.mir-fn-builder-new)]
    [callee (mir_obj.mir-fn-builder-intern-sym! (&mut b) "callee")]
    (mir_obj.mir-fn-builder-begin-block! (&mut b))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-mov-rr
      8
      0
      7
      3
      0
      0
      0
      0)
    (for [k (iterator.range 0 3)]
      (mir_obj.mir-fn-builder-push-instr!
        (&mut b)
        mir_obj.mir-op-load
        8
        0
        k
        4
        mir_obj.mir-no-reg
        0
        0
        (+ 16 (* k 8))))
    (mir_obj.mir-fn-builder-push-instr!
      (&mut b)
      mir_obj.mir-op-call-sym
      0
      0
      0
      0
      0
      0
      0
      callee)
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
    (mir_obj.mir-fn-builder-commit! sink name false cold? 1 (& b))))

(test
  mir-shrink-outlines-cold-runs-only
  (for [cold (iterator.range 0 2)]
    (let
      [sink (mir_obj.mir-data-sink-new false false)]
      (outline-test-commit!
        sink
        (& (be_state.compiler-backend-user-symbol-uncached "mir.tl:outline_0"))
        (= cold 1))
      (outline-test-commit! sink "fb" (= cold 1))
      (outline-test-commit! sink "fc" (= cold 1))
      (mir_shrink.outline-runs! sink.address)
      (let
        [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
        (test.assert-i64-eq
          ou.fn-units.len
          (+ 3 cold)
          "one helper for cold functions, none for unaligned warm ones")
        (when
          (= cold 1)
          (test.assert-true
            (and
              (string.eq
                (& (array-ref ou.fn-units.slots 0).symbol)
                "_tl_mir_outline_0")
              (= (array-ref ou.fn-units.slots 3).helper 0)
              (=
                (cast (array-ref ou.fn-instrs.slots 0).op : i64)
                mir_obj.mir-op-call-helper)
              (= ou.fn-syms.len 3))
            "mir.tl's outline_0 keeps its symbol and the helper uses a private label")
          (test.assert-i64-eq
            (array-ref ou.fn-units.slots 0).instr-len
            3
            "the run becomes one call")
          (test.assert-i64-eq
            (array-ref
              ou.fn-instrs.slots
              (+ (array-ref ou.fn-units.slots 3).instr-start 1)).imm
            24
            "the helper reads 8 bytes past the caller's offset"))
        (unwrap-object (mir_obj.mir-object-unit-assemble-linux (& ou) false))
        (unwrap-object (mir_obj.mir-object-unit-assemble-windows (& ou) false))
        unit))))

(test
  mir-shrink-keeps-warm-call-free-returns-inline
  (for [mode (iterator.range 0 3)]
    (let
      [sink (mir_obj.mir-data-sink-new false false)]
      (for [i (iterator.range 0 2)]
        (let
          [b (mir_obj.mir-fn-builder-new)]
          [name : String
            (if (= i 0)
              "fa"
              "fb")]
          (mir_obj.mir-fn-builder-begin-block! (&mut b))
          (mir_obj.mir-fn-builder-push-instr!
            (&mut b)
            mir_obj.mir-op-mov-ri
            8
            0
            0
            0
            0
            0
            0
            i)
          ;; Five adds and a ret exceed the warm tail size threshold.
          (for [j (iterator.range 1 6)]
            (mir_obj.mir-fn-builder-push-instr!
              (&mut b)
              mir_obj.mir-op-alu-ri
              8
              mir_obj.mir-alu-add
              0
              0
              0
              0
              0
              j))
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
          (mir_obj.mir-fn-builder-commit!
            sink
            (& name)
            false
            (= mode 1)
            1
            (& b))))
      (mir_shrink.merge-tails! sink.address (= mode 2))
      (let
        [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
        (if (= mode 0)
          (test.assert-i64-eq
            ou.fn-tail.len
            0
            "a warm leaf pays no new jump at -O2")
          (test.assert-i64-eq
            (array-ref ou.fn-tail.slots 8)
            -3
            "cold and size-mode tails still share"))
        (unwrap-object (mir_obj.mir-object-unit-assemble-linux (& ou) false))
        unit))))

(test
  mir-shrink-rejects-unsafe-stack-and-unwind-sites
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    (outline-test-commit! sink "fa" true)
    (let
      [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      [fu (& (array-ref ou.fn-units.slots 0))]
      (for [disp (iterator.range 0 3)]
        (set!
          (array-ref ou.fn-instrs.slots 1).imm
          (cond [(= disp 0) -8] [(= disp 1) 2147483640] [else 16]))
        (when
          (= disp 2)
          (set! (array-ref ou.fn-instrs.slots 1).src2 (cast 3 : u8)))
        (test.assert-true
          (not (mir_shrink.outline-unit? (& ou.fn-instrs) fu))
          "red zone, overflowing disp32 and indexed stack access each veto the whole caller"))))
  (let
    [sink (mir_obj.mir-data-sink-new true false)]
    (outline-test-commit! sink "fa" true)
    (outline-test-commit! sink "fb" true)
    (outline-test-commit! sink "fc" true)
    (mir_shrink.outline-runs! sink.address)
    (let
      [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      (test.assert-i64-eq
        ou.fn-units.len
        3
        "COFF leaf unwind coverage stays unchanged"))))

(test
  mir-shrink-shares-only-long-warm-tails-at-o2
  (let
    [sink (mir_obj.mir-data-sink-new false false)]
    (shrink-test-commit! sink "sa" 7 false)
    (shrink-test-commit! sink "sc" 5 false)
    (outline-test-commit! sink "fa" false)
    (outline-test-commit! sink "fb" false)
    (mir_shrink.merge-tails! sink.address false)
    (let
      [ou (mir_obj.mir-data-sink-finish sink (text_buf.empty))]
      [short : i64 (array-ref ou.fn-units.slots 1).instr-start]
      [long : i64 (array-ref ou.fn-units.slots 3).instr-start]
      (test.assert-true
        (all? [k (iterator.range short (+ short 4))]
          (= (array-ref ou.fn-tail.slots k) 0))
        "a 10-byte warm suffix stays")
      (test.assert-i64-eq
        (array-ref ou.fn-tail.slots long)
        (- -2 (array-ref ou.fn-units.slots 2).instr-start)
        "fb's 24-byte body jumps into fa's")
      (unwrap-object (mir_obj.mir-object-unit-assemble-linux (& ou) false))
      unit)))