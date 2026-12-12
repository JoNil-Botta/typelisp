;; compiler_backend_runtime_common.tl - Target-neutral backend runtime recipes.
(import stdlib.string)
(import compiler_str_cat as str_cat)

(defstruct CompilerBackendRuntimeFeatures
  (alloc bool)
  (region-mark bool)
  (region-reset bool)
  (arena-debug bool)
  (profile bool)
  (tlci-macro-entry bool)
  (startup-profile bool)
  (backtrace bool)
  (leaf-mask i64))

;; Only this complete recipe is available as a sysroot member. In
;; particular, the quarantine leaf (64) is a per-program variant.
(define (compiler-backend-runtime-default?
  [f : (& CompilerBackendRuntimeFeatures)]) : bool
  (and
    f.alloc
    f.region-mark
    f.region-reset
    (not
      (or
        f.arena-debug
        f.profile
        f.tlci-macro-entry
        f.startup-profile
        f.backtrace))
    (= f.leaf-mask 63)))

(define (compiler-backend-runtime-features-leaf?
  [features : (& features CompilerBackendRuntimeFeatures)]
  [bit : i64]) : bool
  (!= (bit-and features.leaf-mask bit) 0))

(define (compiler-backend-runtime-fast-alloc-label
  [size : i64]
  [public? : bool]) : String
  (str_cat.str-cat
    (if public?
      "tl_alloc"
      ".L_tl_alloc")
    (string.int->string size)))

;; Arena-debug instrumentation exists only in compiler-arena-debug (and test)
;; builds; elsewhere the runtime text is the plain one whatever the program
;; asked for.
(define (compiler-backend-runtime-arena-debug-text? [_arena-debug : bool]) : bool
  (cfg (any compiler-arena-debug test) _arena-debug false))

(define (compiler-backend-runtime-arena-poison-data [arena-debug : bool]) : String
  (str_cat.str-cat
    "    .section .bss
    .balign 8
.L_tl_arena_poison_enabled:
    .zero 8

"
    (if arena-debug
      "    .balign 8
.L_tl_arena_debug_roots:
    .zero 32768

"
      "")))

;; Replace every OLD in TEXT; NEW must not contain OLD.
(define (compiler-backend-runtime-replace-ref
  [text : String]
  [old : (& str)]
  [new : (& str)]) : String
  ;; One left-to-right pass over `text`: no replacement value spells a
  ;; placeholder, so this is the fixpoint of replacing the first occurrence.
  (let
    [limit : i64 (string.string-length (& text))]
    [old-len : i64 (string.string-length old)]
    [first : u8 (cast (string.string-ref old 0) : u8)]
    [out : String ""]
    [run-start : i64 0]
    [at : i64 (string.index-of-byte (& text) 0 first)]
    (while (>= at 0)
      (if (string.is-string-prefix-at (& text) old at)
        (begin
          (set!
            out
            (str_cat.str-cat
              out
              (string.substring (& text) run-start (- at run-start))
              new))
          (set! run-start (+ at old-len))
          (set! at (string.index-of-byte (& text) run-start first)))
        (set! at (string.index-of-byte (& text) (+ at 1) first))))
    (if (= run-start 0)
      text
      (str_cat.str-cat
        out
        (string.substring (& text) run-start (- limit run-start))))))

(define (compiler-backend-runtime-replace-all
  [text : String]
  [old : String]
  [new : String]) : String
  (compiler-backend-runtime-replace-ref text (& old) (& new)))

(define (compiler-backend-runtime-sub2
  [text : String]
  [k1 : (& str)]
  [v1 : (& str)]
  [k2 : (& str)]
  [v2 : (& str)]) : String
  (compiler-backend-runtime-replace-ref
    (compiler-backend-runtime-replace-ref text k1 v1)
    k2
    v2))

(define (compiler-backend-runtime-sub3
  [text : String]
  [k1 : (& str)]
  [v1 : (& str)]
  [k2 : (& str)]
  [v2 : (& str)]
  [k3 : (& str)]
  [v3 : (& str)]) : String
  (compiler-backend-runtime-replace-ref
    (compiler-backend-runtime-sub2 text k1 v1 k2 v2)
    k3
    v3))

;; SSE2 and these scratch registers are volatile on both x86-64 ABIs. Every
;; vector load has at least 16 bytes remaining; the byte tail reads only the
;; caller's range, including at a page boundary. pmovmskb orders bits by byte
;; address, so bsf selects the first match even for NUL and high-bit bytes.
(define (compiler-backend-runtime-memchr-body
  [data : String]
  [count : String]
  [byte : String]) : String
  (compiler-backend-runtime-replace-all
    (compiler-backend-runtime-replace-all
      (compiler-backend-runtime-replace-all
        "tl_memchr:
    testq COUNT, COUNT
    jle .Ltl_memchr_not_found
    xorq %rax, %rax
    cmpq $16, COUNT
    jl .Ltl_memchr_loop
    movzbl BYTE, %r9d
    movd %r9d, %xmm0
    punpcklbw %xmm0, %xmm0
    punpcklwd %xmm0, %xmm0
    pshufd $0, %xmm0, %xmm0
    movq COUNT, %r10
.Ltl_memchr_wide:
    movdqu (DATA,%rax), %xmm1
    pcmpeqb %xmm0, %xmm1
    pmovmskb %xmm1, %r9d
    testl %r9d, %r9d
    jne .Ltl_memchr_wide_found
    addq $16, %rax
    subq $16, %r10
    cmpq $16, %r10
    jae .Ltl_memchr_wide
    testq %r10, %r10
    je .Ltl_memchr_not_found
.Ltl_memchr_loop:
    cmpb BYTE, (DATA,%rax)
    je .Ltl_memchr_found
    incq %rax
    cmpq COUNT, %rax
    jl .Ltl_memchr_loop
.Ltl_memchr_not_found:
    movq $-1, %rax
.Ltl_memchr_found:
    ret
.Ltl_memchr_wide_found:
    bsfl %r9d, %r9d
    addq %r9, %rax
    ret
"
        "DATA"
        data)
      "COUNT"
      count)
    "BYTE"
    byte))

;; The arena-debug root registry and its checked entry points for one target:
;; ARG is the first argument register, IDX the slot index, and SUFFIX tells the
;; target's local labels apart. The ELF leaf closes each symbol's extent and
;; jumps to the aborts; Win64 calls them from a shadow-space frame.
(define (compiler-backend-runtime-arena-debug-functions
  [arg : String]
  [idx : String]
  [suffix : String]
  [elf : bool]) : String
  (compiler-backend-runtime-replace-all
    (compiler-backend-runtime-replace-all
      (compiler-backend-runtime-replace-all
        (str_cat.str-cat
          ".L_tl_arena_debug_register_root:
    leaq .L_tl_arena_debug_roots(%rip), %r8
    xorq %idx, %idx
.L_tl_arena_debug_register_root_SFX_loop:
    cmpq $4096, %idx
    jae .L_tl_arena_debug_protect_SFX_invalid
    xorq %rax, %rax
    lock cmpxchgq %arg, (%r8,%idx,8)
    je .L_tl_arena_debug_register_root_SFX_done
    cmpq %arg, %rax
    je .L_tl_arena_debug_register_root_SFX_done
    incq %idx
    jmp .L_tl_arena_debug_register_root_SFX_loop
.L_tl_arena_debug_register_root_SFX_done:
    movq %arg, %rax
    ret

.L_tl_arena_debug_unregister_root:
    leaq .L_tl_arena_debug_roots(%rip), %r8
    xorq %idx, %idx
.L_tl_arena_debug_unregister_root_SFX_loop:
    cmpq $4096, %idx
    jae .L_tl_arena_debug_unregister_root_SFX_done
    movq (%r8,%idx,8), %rax
    cmpq %arg, %rax
    jne .L_tl_arena_debug_unregister_root_SFX_next
    xorq %r9, %r9
    lock cmpxchgq %r9, (%r8,%idx,8)
    jne .L_tl_arena_debug_unregister_root_SFX_loop
    ret
.L_tl_arena_debug_unregister_root_SFX_next:
    incq %idx
    jmp .L_tl_arena_debug_unregister_root_SFX_loop
.L_tl_arena_debug_unregister_root_SFX_done:
    ret

    .globl tl_arena_debug_protect_never_reset
"
          (if elf
            "    .type tl_arena_debug_protect_never_reset,@function\n"
            "")
          "tl_arena_debug_protect_never_reset:
    testq %arg, %arg
    jz .L_tl_arena_debug_protect_SFX_invalid
    leaq .L_tl_arena_debug_roots(%rip), %r8
    xorq %idx, %idx
.L_tl_arena_debug_protect_SFX_find:
    cmpq $4096, %idx
    jae .L_tl_arena_debug_protect_SFX_invalid
    cmpq %arg, (%r8,%idx,8)
    je .L_tl_arena_debug_protect_SFX_found
    incq %idx
    jmp .L_tl_arena_debug_protect_SFX_find
.L_tl_arena_debug_protect_SFX_found:
    cmpq %arg, 40(%arg)
    jne .L_tl_arena_debug_protect_SFX_invalid
    testq $1, 48(%arg)
    jnz .L_tl_arena_debug_protect_SFX_invalid
    orq $8, 48(%arg)
    ret
.L_tl_arena_debug_protect_SFX_invalid:
"
          (if elf
            "    jmp tl_arena_debug_protect_abort
    .size tl_arena_debug_protect_never_reset, . - tl_arena_debug_protect_never_reset
"
            "    subq $40, %rsp
    call tl_arena_debug_protect_abort
")
          "
    .globl tl_arena_debug_retire_protected
tl_arena_debug_retire_protected:
    testq %arg, %arg
    jz .L_tl_arena_debug_protect_SFX_invalid
    leaq .L_tl_arena_debug_roots(%rip), %r8
    xorq %idx, %idx
.L_tl_arena_debug_retire_SFX_find:
    cmpq $4096, %idx
    jae .L_tl_arena_debug_protect_SFX_invalid
    cmpq %arg, (%r8,%idx,8)
    je .L_tl_arena_debug_retire_SFX_found
    incq %idx
    jmp .L_tl_arena_debug_retire_SFX_find
.L_tl_arena_debug_retire_SFX_found:
    cmpq %arg, 40(%arg)
    jne .L_tl_arena_debug_protect_SFX_invalid
    testq $8, 48(%arg)
    jz .L_tl_arena_debug_protect_SFX_invalid
    andq $-9, 48(%arg)
    jmp tl_arena_destroy

    .globl tl_arena_debug_assert_pool_install
"
          (if elf
            "    .type tl_arena_debug_assert_pool_install,@function\n"
            "")
          "tl_arena_debug_assert_pool_install:
    testq %arg, %arg
    jz .L_tl_arena_debug_pool_install_SFX_done
    movq 40(%arg), %rax
    testq %rax, %rax
    jz .L_tl_arena_debug_pool_install_SFX_done
    testq $8, 48(%rax)
"
          (if elf
            "    jnz tl_arena_debug_pool_install_abort\n"
            "    jnz .L_tl_arena_debug_pool_install_SFX_abort\n")
          ".L_tl_arena_debug_pool_install_SFX_done:
    ret
"
          (if elf
            "    .size tl_arena_debug_assert_pool_install, . - tl_arena_debug_assert_pool_install
"
            ".L_tl_arena_debug_pool_install_SFX_abort:
    subq $40, %rsp
    call tl_arena_debug_pool_install_abort
")
          "\n")
        "%arg"
        arg)
      "%idx"
      idx)
    "_SFX"
    suffix))

(define (compiler-backend-runtime-profile-data [profile : bool]) : String
  (if profile
    "    .section .bss
    .balign 8
tl_profile_alloc_total_bytes:
    .zero 8
tl_profile_alloc_live_bytes:
    .zero 8
tl_profile_alloc_peak_bytes:
    .zero 8

"
    ""))

(define (compiler-backend-runtime-startup-profile-data [startup-profile : bool]) : String
  (if startup-profile
    "    .section .bss
    .balign 8
.L_tl_startup_profile_process_entry_tick:
    .zero 8
.L_tl_startup_profile_timespec:
    .zero 16

"
    ""))

(define (compiler-backend-runtime-region-reset-data) : String
  "    .section .rodata
.L_tl_region_reset_msg:
    .byte 116,108,58,32,105,110,118,97,108,105,100,32,114,101,103,105,111,110,32,109,97,114,107,10
    .set .L_tl_region_reset_msg_len, . - .L_tl_region_reset_msg

")

(define (compiler-backend-runtime-entry-data) : String
  "    .data
    .balign 8
    .globl __tl_argc
__tl_argc:
.L_tl_argc:
    .quad 0
    .globl __tl_argv
__tl_argv:
.L_tl_argv:
    .quad 0

    .data
    .balign 8
    .globl __tl_envp
__tl_envp:
.L_tl_envp:
    .quad 0

")

;; The private root uses the ordinary arena header, with a separate static
;; buffer. Its Windows committed bound equals capacity: exhaustion grows a new
;; segment rather than trying to commit image storage. Linux ignores that word.
(define (compiler-backend-runtime-common-data
  [features : (& features CompilerBackendRuntimeFeatures)]
  [member? : bool]
  [arena-data : String]) : String
  (str_cat.str-cat
    arena-data
    (if (and
      features.alloc
      (compiler-backend-runtime-features-leaf? features 32))
      (str_cat.str-cat
        "    .section .data\n    .balign 8\n"
        (if member?
          "    .globl __tl_global_aggregate_arena\n__tl_global_aggregate_arena:\n"
          "")
        ".L_tl_global_aggregate_arena:
    .quad 0
    .quad .L_tl_global_aggregate_storage
    .quad .L_tl_global_aggregate_storage
    .quad .L_tl_global_aggregate_storage_end
    .quad 0
    .quad .L_tl_global_aggregate_arena
    .quad 1
    .quad .L_tl_global_aggregate_arena
    .quad .L_tl_global_aggregate_storage_end
    .section .bss
    .balign 4096
.L_tl_global_aggregate_storage:
    .zero 4096
.L_tl_global_aggregate_storage_end:

")
      "")
    (compiler-backend-runtime-startup-profile-data features.startup-profile)
    (compiler-backend-runtime-profile-data features.profile)
    (if features.region-reset
      (compiler-backend-runtime-region-reset-data)
      "")
    (if member?
      ""
      (compiler-backend-runtime-entry-data))))

;; Implicit global storage must survive the caller's temporary arena. The
;; private atomic root starts with one static page and reuses ordinary arena
;; growth after that page fills. Its root and segments are never exposed or
;; reset. Only shallow containers use it; payload lifetimes are unchanged.
(define (compiler-backend-runtime-global-alloc-functions
  [save-current : String]
  [select-global : String]
  [restore-current : String]
  [elf? : bool]) : String
  (str_cat.str-cat
    (if elf?
      "    .type tl_alloc_global,@function\n"
      "")
    "    .globl tl_alloc_global
tl_alloc_global:
    pushq %rbx
    pushq %r13
    subq $40, %rsp
"
    save-current
    "    leaq .L_tl_global_aggregate_arena(%rip), %rbx\n"
    select-global
    "    call tl_alloc\n"
    restore-current
    "    addq $40, %rsp
    popq %r13
    popq %rbx
    ret
"
    (if elf?
      "    .size tl_alloc_global, . - tl_alloc_global\n\n"
      "\n")))

(define (compiler-backend-runtime-startup-profile-functions
  [startup-profile : bool]) : String
  (if startup-profile
    "    .text
    .globl tl_startup_profile_process_entry_tick
tl_startup_profile_process_entry_tick:
    movq .L_tl_startup_profile_process_entry_tick(%rip), %rax
    ret

"
    ""))

(define (compiler-backend-runtime-profile-alloc-account
  [size-reg : (& size-reg str)]
  [done-label : String]
  [profile : bool]) : String
  (compiler-backend-runtime-profile-alloc-account-with-scratch
    size-reg
    done-label
    profile
    "%r10"))

(define (compiler-backend-runtime-profile-alloc-account-with-scratch
  [size-reg : (& size-reg str)]
  [done-label : String]
  [profile : bool]
  [scratch-reg : String]) : String
  (if profile
    (str_cat.str-cat
      (str_cat.str-cat
        "    addq "
        size-reg
        ", tl_profile_alloc_total_bytes(%rip)\n    addq "
        size-reg
        ", tl_profile_alloc_live_bytes(%rip)\n")
      (str_cat.str-cat
        "    movq tl_profile_alloc_live_bytes(%rip), "
        scratch-reg
        "\n    cmpq tl_profile_alloc_peak_bytes(%rip), "
        scratch-reg
        "\n    jbe "
        done-label
        "\n    movq "
        scratch-reg
        ", tl_profile_alloc_peak_bytes(%rip)\n"
        done-label
        ":\n"))
    ""))

;; Explicitly aligned allocation separates the logical payload charge from the
;; physical arena claim.  `total` counts the rounded payload once; `live` and
;; `peak` include the padding consumed between the old cursor and aligned end.
;; Reserved/committed mapping capacity is intentionally not profiled.
(define (compiler-backend-runtime-profile-aligned-alloc-account
  [payload-reg : String]
  [claim-reg : String]
  [done-label : String]
  [profile : bool]
  [scratch-reg : String]) : String
  (if profile
    (str_cat.str-cat
      (str_cat.str-cat
        "    addq "
        payload-reg
        ", tl_profile_alloc_total_bytes(%rip)\n    addq ")
      (str_cat.str-cat
        claim-reg
        ", tl_profile_alloc_live_bytes(%rip)\n    movq tl_profile_alloc_live_bytes(%rip), "
        scratch-reg
        "\n")
      (str_cat.str-cat
        "    cmpq tl_profile_alloc_peak_bytes(%rip), "
        scratch-reg
        "\n    jbe "
        done-label)
      (str_cat.str-cat
        "\n    movq "
        scratch-reg
        ", tl_profile_alloc_peak_bytes(%rip)\n"
        (str_cat.str-cat done-label ":\n" "" "")))
    ""))

(define (compiler-backend-runtime-profile-live-sub
  [arena-reg : String]
  [used-reg : String]
  [profile : bool]) : String
  (if profile
    (str_cat.str-cat
      "    movq 16("
      arena-reg
      "), "
      used-reg
      "\n    subq 8("
      arena-reg
      "), "
      used-reg
      "\n    subq "
      used-reg
      ", tl_profile_alloc_live_bytes(%rip)\n")
    ""))

(define (compiler-backend-runtime-profile-live-rewind
  [arena-reg : String]
  [mark-reg : String]
  [used-reg : String]
  [profile : bool]) : String
  (if profile
    (str_cat.str-cat
      "    movq 16("
      arena-reg
      "), "
      used-reg
      "\n    subq "
      mark-reg
      ", "
      used-reg
      "\n    subq "
      used-reg
      ", tl_profile_alloc_live_bytes(%rip)\n")
    ""))

;; The current-arena slot never holds 0 once a thread's TLS is in place: "no
;; arena yet" is `.L_tl_null_arena`, an arena header no allocation ever writes.
;; Its flag word carries the shared bit (1), so an inline fast path, which tests
;; only that bit, takes its slow path, and the null bit (16), by which runtime
;; readers tell it from a real arena. Its current-segment word (56) is 0, which
;; no real arena has. `tl_arena_current` reports it as 0, by a conditional move
;; from its zero first word, and `tl_arena_set` stores it for 0, so arena
;; handles keep 0 for "none". Every thread installs it before its first
;; allocation, so no reader tests for 0; allocators test the null bit only on
;; the shared-arena branch the shared bit already sent them to.
(define (compiler-backend-runtime-null-arena-data [in-bss : bool]) : String
  (str_cat.str-cat
    (if in-bss
      "    .section .bss\n"
      "    .section .rodata\n")
    "    .balign 8
    .globl __tl_null_arena
__tl_null_arena:
.L_tl_null_arena:
"
    (if in-bss
      "    .zero 64\n\n"
      "    .quad 0, 0, 0, 0, 0, 0, 17, 0\n\n")))

(define (compiler-backend-runtime-fast-alloc-function
  [current-arena-load : (& current-arena-load str)]
  [usable-end-offset : (& usable-end-offset str)]
  [size : i64]
  [size-reg : (& size-reg str)]
  [next-reg : (& next-reg str)]
  [profile : bool]) : String
  (let
    [size-text : String (string.int->string size)]
    [size-imm : String (str_cat.str-cat "$" size-text)]
    [label : String (compiler-backend-runtime-fast-alloc-label size false)]
    [slow-label : String (str_cat.str-cat label "_slow")]
    [atomic-label : String (str_cat.str-cat label "_atomic")]
    [atomic-cas-label : String (str_cat.str-cat label "_atomic_cas")]
    [atomic-profile-label : String
      (str_cat.str-cat label "_atomic_profile_done")]
    [profile-label : String (str_cat.str-cat label "_profile_done")]
    ;; No null test: with no arena the slot holds the null-arena sentinel, whose
    ;; shared bit takes the atomic branch below and whose zero current segment
    ;; sends it on to `tl_alloc`.
    [prologue : String (str_cat.str-cat label ":\n" current-arena-load)]
    [ordinary-body-a : String
      (str_cat.str-cat
        "    movq 56(%r8), %r9
    testq $1, 48(%r8)
    jnz "
        atomic-label
        "
    movq 16(%r9), %rax")]
    [ordinary-body-b : String
      (str_cat.str-cat "\n    leaq " size-text "(%rax), " next-reg)]
    ;; No wrap guard: `size` is one of the fixed 8..64 stub sizes, and the bump
    ;; cursor is a canonical user-space arena address, so `cursor + size` cannot
    ;; carry past 2^64. The general variable-size `tl_alloc` keeps its guard
    ;; because its size argument is caller-supplied. Only the usable-end bound
    ;; below can fail, and it routes to the same slow path.
    [ordinary-body-c : String
      (str_cat.str-cat "\n    cmpq " usable-end-offset "(%r9), " next-reg)]
    [ordinary-body-d : String
      (str_cat.str-cat "\n    ja " slow-label "\n    movq " next-reg)]
    [ordinary-body : String
      (str_cat.str-cat
        ordinary-body-a
        ordinary-body-b
        ordinary-body-c
        ordinary-body-d
        ", 16(%r9)\n")]
    [ordinary-profile : String
      (compiler-backend-runtime-profile-alloc-account
        size-imm
        profile-label
        profile)]
    ;; Only the null-arena sentinel has a zero current segment; it arrives here
    ;; through its shared bit and leaves for `tl_alloc`.
    [atomic-body-a : String
      (str_cat.str-cat
        "    ret
"
        atomic-label
        ":
    movq 56(%r8), %r9
    testq %r9, %r9
    jz "
        slow-label
        "
    movq 16(%r9), %rax
"
        atomic-cas-label)]
    [atomic-body-b : String
      (str_cat.str-cat ":\n    leaq " size-text "(%rax), " next-reg)]
    ;; Same fixed-size wrap argument as the ordinary body above.
    [atomic-body-c : String ""]
    [atomic-body-d : String
      (str_cat.str-cat
        "\n    cmpq "
        usable-end-offset
        "(%r9), "
        next-reg
        "\n    ja "
        slow-label)]
    [atomic-body-e : String
      (str_cat.str-cat
        "\n    lock cmpxchgq "
        next-reg
        ", 16(%r9)\n    jne "
        atomic-cas-label)]
    [atomic-body : String
      (str_cat.str-cat
        atomic-body-a
        atomic-body-b
        atomic-body-c
        atomic-body-d
        atomic-body-e
        "\n")]
    [atomic-profile : String
      (compiler-backend-runtime-profile-alloc-account
        size-imm
        atomic-profile-label
        profile)]
    [slow-body : String
      (str_cat.str-cat
        "    ret
"
        slow-label
        ":\n    movq $"
        size-text
        ", "
        size-reg
        "\n    jmp tl_alloc\n")]
    (str_cat.str-cat
      prologue
      ordinary-body
      ordinary-profile
      atomic-body
      atomic-profile
      slow-body)))

;; One bump stub per size class 8, 16, ..., 64.
(define (compiler-backend-runtime-fast-alloc-functions
  [current-arena-load : (& str)]
  [usable-end-offset : (& str)]
  [size-reg : (& str)]
  [next-reg : (& str)]
  [profile : bool]) : String
  (let
    [out : String ""]
    [size : i64 8]
    (while (<= size 64)
      (set!
        out
        (str_cat.str-cat
          out
          (compiler-backend-runtime-fast-alloc-function
            current-arena-load
            usable-end-offset
            size
            size-reg
            next-reg
            profile)
          ""
          ""))
      (+= size 8))
    out))

;; `tl_alloc_zeroed(bytes)`, which the backend calls in place of a `tl_alloc`
;; directly followed by `tl_array_zero` of the same buffer and byte count. It is
;; `tl_alloc`'s ordinary bump with the fill (or its virgin-arena skip, as in
;; `tl_array_zero`) done in place for every size, including `<64 B`. A size that
;; overflows leaves for `abort-label`, a shared arena for `atomic-label` and an
;; exhausted segment for `new-label`, each in `tl_alloc`'s own register state at
;; that branch (rounded size in `size-reg`, arena in %r8) with the byte count in
;; %rdx. `slow-body` defines those labels; it may return through
;; `.L_tl_alloc_zeroed_check` with the buffer in %rax, the current segment in
;; %r9 and the unrounded byte count in %rdx. `zero-size-takes-slot` mirrors a
;; `tl_alloc` that rounds a zero-byte request up to one slot. The fill uses only
;; SysV/Win64 volatile registers (%rcx, %r8, %xmm0) and never clobbers %rdi;
;; `<64 B` uses exact overlapping 8B/4B/2B/1B immediate-zero stores to avoid
;; 16B STLF stalls on 8B-read structs while minimizing Ir, and `>=64 B` uses
;; 128B-unrolled SSE2 `movups` with an overlapping 64B tail.
(define (compiler-backend-runtime-alloc-zeroed-function
  [current-arena-load : (& current-arena-load str)]
  [usable-end-offset : (& usable-end-offset str)]
  [size-reg : (& size-reg str)]
  [zero-size-takes-slot : bool]
  [profile : bool]
  [abort-label : (& abort-label str)]
  [atomic-label : (& atomic-label str)]
  [new-label : (& new-label str)]
  [slow-body : String]) : String
  (let
    [round : String
      (if zero-size-takes-slot
        (str_cat.str-cat "    cmpq $1, %rdx\n    adcq $7, " size-reg "\n")
        (str_cat.str-cat "    addq $7, " size-reg "\n"))]
    [head : String
      (str_cat.str-cat
        "tl_alloc_zeroed:\n    movq "
        size-reg
        ", %rdx\n"
        round
        "    jc "
        abort-label
        "\n    andq $-8, "
        size-reg
        "\n"
        current-arena-load)]
    [bump : String
      (str_cat.str-cat
        (str_cat.str-cat
          "    testq $1, 48(%r8)\n    jnz "
          atomic-label
          "\n    movq 56(%r8), %r9\n    movq 16(%r9), %rax\n    movq %rax, %r10\n    addq "
          size-reg
          ", %r10\n    jc "
          abort-label)
        "\n    cmpq "
        usable-end-offset
        "(%r9), %r10\n    ja "
        new-label
        "\n    movq %r10, 16(%r9)\n")]
    [account : String
      (compiler-backend-runtime-profile-alloc-account
        size-reg
        ".L_tl_alloc_zeroed_profile_done"
        profile)]
    [fill : String
      ".L_tl_alloc_zeroed_check:
    testq $5, 48(%r9)
    jnz .L_tl_alloc_zeroed_fill
    ret
.L_tl_alloc_zeroed_fill:
    cmpq $64, %rdx
    jae .L_tl_alloc_zeroed_bulk
    cmpq $16, %rdx
    ja .L_tl_alloc_zeroed_gt16
    cmpq $8, %rdx
    jb .L_tl_alloc_zeroed_lt8
    movq $0, (%rax)
    movq $0, -8(%rax,%rdx)
    ret
.L_tl_alloc_zeroed_gt16:
    cmpq $32, %rdx
    ja .L_tl_alloc_zeroed_gt32
    movq $0, (%rax)
    movq $0, 8(%rax)
    movq $0, -16(%rax,%rdx)
    movq $0, -8(%rax,%rdx)
    ret
.L_tl_alloc_zeroed_gt32:
    movq $0, (%rax)
    movq $0, 8(%rax)
    movq $0, 16(%rax)
    movq $0, 24(%rax)
    movq $0, -32(%rax,%rdx)
    movq $0, -24(%rax,%rdx)
    movq $0, -16(%rax,%rdx)
    movq $0, -8(%rax,%rdx)
    ret
.L_tl_alloc_zeroed_lt8:
    cmpq $4, %rdx
    jb .L_tl_alloc_zeroed_lt4
    movl $0, (%rax)
    movl $0, -4(%rax,%rdx)
    ret
.L_tl_alloc_zeroed_lt4:
    cmpq $2, %rdx
    jb .L_tl_alloc_zeroed_lt2
    movw $0, (%rax)
    movw $0, -2(%rax,%rdx)
    ret
.L_tl_alloc_zeroed_lt2:
    testq %rdx, %rdx
    jz .L_tl_alloc_zeroed_done
    movb $0, (%rax)
.L_tl_alloc_zeroed_done:
    ret
.L_tl_alloc_zeroed_bulk:
    pxor %xmm0, %xmm0
    cmpq $128, %rdx
    jb .L_tl_alloc_zeroed_64_127
    movq %rax, %r8
    movq %rdx, %rcx
    subq $128, %rcx
.L_tl_alloc_zeroed_128:
    movups %xmm0, (%r8)
    movups %xmm0, 16(%r8)
    movups %xmm0, 32(%r8)
    movups %xmm0, 48(%r8)
    movups %xmm0, 64(%r8)
    movups %xmm0, 80(%r8)
    movups %xmm0, 96(%r8)
    movups %xmm0, 112(%r8)
    addq $128, %r8
    subq $128, %rcx
    jae .L_tl_alloc_zeroed_128
    addq $128, %rcx
    jz .L_tl_alloc_zeroed_bulk_done
    cmpq $64, %rcx
    jbe .L_tl_alloc_zeroed_tail64
    movups %xmm0, (%r8)
    movups %xmm0, 16(%r8)
    movups %xmm0, 32(%r8)
    movups %xmm0, 48(%r8)
.L_tl_alloc_zeroed_tail64:
    movups %xmm0, -64(%rax,%rdx)
    movups %xmm0, -48(%rax,%rdx)
    movups %xmm0, -32(%rax,%rdx)
    movups %xmm0, -16(%rax,%rdx)
.L_tl_alloc_zeroed_bulk_done:
    ret
.L_tl_alloc_zeroed_64_127:
    movups %xmm0, (%rax)
    movups %xmm0, 16(%rax)
    movups %xmm0, 32(%rax)
    movups %xmm0, 48(%rax)
    movups %xmm0, -64(%rax,%rdx)
    movups %xmm0, -48(%rax,%rdx)
    movups %xmm0, -32(%rax,%rdx)
    movups %xmm0, -16(%rax,%rdx)
    ret
"]
    (str_cat.str-cat head bump account fill slow-body)))

;; `tl_alloc_tail(end, delta)`: claim the `delta` bytes at `end` (in `end-reg`
;; and `delta-reg`; `delta` is a multiple of the 8-byte granule) only when
;; `end` is the current arena segment's bump cursor, i.e. when the caller's
;; buffer that ends at `end` is the segment's last allocation. It returns
;; `end` when it claimed the bytes and 0 otherwise, claiming nothing then.
;; `delta` 0 succeeds without moving the cursor. A shared arena claims with
;; `lock cmpxchg`, `end` being the expected cursor; the null arena (flag 16)
;; never matches. A claim past the segment's usable end leaves for
;; `grow-label` with the new end in %r10 and the segment in %r9; `grow-body`
;; defines that label when it is not the failure exit.
(define (compiler-backend-runtime-alloc-tail-function
  [current-arena-load : (& current-arena-load str)]
  [usable-end-offset : (& usable-end-offset str)]
  [end-reg : (& end-reg str)]
  [delta-reg : (& delta-reg str)]
  [elf? : bool]
  [profile : bool]
  [grow-label : (& grow-label str)]
  [grow-body : String]) : String
  (let
    [new-end : String
      (str_cat.str-cat
        (str_cat.str-cat "    movq " end-reg ", %r10\n    addq " delta-reg)
        ", %r10\n    jc .L_tl_alloc_tail_fail\n    cmpq "
        usable-end-offset
        "(%r9), %r10\n    ja ")]
    (str_cat.str-cat
      (str_cat.str-cat
        "    .globl tl_alloc_tail\n"
        (compiler-backend-runtime-elf-type elf? "tl_alloc_tail")
        "tl_alloc_tail:\n"
        current-arena-load
        "    movq 56(%r8), %r9\n    testq $1, 48(%r8)\n    jnz .L_tl_alloc_tail_atomic\n    cmpq 16(%r9), ")
      (str_cat.str-cat
        end-reg
        "\n    jne .L_tl_alloc_tail_fail\n"
        new-end
        grow-label
        "\n    movq %r10, 16(%r9)\n")
      (str_cat.str-cat
        (compiler-backend-runtime-profile-alloc-account
          delta-reg
          ".L_tl_alloc_tail_profile_done"
          profile)
        "    movq "
        end-reg
        ", %rax\n    ret\n.L_tl_alloc_tail_atomic:\n    testb $16, 48(%r8)\n    jnz .L_tl_alloc_tail_fail\n    movq ")
      (str_cat.str-cat
        end-reg
        ", %rax\n"
        new-end
        ".L_tl_alloc_tail_fail\n    lock cmpxchgq %r10, 16(%r9)\n    jne .L_tl_alloc_tail_fail\n")
      (str_cat.str-cat
        (compiler-backend-runtime-profile-alloc-account
          delta-reg
          ".L_tl_alloc_tail_profile_atomic_done"
          profile)
        "    ret\n.L_tl_alloc_tail_fail:\n    xorl %eax, %eax\n    ret\n"
        grow-body
        (compiler-backend-runtime-elf-size elf? "tl_alloc_tail")))))

(define (compiler-backend-runtime-region-mark-functions
  [current-arena-load : String]) : String
  (str_cat.str-cat
    "    .globl tl_region_mark
tl_region_mark:
"
    current-arena-load
    "    testb $16, 48(%rax)
    jnz .L_tl_region_mark_zero
.L_tl_region_mark_current:
    movq 56(%rax), %rax
.L_tl_region_mark_read:
    movq 16(%rax), %rax
    ret
.L_tl_region_mark_zero:
    xorq %rax, %rax
    ret

"))

(define (compiler-backend-runtime-profile-functions) : String
  "    .globl tl_profile_alloc_total
tl_profile_alloc_total:
    movq tl_profile_alloc_total_bytes(%rip), %rax
    ret

    .globl tl_profile_alloc_live
tl_profile_alloc_live:
    movq tl_profile_alloc_live_bytes(%rip), %rax
    ret

    .globl tl_profile_alloc_peak
tl_profile_alloc_peak:
    movq tl_profile_alloc_peak_bytes(%rip), %rax
    ret

    .globl tl_profile_alloc_reset_peak
tl_profile_alloc_reset_peak:
    movq tl_profile_alloc_live_bytes(%rip), %rax
    movq %rax, tl_profile_alloc_peak_bytes(%rip)
    xorq %rax, %rax
    ret

")

(define (compiler-backend-runtime-elf-type [elf? : bool] [sym : (& str)]) : String
  (if elf?
    (str_cat.str-cat "    .type " sym ",@function\n")
    ""))

(define (compiler-backend-runtime-elf-size [elf? : bool] [sym : (& str)]) : String
  (if elf?
    (str_cat.str-cat "    .size " sym ", . - " sym "\n")
    ""))

(define (rt-atomic-spinlock [prefix : (& str)] [win? : bool]) : String
  (compiler-backend-runtime-sub3
    (str_cat.str-cat
      "PREFIX_ENTRY:\n"
      (if win?
        "    movq -24(%rbp), %r9\n"
        "")
      "    movq $1, %rax
    movq $3, REG
    lock cmpxchgq REG, 48(%r9)
    je PREFIX_locked
    pause
    jmp PREFIX_ENTRY
PREFIX_locked:
    movq 56(%r9), %r8
    movq 16(%r8), %rax
PREFIX_locked_cas:
")
    "PREFIX"
    prefix
    "ENTRY"
    (if win?
      "lock"
      "new_arena")
    "REG"
    (if win?
      "%r10"
      "%rcx")))

(define (compiler-backend-runtime-arena-basic-functions
  [arg-reg : (& str)]
  [load-current : (& str)]
  [store-current : (& str)]
  [elf? : bool]) : String
  (str_cat.str-cat
    "    .globl tl_arena_current\n"
    (compiler-backend-runtime-elf-type elf? "tl_arena_current")
    "tl_arena_current:\n"
    load-current
    "    testb $16, 48(%rax)
    cmovnzq .L_tl_null_arena(%rip), %rax
    ret
"
    (compiler-backend-runtime-elf-size elf? "tl_arena_current")
    "
    .globl tl_arena_set
"
    (compiler-backend-runtime-elf-type elf? "tl_arena_set")
    (compiler-backend-runtime-replace-ref
      "tl_arena_set:
    leaq .L_tl_null_arena(%rip), %rax
    testq ARG, ARG
    cmovzq %rax, ARG
    movq 40(ARG), %rax
    testq %rax, %rax
    jz .L_tl_arena_set_store
    movq %rax, ARG
.L_tl_arena_set_store:
"
      "ARG"
      arg-reg)
    store-current
    "    ret\n"
    (compiler-backend-runtime-elf-size elf? "tl_arena_set")
    "
    .globl tl_arena_poison_enable
"
    (compiler-backend-runtime-elf-type elf? "tl_arena_poison_enable")
    "tl_arena_poison_enable:
    movq $1, .L_tl_arena_poison_enabled(%rip)
    ret
"
    (compiler-backend-runtime-elf-size elf? "tl_arena_poison_enable")
    "\n"))

;; Fill `count` pointer-sized slots at `buf` with `value`, one instruction per
;; slot under the deterministic instruction-count gate (`rep stosq` is one Ir
;; per iteration). Deliberately not `tl_array_zero` (no virgin-arena skip);
;; the explicit `jle` guards unsigned `%rcx` against non-positive counts.
(define (compiler-backend-runtime-mem-fill8-body [elf? : bool]) : String
  (compiler-backend-runtime-sub2
    (str_cat.str-cat
      "    .globl tl_mem_fill8
tl_mem_fill8:
    testq CNT, CNT
    jle .Ltl_mem_fill8_done
"
      (if elf?
        ""
        "    pushq %rdi
    movq %rcx, %rdi
")
      "    movq CNT, %rcx
    movq VAL, %rax
    rep stosq
"
      (if elf?
        ""
        "    popq %rdi\n")
      ".Ltl_mem_fill8_done:
    ret
")
    "CNT"
    (if elf?
      "%rsi"
      "%rdx")
    "VAL"
    (if elf?
      "%rdx"
      "%r8")))

;; Arena pages arrive zeroed from the OS and bump forward until
;; `tl_region_reset` marks the arena reused (flags bit 2). While virgin and
;; non-atomic, fills of >=64 bytes are a no-op; smaller fills skip the check.
(define (compiler-backend-runtime-array-zero-body
  [elf? : bool]
  [current-arena-load : (& str)]) : String
  (str_cat.str-cat
    "    .globl tl_array_zero\n"
    (compiler-backend-runtime-elf-type elf? "tl_array_zero")
    (compiler-backend-runtime-replace-ref
      (str_cat.str-cat
        "tl_array_zero:
    cmpq $64, CNT
    jb .Ltl_array_zero_fill
"
        current-arena-load
        "    testq %r8, %r8
    jz .Ltl_array_zero_fill
    movq 56(%r8), %r8
    testq %r8, %r8
    jz .Ltl_array_zero_fill
    testq $5, 48(%r8)
    jnz .Ltl_array_zero_fill
    ret
.Ltl_array_zero_fill:
"
        (if elf?
          ""
          "    pushq %rdi
    movq %rcx, %rdi
")
        "    movq CNT, %rcx
    shrq $3, %rcx
    xorl %eax, %eax
    rep stosq
    movq CNT, %rcx
    andq $7, %rcx
    rep stosb
"
        (if elf?
          ""
          "    popq %rdi\n")
        "    ret\n")
      "CNT"
      (if elf?
        "%rsi"
        "%rdx"))
    (compiler-backend-runtime-elf-size elf? "tl_array_zero")))