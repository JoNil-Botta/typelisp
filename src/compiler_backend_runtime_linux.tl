;; compiler_backend_runtime_linux.tl - Linux backend runtime leaf emitter.
(import compiler_backend_runtime_common as runtime_common)
(import compiler_backend_runtime_prune as runtime_prune)
(import compiler_backend_runtime_sanitize as sanitize)
(import compiler_x64_executable_template as x64_template)
(import compiler_x64_executable_template_catalog as x64_catalog)
(import stdlib.str_cat_runtime as str_cat)

;; `tl_thread_init` maps a zeroed TLS block for the freestanding Linux entry
;; and each clone worker, then stores the null arena itself. Only a TLS block
;; that a CRT or the dynamic loader builds copies the `.tdata` initial value,
;; so a freestanding image keeps the arena word in `.tbss`. It then has no
;; `.tdata` and no RELRO page to pad for it.
(define (compiler-backend-runtime-arena-data
  [arena-debug : bool]
  [backtrace : bool]
  [freestanding : bool]
  [null-arena-in-bss : bool]) : String
  (str_cat.str-cat
    (if freestanding
      "    .section .tbss,\"awT\",@nobits\n"
      "    .section .tdata,\"awT\",@progbits\n")
    "    .balign 8
    .globl tl_current_arena
tl_current_arena:
"
    (if freestanding
      "    .zero 8\n"
      "    .quad .L_tl_null_arena\n")
    "    .section .tbss,\"awT\",@nobits
    .balign 8
    .globl tl_thread_local_word
tl_thread_local_word:
    .zero 8
"
    (if backtrace
      "    .globl tl_backtrace_stack_low
tl_backtrace_stack_low:
    .zero 8
    .globl tl_backtrace_stack_high
tl_backtrace_stack_high:
    .zero 8
"
      "")
    "\n"
    (runtime_common.compiler-backend-runtime-null-arena-data null-arena-in-bss)
    (runtime_common.compiler-backend-runtime-arena-poison-data arena-debug)))

(define (compiler-backend-current-arena-load [dst : String]) : String
  (str_cat.str-cat "    movq %fs:tl_current_arena@tpoff, " dst "\n"))

(define (compiler-backend-current-arena-store [src : String]) : String
  (str_cat.str-cat "    movq " src ", %fs:tl_current_arena@tpoff\n"))

;; Offset in an arena segment header of the bound an inline bump allocation
;; must stay below: the segment's fixed end.
(define (compiler-backend-runtime-usable-end-offset) : String
  "24")

(define (compiler-backend-runtime-fast-alloc-functions
  [size-reg : String]
  [next-reg : String]
  [profile : bool]) : String
  (runtime_common.compiler-backend-runtime-fast-alloc-functions
    (& (compiler-backend-current-arena-load "%r8"))
    (& (compiler-backend-runtime-usable-end-offset))
    (& size-reg)
    (& next-reg)
    profile))

;; tl_region_mark's body is the target-neutral recipe, which also feeds the
;; Windows COFF leaf, so its ELF symbol directives are added by this Linux
;; wrapper instead of inside the shared emitter. `.type` ahead of the recipe's
;; own `.globl` is equivalent to the adjacent-to-label placement used for every
;; other helper, and needs no anchor text that could silently stop matching;
;; `.size` closes the symbol after the recipe's last emitted byte. The wrapper
;; contributes these two lines and nothing else, so deleting every `.type` /
;; `.size` line restores the recipe's text byte for byte.
;;
(define (compiler-backend-runtime-region-mark-functions) : String
  (str_cat.str-cat
    "    .type tl_region_mark,@function\n"
    (runtime_common.compiler-backend-runtime-region-mark-functions
      (compiler-backend-current-arena-load "%rax"))
    "    .size tl_region_mark, . - tl_region_mark\n"))

(define (compiler-backend-runtime-data
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]
  [freestanding : bool]) : String
  (let
    [data : String
      (runtime_common.compiler-backend-runtime-common-data
        features
        (compiler-backend-runtime-arena-data
          (runtime_common.compiler-backend-runtime-arena-debug-text?
            features.arena-debug)
          features.backtrace
          freestanding
          (and freestanding (not features.arena-debug))))]
    (if (runtime_common.compiler-backend-runtime-features-leaf? features 64)
      (sanitize.runtime-sanitize-data data)
      data)))

(define (compiler-backend-runtime-linux-map-arena-chunk) : String
  ;; The slow paths pass the previous chunk in %rdi (zero for the null arena)
  ;; and the space needed including the header and any alignment slack in %rsi.
  ;; Return the mapping in %rax and its exact page-rounded length in %rsi.
  ;; Return SF set on failure, so the caller can branch after restoring registers.
  ;; Clobber %r8 with fd -1 for MAP_ANONYMOUS. Valgrind inspects the fd.
  ;; A successful mapping guarantees that the checked request and all header
  ;; and cursor addresses fit inside a zero-filled userspace range.
  ;; The implicit thread arena starts at its steady-state size. Explicit
  ;; compact arenas double their previous mapping, up to 64 MiB.
  ;; MADV_NOHUGEPAGE is best effort on mappings large enough for a 2 MiB THP.
  ;; The successful mmap length is below the userspace limit, so testing its
  ;; upper bits clears SF. The madvise syscall preserves the user flags.
  ".L_tl_arena_map_chunk:
    testq %rdi, %rdi
    jnz .L_tl_arena_map_grow
    cmpq $0x4000000, %rsi
    ja .L_tl_arena_map_round
    movl $0x4000000, %esi
.L_tl_arena_mmap:
    movq $3, %rdx
    movq $0x22, %r10
    movq $-1, %r8
    xorq %r9, %r9
    movq $9, %rax
    syscall
    testq %rax, %rax
    js .L_tl_arena_map_done
    testq $-0x200000, %rsi
    jz .L_tl_arena_map_done
    movq %rax, %rdi
    movl $15, %edx
    movl $28, %eax
    syscall
    movq %rdi, %rax
.L_tl_arena_map_done:
    ret
.L_tl_arena_map_grow:
    movl $0x4000000, %eax
    movq 24(%rdi), %rcx
    subq %rdi, %rcx
    xorq %rdi, %rdi
    cmpq $0x2000000, %rcx
    jae .L_tl_arena_map_len
    leaq (%rcx,%rcx), %rax
.L_tl_arena_map_len:
    cmpq %rax, %rsi
    cmovbq %rax, %rsi
    jbe .L_tl_arena_mmap
.L_tl_arena_map_round:
    addq $4095, %rsi
    jc .L_tl_arena_map_overflow
    andq $-4096, %rsi
    jmp .L_tl_arena_mmap
.L_tl_arena_map_overflow:
    orq $-1, %rax
    ret

")

(define (compiler-backend-runtime-linux-alloc-functions-base
  [profile : bool]
  [arena-debug : bool]) : String
  (let
    [fast-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%rdi"
        ".L_tl_alloc_profile_fast_done"
        profile)]
    [atomic-fast-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%rdi"
        ".L_tl_alloc_profile_atomic_fast_done"
        profile)]
    [atomic-locked-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%rdi"
        ".L_tl_alloc_profile_atomic_locked_done"
        profile)]
    [atomic-new-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%rsi"
        ".L_tl_alloc_profile_atomic_new_done"
        profile)]
    [new-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%rsi"
        ".L_tl_alloc_profile_new_done"
        profile)]
    [prefix : String
      (str_cat.str-cat
        (compiler-backend-runtime-fast-alloc-functions "%rdi" "%rcx" profile)
        "    .globl tl_alloc
    .type tl_alloc,@function
tl_alloc:
    addq $7, %rdi
    jc .L_tl_alloc_abort
    andq $-8, %rdi
    movq %fs:tl_current_arena@tpoff, %r8
    testq $1, 48(%r8)
    jnz .L_tl_alloc_atomic
    movq 56(%r8), %r9
    movq 16(%r9), %rcx
    movq %rcx, %rax
    addq %rdi, %rcx
    jc .L_tl_alloc_abort
    cmpq 24(%r9), %rcx
    ja .L_tl_alloc_new_arena
    movq %rcx, 16(%r9)
"
        "")]
    [atomic-fast-asm : String
      "    ret
.L_tl_alloc_atomic:
    testb $16, 48(%r8)
    jnz .L_tl_alloc_new_arena
    movq %r8, %r9
    movq 56(%r9), %r8
    movq 16(%r8), %rax
.L_tl_alloc_atomic_cas:
    movq %rax, %rcx
    addq %rdi, %rcx
    jc .L_tl_alloc_abort
    cmpq 24(%r8), %rcx
    ja .L_tl_alloc_atomic_new_arena
    lock cmpxchgq %rcx, 16(%r8)
    jne .L_tl_alloc_atomic_cas
"]
    [atomic-lock-asm : String
      "    ret
.L_tl_alloc_atomic_new_arena:
    movq $1, %rax
    movq $3, %rcx
    lock cmpxchgq %rcx, 48(%r9)
    je .L_tl_alloc_atomic_locked
    pause
    jmp .L_tl_alloc_atomic_new_arena
.L_tl_alloc_atomic_locked:
    movq 56(%r9), %r8
    movq 16(%r8), %rax
.L_tl_alloc_atomic_locked_cas:
    movq %rax, %rcx
    addq %rdi, %rcx
    jc .L_tl_alloc_atomic_abort_locked
    cmpq 24(%r8), %rcx
    ja .L_tl_alloc_atomic_map
    lock cmpxchgq %rcx, 16(%r8)
    jne .L_tl_alloc_atomic_locked_cas
    movq $1, 48(%r9)
"]
    [atomic-map-asm : String
      "    ret
.L_tl_alloc_atomic_abort_locked:
    movq $1, 48(%r9)
    jmp .L_tl_alloc_abort
.L_tl_alloc_atomic_map:
    movq %rdi, %rsi
    addq $64, %rsi
    jc .L_tl_alloc_atomic_abort_locked
    push %r9
    push %rdi
    movq %r8, %rdi
    call .L_tl_arena_map_chunk
    leaq (%rax,%rsi), %rcx
    pop %rsi
    pop %r9
    js .L_tl_alloc_atomic_abort_locked
    movq 56(%r9), %r8
    movq %r8, 0(%rax)
    movq %r9, 40(%rax)
    movq $1, 48(%rax)
    leaq 64(%rax), %r8
    movq %r8, 8(%rax)
    movq %rcx, 24(%rax)
    leaq (%r8,%rsi), %rcx
    movq %rcx, 16(%rax)
    movq %rax, 56(%r9)
    movq $1, 48(%r9)
    movq %r8, %rax
"]
    [ordinary-new-asm : String
      (str_cat.str-cat
        "    ret
.L_tl_alloc_new_arena:
    movq %rdi, %rsi
    addq $64, %rsi
    jc .L_tl_alloc_abort
    push %rdi
    movq 56(%r8), %rdi
    call .L_tl_arena_map_chunk
    leaq (%rax,%rsi), %rcx
    pop %rsi
    js .L_tl_alloc_abort
    movq %fs:tl_current_arena@tpoff, %r8
    movq 56(%r8), %r10
    testb $16, 48(%r8)
"
        (if arena-debug
          (str_cat.str-cat
            "    jz .L_tl_alloc_root_ready\n"
            (compiler-backend-runtime-linux-register-root-hook arena-debug)
            "    movq %rax, %r8\n.L_tl_alloc_root_ready:\n")
          "    cmovnzq %rax, %r8\n")
        "    movq %r10, 0(%rax)
    movq %r8, 40(%rax)
    movq %rax, 56(%r8)
    leaq 64(%rax), %r9
    movq %r9, 8(%rax)
    movq %rcx, 24(%rax)
    leaq (%r9,%rsi), %rcx
    movq %rcx, 16(%rax)
    movq %r8, %fs:tl_current_arena@tpoff
    movq %r9, %rax
")]
    ;; `.L_tl_alloc_abort` is tl_alloc's own out-of-line stub, so the symbol
    ;; extent closes after it -- the last byte this block emits.
    [tail-asm : String
      "    ret
.L_tl_alloc_abort:
    jmp tl_oom_abort
    .size tl_alloc, . - tl_alloc

"]
    (str_cat.str-cat
      prefix
      fast-profile
      atomic-fast-asm
      atomic-fast-profile
      atomic-lock-asm
      atomic-locked-profile
      atomic-map-asm
      atomic-new-profile
      ordinary-new-asm
      new-profile
      tail-asm)))

(define (compiler-backend-runtime-linux-aligned-alloc-functions-base
  [profile : bool]
  [arena-debug : bool]) : String
  (let
    [ordinary-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%rdi"
        ".L_tl_alloc_aligned_profile_fast_done"
        profile
        "%r10")]
    [atomic-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%rdi"
        ".L_tl_alloc_aligned_profile_atomic_done"
        profile
        "%r10")]
    [atomic-locked-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%rdi"
        ".L_tl_alloc_aligned_profile_atomic_locked_done"
        profile
        "%r10")]
    [atomic-new-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%r10"
        ".L_tl_alloc_aligned_profile_atomic_new_done"
        profile
        "%rdi")]
    [new-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%r10"
        ".L_tl_alloc_aligned_profile_new_done"
        profile
        "%rdi")]
    (str_cat.str-cat
      "    .globl tl_alloc_aligned
    .type tl_alloc_aligned,@function
tl_alloc_aligned:
    testq %rdi, %rdi
    js .L_tl_alloc_aligned_abort
    jnz .L_tl_alloc_aligned_size_ready
    movq $1, %rdi
.L_tl_alloc_aligned_size_ready:
    addq $7, %rdi
    jc .L_tl_alloc_aligned_abort
    jo .L_tl_alloc_aligned_abort
    andq $-8, %rdi
    movq %rdi, %rdx
    testq %rsi, %rsi
    jz .L_tl_alloc_aligned_abort
    cmpq $4096, %rsi
    ja .L_tl_alloc_aligned_abort
    movq %rsi, %r11
    decq %r11
    testq %rsi, %r11
    jnz .L_tl_alloc_aligned_abort
    movq %fs:tl_current_arena@tpoff, %r8
    movq 56(%r8), %r9
    testq $1, 48(%r8)
    jnz .L_tl_alloc_aligned_atomic
.L_tl_alloc_aligned_ordinary_retry:
    movq 16(%r9), %r10
    movq %r10, %rax
    addq %r11, %rax
    jc .L_tl_alloc_aligned_abort
    movq %r11, %rdi
    notq %rdi
    andq %rdi, %rax
    movq %rax, %rdi
    addq %rdx, %rdi
    jc .L_tl_alloc_aligned_abort
    cmpq 24(%r9), %rdi
    ja .L_tl_alloc_aligned_new_arena
    movq %rdi, 16(%r9)
    subq %r10, %rdi
"
      ordinary-profile
      "    ret
.L_tl_alloc_aligned_atomic:
    testb $16, 48(%r8)
    jnz .L_tl_alloc_aligned_new_arena
    movq %r8, %r9
    movq 56(%r9), %r8
    movq 16(%r8), %rax
.L_tl_alloc_aligned_atomic_cas:
    movq %rax, %rcx
    addq %r11, %rcx
    jc .L_tl_alloc_aligned_abort
    movq %r11, %rdi
    notq %rdi
    andq %rdi, %rcx
    movq %rcx, %rdi
    addq %rdx, %rdi
    jc .L_tl_alloc_aligned_abort
    cmpq 24(%r8), %rdi
    ja .L_tl_alloc_aligned_atomic_new_arena
    lock cmpxchgq %rdi, 16(%r8)
    jne .L_tl_alloc_aligned_atomic_cas
    subq %rax, %rdi
"
      (str_cat.str-cat
        atomic-profile
        "    movq %rcx, %rax
    ret
.L_tl_alloc_aligned_atomic_new_arena:
    movq $1, %rax
    movq $3, %rcx
    lock cmpxchgq %rcx, 48(%r9)
    je .L_tl_alloc_aligned_atomic_locked
    pause
    jmp .L_tl_alloc_aligned_atomic_new_arena
.L_tl_alloc_aligned_atomic_locked:
    movq 56(%r9), %r8
    movq 16(%r8), %rax
.L_tl_alloc_aligned_atomic_locked_cas:
    movq %rax, %rcx
    addq %r11, %rcx
    jc .L_tl_alloc_aligned_abort_locked
    movq %r11, %rdi
    notq %rdi
    andq %rdi, %rcx
    movq %rcx, %rdi
    addq %rdx, %rdi
    jc .L_tl_alloc_aligned_abort_locked
    cmpq 24(%r8), %rdi
    ja .L_tl_alloc_aligned_atomic_map
    lock cmpxchgq %rdi, 16(%r8)
    jne .L_tl_alloc_aligned_atomic_locked_cas
    movq $1, 48(%r9)
    subq %rax, %rdi
"
        atomic-locked-profile
        "    movq %rcx, %rax
    ret
.L_tl_alloc_aligned_abort_locked:
    movq $1, 48(%r9)
    jmp .L_tl_alloc_aligned_abort
.L_tl_alloc_aligned_atomic_map:
    movq %rdx, %r10
    addq %r11, %r10
    jc .L_tl_alloc_aligned_abort_locked
    addq $64, %r10
    jc .L_tl_alloc_aligned_abort_locked
    pushq %r9
    pushq %rdx
    pushq %r11
    movq %r8, %rdi
    movq %r10, %rsi
    call .L_tl_arena_map_chunk
    popq %r11
    popq %rdx
    popq %r9
    js .L_tl_alloc_aligned_abort_locked
    leaq (%rax,%rsi), %rdi
    movq 56(%r9), %r8
    movq %r8, 0(%rax)
    movq %r9, 40(%rax)
    movq $1, 48(%rax)
    leaq 64(%rax), %rcx
    movq %rcx, 8(%rax)
    movq %rdi, 24(%rax)
    leaq (%rcx,%r11), %rsi
    movq %r11, %r10
    notq %r10
    andq %r10, %rsi
    leaq (%rsi,%rdx), %r10
    movq %r10, 16(%rax)
    movq %rax, 56(%r9)
    movq $1, 48(%r9)
    subq %rcx, %r10
"
        (str_cat.str-cat
          atomic-new-profile
          "    movq %rsi, %rax
    ret
.L_tl_alloc_aligned_new_arena:
    movq %rdx, %r10
    addq %r11, %r10
    jc .L_tl_alloc_aligned_abort
    addq $64, %r10
    jc .L_tl_alloc_aligned_abort
    pushq %rdx
    pushq %r11
    movq %r9, %rdi
    movq %r10, %rsi
    call .L_tl_arena_map_chunk
    popq %r11
    popq %rdx
    js .L_tl_alloc_aligned_abort
    movq %fs:tl_current_arena@tpoff, %r8
    leaq (%rax,%rsi), %rdi
    movq 56(%r8), %r9
    testb $16, 48(%r8)
"
          (if arena-debug
            "    jz .L_tl_alloc_aligned_root_ready
    pushq %rdx
    pushq %r11
    pushq %rdi
    movq %rax, %rdi
    call .L_tl_arena_debug_register_root
    popq %rdi
    popq %r11
    popq %rdx
    movq %rax, %r8
.L_tl_alloc_aligned_root_ready:
"
            "    cmovnzq %rax, %r8\n")
          "    movq %r9, 0(%rax)
    movq %r8, 40(%rax)
    movq %rax, 56(%r8)
    leaq 64(%rax), %rcx
    movq %rcx, 8(%rax)
    movq %rdi, 24(%rax)
    leaq (%rcx,%r11), %rsi
    movq %r11, %r10
    notq %r10
    andq %r10, %rsi
    leaq (%rsi,%rdx), %r10
    movq %r10, 16(%rax)
    movq %r8, %fs:tl_current_arena@tpoff
    subq %rcx, %r10
"
          new-profile
          "    movq %rsi, %rax
    ret
.L_tl_alloc_aligned_abort:
    jmp tl_oom_abort
"
          (compiler-backend-runtime-linux-map-arena-chunk)
          "    .size tl_alloc_aligned, . - tl_alloc_aligned

")))))

(define (compiler-backend-runtime-linux-arena-functions-base
  [profile : bool]
  [arena-debug : bool]) : String
  ;; The native entry and each clone worker install a fresh zeroed TLS mapping.
  ;; Place the thread pointer at the last 16-byte boundary inside the 4096-byte
  ;; mapping. Negative TPOFF words precede it, and FS:0 holds the self pointer.
  (str_cat.str-cat
    "    .globl tl_thread_init
    .type tl_thread_init,@function
tl_thread_init:
    movq $4096, %rsi
    xorq %rdi, %rdi
    movq $3, %rdx
    movq $0x22, %r10
    movq $-1, %r8
    xorq %r9, %r9
    movq $9, %rax
    syscall
    testq %rax, %rax
    js .L_tl_thread_init_abort
    leaq 4080(%rax), %rsi
    movq %rsi, 0(%rsi)
    movq $0x1002, %rdi
    movq $158, %rax
    syscall
    testq %rax, %rax
    js .L_tl_thread_init_abort
    leaq .L_tl_null_arena(%rip), %rsi
    movq %rsi, %fs:tl_current_arena@tpoff
    ret
.L_tl_thread_init_abort:
    movq $60, %rax
    movq $134, %rdi
    syscall
    .size tl_thread_init, . - tl_thread_init

    .globl tl_thread_local_word_addr
    .type tl_thread_local_word_addr,@function
tl_thread_local_word_addr:
    movq %fs:0, %rax
    addq $tl_thread_local_word@tpoff, %rax
    ret
    .size tl_thread_local_word_addr, . - tl_thread_local_word_addr

    .globl tl_arena_current
    .type tl_arena_current,@function
tl_arena_current:
"
    (compiler-backend-current-arena-load "%rax")
    "    testb $16, 48(%rax)
    cmovnzq .L_tl_null_arena(%rip), %rax
    ret
    .size tl_arena_current, . - tl_arena_current

    .globl tl_arena_set
    .type tl_arena_set,@function
tl_arena_set:
"
    "    leaq .L_tl_null_arena(%rip), %rax
    testq %rdi, %rdi
    cmovzq %rax, %rdi
    movq 40(%rdi), %rax
    testq %rax, %rax
    jz .L_tl_arena_set_store
    movq %rax, %rdi
.L_tl_arena_set_store:
"
    (compiler-backend-current-arena-store "%rdi")
    "    ret
    .size tl_arena_set, . - tl_arena_set

    .globl tl_arena_poison_enable
    .type tl_arena_poison_enable,@function
tl_arena_poison_enable:
    movq $1, .L_tl_arena_poison_enabled(%rip)
    ret
    .size tl_arena_poison_enable, . - tl_arena_poison_enable

    .globl tl_arena_make
    .type tl_arena_make,@function
tl_arena_make:
    movq $0x40000, %rsi
    jmp .L_tl_arena_make_sized
    .size tl_arena_make, . - tl_arena_make

    .globl tl_arena_make_small
    .type tl_arena_make_small,@function
tl_arena_make_small:
    movq $0x40000, %rsi
.L_tl_arena_make_sized:
    xorq %rdi, %rdi
    movq $3, %rdx
    movq $0x22, %r10
    movq $-1, %r8
    xorq %r9, %r9
    movq $9, %rax
    syscall
    testq %rax, %rax
    js .L_tl_arena_make_abort
    movq %rax, 40(%rax)
    movq %rax, 56(%rax)
    leaq 64(%rax), %rcx
    movq %rcx, 8(%rax)
    movq %rcx, 16(%rax)
    leaq (%rax,%rsi), %rcx
    movq %rcx, 24(%rax)
"
    (compiler-backend-runtime-linux-register-root-hook arena-debug)
    "    ret
.L_tl_arena_make_abort:
    movq $60, %rax
    movq $134, %rdi
    syscall
    .size tl_arena_make_small, . - tl_arena_make_small

    .globl tl_arena_make_atomic
    .type tl_arena_make_atomic,@function
tl_arena_make_atomic:
    movq $0x40000, %rsi
    xorq %rdi, %rdi
    movq $3, %rdx
    movq $0x22, %r10
    movq $-1, %r8
    xorq %r9, %r9
    movq $9, %rax
    syscall
    testq %rax, %rax
    js .L_tl_arena_make_atomic_abort
    movq %rax, 40(%rax)
    movq $1, 48(%rax)
    movq %rax, 56(%rax)
    leaq 64(%rax), %rcx
    movq %rcx, 8(%rax)
    movq %rcx, 16(%rax)
    leaq (%rax,%rsi), %rcx
    movq %rcx, 24(%rax)
"
    (compiler-backend-runtime-linux-register-root-hook arena-debug)
    "    ret
.L_tl_arena_make_atomic_abort:
    movq $60, %rax
    movq $134, %rdi
    syscall
    .size tl_arena_make_atomic, . - tl_arena_make_atomic

    .globl tl_arena_destroy
    .type tl_arena_destroy,@function
tl_arena_destroy:
    push %rbx
    push %r12
    movq %rdi, %rbx
    xorq %r12, %r12
    testq %rbx, %rbx
    jz .L_tl_arena_destroy_active_done
    movq 40(%rbx), %r12
    testq %r12, %r12
    jz .L_tl_arena_destroy_loop
"
    (if arena-debug
      "    testq $8, 48(%r12)
    jnz tl_arena_debug_destroy_abort
    movq %r12, %rdi
    subq $8, %rsp
    call .L_tl_arena_debug_unregister_root
    addq $8, %rsp
"
      "")
    "    movq 56(%r12), %rbx
    testq %rbx, %rbx
    jnz .L_tl_arena_destroy_head_ready
    movq %r12, %rbx
.L_tl_arena_destroy_head_ready:
.L_tl_arena_destroy_retired_ready:
    movq 32(%r12), %r12
.L_tl_arena_destroy_loop:
    testq %rbx, %rbx
    jz .L_tl_arena_destroy_active_done
    movq 0(%rbx), %r8
"
    (runtime_common.compiler-backend-runtime-profile-live-sub
      "%rbx"
      "%r10"
      profile)
    "    push %r8
    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    je .L_tl_arena_destroy_unmap
    movq 8(%rbx), %rdi
    movq 24(%rbx), %rcx
    subq %rdi, %rcx
    jbe .L_tl_arena_destroy_unmap
    movb $0xA5, %al
    rep stosb
.L_tl_arena_destroy_unmap:
    movq 24(%rbx), %rsi
    subq %rbx, %rsi
    movq %rbx, %rdi
    movq $11, %rax
    syscall
    pop %r8
    movq %r8, %rbx
    jmp .L_tl_arena_destroy_loop
.L_tl_arena_destroy_active_done:
    movq %r12, %rbx
.L_tl_arena_destroy_retired_loop:
    testq %rbx, %rbx
    jz .L_tl_arena_destroy_done
    movq 32(%rbx), %r8
    push %r8
    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    je .L_tl_arena_destroy_retired_unmap
    movq 8(%rbx), %rdi
    movq 24(%rbx), %rcx
    subq %rdi, %rcx
    jbe .L_tl_arena_destroy_retired_unmap
    movb $0xA5, %al
    rep stosb
.L_tl_arena_destroy_retired_unmap:
    movq 24(%rbx), %rsi
    subq %rbx, %rsi
    movq %rbx, %rdi
    movq $11, %rax
    syscall
    pop %r8
    movq %r8, %rbx
    jmp .L_tl_arena_destroy_retired_loop
.L_tl_arena_destroy_done:
    pop %r12
    pop %rbx
    ret
    .size tl_arena_destroy, . - tl_arena_destroy

"))

(define (compiler-backend-runtime-linux-arena-functions
  [profile : bool]
  [arena-debug : bool]) : String
  (str_cat.str-cat
    (if arena-debug
      (runtime_common.compiler-backend-runtime-arena-debug-functions
        "%rdi"
        "%rcx"
        ""
        true)
      "")
    (compiler-backend-runtime-linux-arena-functions-base profile arena-debug)))

;; The arena-debug root registration after a fresh arena is mapped (%rax).
;; `.L_tl_arena_debug_register_root` scans the root table with `%rcx`, so save
;; `%rcx` in the 8-byte stack alignment slot (`tl_alloc` keeps the segment end
;; in `%rcx` across this hook).
(define (compiler-backend-runtime-linux-register-root-hook [arena-debug : bool]) : String
  (if arena-debug
    "    pushq %rcx
    movq %rax, %rdi
    call .L_tl_arena_debug_register_root
    popq %rcx
"
    ""))

;; Rewinding a non-atomic arena marks it as reused with flags bit 2 (bit 0 is
;; the atomic flag, which runs a 1/3 lock protocol and is left untouched);
;; tl_array_zero consults that bit to skip its fill only for virgin arenas.
(define (compiler-backend-runtime-region-reset-functions
  [profile : bool]
  [arena-debug : bool]) : String
  (str_cat.str-cat
    "    .globl tl_region_reset
    .type tl_region_reset,@function
tl_region_reset:
    push %rbx
    push %r12
    movq %rdi, %rbx
    testq %rbx, %rbx
    jz .L_tl_region_reset_all
    movq %fs:tl_current_arena@tpoff, %r8
    testb $16, 48(%r8)
    jnz .L_tl_region_reset_invalid
"
    (if arena-debug
      "    testq $8, 48(%r8)
    jnz tl_arena_debug_reset_abort
"
      "")
    "    movq %r8, %r12
    movq 56(%r12), %r8
.L_tl_region_reset_find:
    movq 8(%r8), %r9
    cmpq %r9, %rbx
    jb .L_tl_region_reset_next
    movq 24(%r8), %r9
    cmpq %r9, %rbx
    jbe .L_tl_region_reset_found
.L_tl_region_reset_next:
    movq 0(%r8), %r8
    testq %r8, %r8
    jnz .L_tl_region_reset_find
    jmp .L_tl_region_reset_invalid
.L_tl_region_reset_found:
    movq %r12, %r9
    movq 56(%r9), %r9
.L_tl_region_reset_drop_newer:
    cmpq %r8, %r9
    je .L_tl_region_reset_restore
    movq 0(%r9), %r10
"
    (runtime_common.compiler-backend-runtime-profile-live-sub
      "%r9"
      "%r11"
      profile)
    "    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    jne .L_tl_region_reset_drop_newer_poison
    movq 24(%r9), %rsi
    subq %r9, %rsi
    movq %r9, %rdi
    movq $11, %rax
    syscall
    jmp .L_tl_region_reset_drop_newer_next
.L_tl_region_reset_drop_newer_poison:
    movq 8(%r9), %rdi
    movq 24(%r9), %rcx
    subq %rdi, %rcx
    jbe .L_tl_region_reset_drop_newer_retire
    movb $0xA5, %al
    rep stosb
.L_tl_region_reset_drop_newer_retire:
    movq 32(%r12), %r11
    movq %r11, 32(%r9)
    movq $0, 0(%r9)
    movq %r9, 32(%r12)
.L_tl_region_reset_drop_newer_next:
    movq %r10, %r9
    jmp .L_tl_region_reset_drop_newer
.L_tl_region_reset_restore:
"
    (runtime_common.compiler-backend-runtime-profile-live-rewind
      "%r8"
      "%rbx"
      "%r10"
      profile)
    "    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    je .L_tl_region_reset_restore_set
    movq 16(%r8), %rcx
    subq %rbx, %rcx
    jbe .L_tl_region_reset_restore_set
    movq %rbx, %rdi
    movb $0xA5, %al
    rep stosb
.L_tl_region_reset_restore_set:
    testq $1, 48(%r8)
    jnz .L_tl_region_reset_reused_ready
    orq $4, 48(%r8)
.L_tl_region_reset_reused_ready:
    movq %rbx, 16(%r8)
    movq %r8, 56(%r12)
    pop %r12
    pop %rbx
    ret
.L_tl_region_reset_all:
    movq %fs:tl_current_arena@tpoff, %r8
    testb $16, 48(%r8)
    cmovnzq .L_tl_null_arena(%rip), %r8
"
    (if arena-debug
      "    testq %r8, %r8
    jz .L_tl_region_reset_all_debug_guard_done
    movq %r8, %r10
    testq $8, 48(%r10)
    jnz tl_arena_debug_reset_abort
.L_tl_region_reset_all_debug_guard_done:
    testq %r8, %r8
    jz .L_tl_region_reset_all_debug_unregister_done
    pushq %r8
    movq %r10, %rdi
    call .L_tl_arena_debug_unregister_root
    popq %r8
.L_tl_region_reset_all_debug_unregister_done:
"
      "")
    "    leaq .L_tl_null_arena(%rip), %r9
    movq %r9, %fs:tl_current_arena@tpoff
    xorq %rbx, %rbx
    testq %r8, %r8
    jz .L_tl_region_reset_done
    movq %r8, %r10
    movq 56(%r10), %r8
    testq %r8, %r8
    jnz .L_tl_region_reset_all_head_ready
    movq %r10, %r8
.L_tl_region_reset_all_head_ready:
.L_tl_region_reset_all_retired_ready:
    movq 32(%r10), %rbx
.L_tl_region_reset_all_loop:
    testq %r8, %r8
    jz .L_tl_region_reset_all_retired
    movq 0(%r8), %r9
"
    (runtime_common.compiler-backend-runtime-profile-live-sub
      "%r8"
      "%r10"
      profile)
    "    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    je .L_tl_region_reset_all_unmap
    movq 8(%r8), %rdi
    movq 24(%r8), %rcx
    subq %rdi, %rcx
    jbe .L_tl_region_reset_all_unmap
    movb $0xA5, %al
    rep stosb
.L_tl_region_reset_all_unmap:
    movq 24(%r8), %rsi
    subq %r8, %rsi
    movq %r8, %rdi
    push %r9
    movq $11, %rax
    syscall
    pop %r8
    jmp .L_tl_region_reset_all_loop
.L_tl_region_reset_all_retired:
    movq %rbx, %r8
.L_tl_region_reset_all_retired_loop:
    testq %r8, %r8
    jz .L_tl_region_reset_done
    movq 32(%r8), %r9
    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    je .L_tl_region_reset_all_retired_unmap
    movq 8(%r8), %rdi
    movq 24(%r8), %rcx
    subq %rdi, %rcx
    jbe .L_tl_region_reset_all_retired_unmap
    movb $0xA5, %al
    rep stosb
.L_tl_region_reset_all_retired_unmap:
    movq 24(%r8), %rsi
    subq %r8, %rsi
    movq %r8, %rdi
    push %r9
    movq $11, %rax
    syscall
    pop %r8
    jmp .L_tl_region_reset_all_retired_loop
.L_tl_region_reset_done:
    pop %r12
    pop %rbx
    ret
.L_tl_region_reset_invalid:
    jmp tl_region_abort
    .size tl_region_reset, . - tl_region_reset

"))

;; `tl_memcpy` is memmove: it copies BACKWARD when the destination overlaps and
;; sits above the source. `tl_mem_copy_fwd` is deliberately NOT that. It is the
;; exact machine equivalent of the source-level forward byte loop
;; `for (i = 0; i < n; i += 1) dst[i] = src[i]`, for EVERY argument triple,
;; which is what licenses the copy_call rewrite (compiler_optimize.tl) to
;; replace such a loop with a call to it without proving the ranges disjoint.
;; The three cases:
;;   * `dst <= src`  -- every read at src+k precedes the only write that could
;;     clobber it (the write to dst+j = src+k lands at j = k + (src - dst) >= k,
;;     and within a wide chunk all reads precede all writes), so the wide
;;     forward copy is byte-for-byte the loop's result.
;;   * `dst >= src + n` -- the ranges are disjoint; likewise exact.
;;   * `src < dst < src + n` -- the loop PROPAGATES (it re-reads bytes it just
;;     wrote), which neither a wide copy nor memmove reproduces. `rep movsb` is
;;     forward and byte-granular, so it is that propagation exactly.
;; A non-positive count writes nothing: `rep movsb` reads %rcx as UNSIGNED, so
;; a negative count would run ~2^64 copies; the explicit `jle` is load-bearing.
;; Arguments are SysV: %rdi = dst, %rsi = src, %rdx = count (bytes).
;;
;; `tl_mem_copy8_fwd` is the same helper one element width up: it is the exact
;; machine equivalent of the forward EIGHT-BYTE loop
;; `for (i = 0; i < n; i += 1) dst[i] = src[i]` over i64/u64 elements, and its
;; count is SLOTS, not bytes (%rdx = slots; the window is 8*%rdx bytes wide).
;; It is a separate symbol rather than `tl_mem_copy_fwd` with the byte count
;; 8*n because the two disagree on exactly one case: when the ranges overlap
;; in the propagating direction (`src < dst < src + 8n`) the source loop copies
;; each EIGHT-BYTE element atomically, which a byte-granular forward copy does
;; not reproduce unless `dst - src` happens to be a multiple of eight. So the
;; wide `rep movsq` runs only on the two cases where reading ahead of the write
;; cannot matter -- `dst <= src`, and disjoint -- and the propagating case gets
;; a scalar eight-byte forward loop that IS the source loop, instruction for
;; instruction. The scalar arm also keeps the helper independent of whether
;; `rep movsq` preserves element granularity under fast-string operation, which
;; the architecture does not promise for overlapping regions.
;; Arguments are SysV: %rdi = dst, %rsi = src, %rdx = count (8-byte slots).
;;
;; For tl_memcpy/tl_memcpy_fresh, counts up to 64 avoid the startup cost of
;; two repeated-string instructions. Each size class loads its entire source
;; before the first store, so even overlapping head/tail windows preserve
;; memmove semantics. Every access stays within the requested range; zero
;; touches neither pointer. The one-byte entry also avoids dispatch overhead
;; for text-buffer appends. Only SysV caller-saved GPRs and XMM0..3 are used.
;; The forward-loop helpers retain their separate propagation semantics.
(define (compiler-backend-runtime-memcpy-functions) : String
  "    .globl tl_memcpy
    .type tl_memcpy,@function
tl_memcpy:
    cmpq $1, %rdx
    je .Ltl_memcpy_one
    movq %rdx, %rcx
    cmpq $64, %rcx
    jbe .Ltl_memcpy_small
    movq %rsi, %rax
    addq %rcx, %rax
    cmpq %rax, %rdi
    jae .Ltl_memcpy_fwd
    cmpq %rsi, %rdi
    jbe .Ltl_memcpy_fwd
    leaq -1(%rdi,%rcx), %rdi
    leaq -1(%rsi,%rcx), %rsi
    std
    rep movsb
    cld
    ret
.Ltl_memcpy_fwd:
    movq %rcx, %r11
    shrq $3, %rcx
    rep movsq
    movq %r11, %rcx
    andq $7, %rcx
    rep movsb
    ret
.Ltl_memcpy_small:
    cmpq $16, %rcx
    ja .Ltl_memcpy_above_16
    cmpq $8, %rcx
    jae .Ltl_memcpy_small_16
    cmpq $4, %rcx
    jae .Ltl_memcpy_small_8
    cmpq $2, %rcx
    jae .Ltl_memcpy_small_4
    testq %rcx, %rcx
    je .Ltl_memcpy_small_done
.Ltl_memcpy_one:
    movzbl (%rsi), %eax
    movb %al, (%rdi)
.Ltl_memcpy_small_done:
    ret
.Ltl_memcpy_small_4:
    movzwl (%rsi), %eax
    movzwl -2(%rsi,%rcx), %edx
    movw %ax, (%rdi)
    movw %dx, -2(%rdi,%rcx)
    ret
.Ltl_memcpy_small_8:
    movl (%rsi), %eax
    movl -4(%rsi,%rcx), %edx
    movl %eax, (%rdi)
    movl %edx, -4(%rdi,%rcx)
    ret
.Ltl_memcpy_small_16:
    movq (%rsi), %rax
    movq -8(%rsi,%rcx), %rdx
    movq %rax, (%rdi)
    movq %rdx, -8(%rdi,%rcx)
    ret
.Ltl_memcpy_small_32:
    movups (%rsi), %xmm0
    movups -16(%rsi,%rcx), %xmm1
    movups %xmm0, (%rdi)
    movups %xmm1, -16(%rdi,%rcx)
    ret
.Ltl_memcpy_above_16:
    cmpq $32, %rcx
    jbe .Ltl_memcpy_small_32
    movups (%rsi), %xmm0
    movups 16(%rsi), %xmm1
    movups -32(%rsi,%rcx), %xmm2
    movups -16(%rsi,%rcx), %xmm3
    movups %xmm0, (%rdi)
    movups %xmm1, 16(%rdi)
    movups %xmm2, -32(%rdi,%rcx)
    movups %xmm3, -16(%rdi,%rcx)
    ret
    .size tl_memcpy, . - tl_memcpy
    .globl tl_memcpy_fresh
    .type tl_memcpy_fresh,@function
tl_memcpy_fresh:
    cmpq $1, %rdx
    je .Ltl_memcpy_one
    movq %rdx, %rcx
    cmpq $64, %rcx
    jbe .Ltl_memcpy_small
    jmp .Ltl_memcpy_fwd
    .size tl_memcpy_fresh, . - tl_memcpy_fresh
")

(define (compiler-backend-runtime-copy-fwd-functions) : String
  "    .globl tl_mem_copy_fwd
    .type tl_mem_copy_fwd,@function
tl_mem_copy_fwd:
    testq %rdx, %rdx
    jle .Ltl_mem_copy_fwd_done
    movq %rdx, %rcx
    cmpq %rsi, %rdi
    jbe .Ltl_memcpy_fwd
    movq %rsi, %rax
    addq %rdx, %rax
    cmpq %rax, %rdi
    jae .Ltl_memcpy_fwd
    rep movsb
.Ltl_mem_copy_fwd_done:
    ret
    .size tl_mem_copy_fwd, . - tl_mem_copy_fwd
")

(define (compiler-backend-runtime-copy8-fwd-functions) : String
  "    .globl tl_mem_copy8_fwd
    .type tl_mem_copy8_fwd,@function
tl_mem_copy8_fwd:
    testq %rdx, %rdx
    jle .Ltl_mem_copy8_fwd_done
    movq %rdx, %rcx
    cmpq %rsi, %rdi
    jbe .Ltl_mem_copy8_fwd_wide
    leaq (%rsi,%rdx,8), %rax
    cmpq %rax, %rdi
    jae .Ltl_mem_copy8_fwd_wide
.Ltl_mem_copy8_fwd_loop:
    movq (%rsi), %rax
    movq %rax, (%rdi)
    addq $8, %rsi
    addq $8, %rdi
    subq $1, %rcx
    jne .Ltl_mem_copy8_fwd_loop
    ret
.Ltl_mem_copy8_fwd_wide:
    rep movsq
.Ltl_mem_copy8_fwd_done:
    ret
    .size tl_mem_copy8_fwd, . - tl_mem_copy8_fwd
")

(define (compiler-backend-runtime-memchr-functions) : String
  (str_cat.str-cat
    "    .globl tl_memchr
    .type tl_memchr,@function
"
    (runtime_common.compiler-backend-runtime-memchr-body "%rdi" "%rsi" "%dl")
    "    .size tl_memchr, . - tl_memchr
"))

;; Fill `count` pointer-sized slots at `buf` with `value`, one instruction per
;; slot under the deterministic instruction-count gate (a `rep stosq` is one Ir
;; per iteration). This is `tl_array_zero`'s fill body and DELIBERATELY NOT
;; tl_array_zero itself: that helper is allowed to skip its fill entirely when
;; the current arena's top chunk has never been rewound, because the only
;; storage it is ever asked to clear is storage the bump allocator just handed
;; out of that chunk, which the OS already delivered zeroed. A general fill
;; target is an arbitrary live buffer -- typically one being cleared for the
;; SECOND time -- and the virgin-arena bit says nothing about it, so reusing
;; tl_array_zero here would silently skip the clear. There is no early-out and
;; no TLS read.
;; A non-positive count writes nothing: `rep stosq` reads %rcx as UNSIGNED, so
;; a negative count would run ~2^64 stores; the explicit `jle` is load-bearing.
;; Arguments are SysV: %rdi = buf, %rsi = count (slots), %rdx = value.
(define (compiler-backend-runtime-mem-fill8-functions) : String
  "    .globl tl_mem_fill8
tl_mem_fill8:
    testq %rsi, %rsi
    jle .Ltl_mem_fill8_done
    movq %rsi, %rcx
    movq %rdx, %rax
    rep stosq
.Ltl_mem_fill8_done:
    ret
")

;; Arena pages arrive zeroed from the OS and the bump allocator only moves
;; forward until tl_region_reset marks the arena as reused (flags bit 2).
;; While the current arena has never been rewound (and is not atomic, whose
;; flags word runs the 1/3 lock protocol), every allocation is already
;; all-zero and the fill is a no-op. The reused/atomic cases keep the fill.
;; Small fills are cheaper to run than to vet, so the virgin check only
;; gates fills of 64 bytes or more.
(define (compiler-backend-runtime-array-zero-functions) : String
  "    .globl tl_array_zero
    .type tl_array_zero,@function
tl_array_zero:
    cmpq $64, %rsi
    jb .Ltl_array_zero_fill
    movq %fs:tl_current_arena@tpoff, %r8
    testq %r8, %r8
    jz .Ltl_array_zero_fill
    movq 56(%r8), %r8
    testq %r8, %r8
    jz .Ltl_array_zero_fill
    testq $5, 48(%r8)
    jnz .Ltl_array_zero_fill
    ret
.Ltl_array_zero_fill:
    movq %rsi, %rcx
    shrq $3, %rcx
    xorl %eax, %eax
    rep stosq
    movq %rsi, %rcx
    andq $7, %rcx
    rep stosb
    ret
    .size tl_array_zero, . - tl_array_zero
")

(define (compiler-backend-runtime-tlci-entry-functions) : String
  "    .globl tl_tlci_call_image_entry
    .type tl_tlci_call_image_entry,@function
tl_tlci_call_image_entry:
    movq %rdi, %rax
    movq %rsi, %rdi
    movq %rdx, %rsi
    subq $8, %rsp
    call *%rax
    addq $8, %rsp
    ret
    .size tl_tlci_call_image_entry, . - tl_tlci_call_image_entry

")

(define (compiler-backend-runtime-tlci-macro-entry-functions) : String
  "    .globl tl_tlci_call_macro_entry
    .type tl_tlci_call_macro_entry,@function
tl_tlci_call_macro_entry:
    movq %rdi, %rax
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    movq %r8, %rcx
    movq %r9, %r8
    movq 8(%rsp), %r9
    subq $8, %rsp
    call *%rax
    addq $8, %rsp
    ret
    .size tl_tlci_call_macro_entry, . - tl_tlci_call_macro_entry

")

(define (compiler-backend-runtime-backtrace-functions) : String
  "    .hidden __start_tl_backtrace_map_data
    .hidden __stop_tl_backtrace_map_data
    .hidden __start_tl_backtrace_string_data
    .hidden __stop_tl_backtrace_string_data
    .globl tl_backtrace_map_begin
    .type tl_backtrace_map_begin,@function
tl_backtrace_map_begin:
    leaq __start_tl_backtrace_map_data(%rip), %rax
    ret
    .size tl_backtrace_map_begin, . - tl_backtrace_map_begin

    .globl tl_backtrace_map_end
    .type tl_backtrace_map_end,@function
tl_backtrace_map_end:
    leaq __stop_tl_backtrace_map_data(%rip), %rax
    ret
    .size tl_backtrace_map_end, . - tl_backtrace_map_end

    .globl tl_backtrace_string_begin
    .type tl_backtrace_string_begin,@function
tl_backtrace_string_begin:
    leaq __start_tl_backtrace_string_data(%rip), %rax
    ret
    .size tl_backtrace_string_begin, . - tl_backtrace_string_begin

    .globl tl_backtrace_string_end
    .type tl_backtrace_string_end,@function
tl_backtrace_string_end:
    leaq __stop_tl_backtrace_string_data(%rip), %rax
    ret
    .size tl_backtrace_string_end, . - tl_backtrace_string_end

    .globl tl_backtrace_frame_pointer
    .type tl_backtrace_frame_pointer,@function
tl_backtrace_frame_pointer:
    movq %rbp, %rax
    ret
    .size tl_backtrace_frame_pointer, . - tl_backtrace_frame_pointer

    .globl tl_backtrace_stack_low_get
    .type tl_backtrace_stack_low_get,@function
tl_backtrace_stack_low_get:
    movq %fs:tl_backtrace_stack_low@tpoff, %rax
    ret
    .size tl_backtrace_stack_low_get, . - tl_backtrace_stack_low_get

    .globl tl_backtrace_stack_high_get
    .type tl_backtrace_stack_high_get,@function
tl_backtrace_stack_high_get:
    movq %fs:tl_backtrace_stack_high@tpoff, %rax
    ret
    .size tl_backtrace_stack_high_get, . - tl_backtrace_stack_high_get

    .globl tl_backtrace_stack_set
    .type tl_backtrace_stack_set,@function
tl_backtrace_stack_set:
    movq %rdi, %fs:tl_backtrace_stack_low@tpoff
    movq %rsi, %fs:tl_backtrace_stack_high@tpoff
    ret
    .size tl_backtrace_stack_set, . - tl_backtrace_stack_set

")

;; `tl_alloc_zeroed(bytes)`: the backend fuses an allocation and its zero fill
;; into this one entry. An exhausted segment, or an arena that must first be
;; mapped (flag 16, as `tl_alloc` tests it), tail-jumps into `tl_alloc`'s
;; new-segment path: its buffer comes from a fresh, zero-filled mapping, so it
;; needs no fill. A shared arena calls `tl_alloc`'s CAS path, keeping the byte
;; count on the stack (which also keeps that entry at `tl_alloc`'s stack
;; alignment), and then clears the buffer or skips a virgin segment like
;; `tl_array_zero`.
(define (compiler-backend-runtime-linux-alloc-zeroed-functions [profile : bool]) : String
  (str_cat.str-cat
    "    .globl tl_alloc_zeroed
    .type tl_alloc_zeroed,@function
"
    (runtime_common.compiler-backend-runtime-alloc-zeroed-function
      (& (compiler-backend-current-arena-load "%r8"))
      (& (compiler-backend-runtime-usable-end-offset))
      (& "%rdi")
      false
      false
      profile
      (& ".L_tl_alloc_abort")
      (& ".L_tl_alloc_zeroed_atomic")
      (& ".L_tl_alloc_new_arena")
      (str_cat.str-cat
        ".L_tl_alloc_zeroed_atomic:
    testb $16, 48(%r8)
    jnz .L_tl_alloc_new_arena
    pushq %rdx
    call .L_tl_alloc_atomic
    popq %rdx
"
        (compiler-backend-current-arena-load "%r9")
        "    movq 56(%r9), %r9
    jmp .L_tl_alloc_zeroed_check
    .size tl_alloc_zeroed, . - tl_alloc_zeroed
"))))

(define (compiler-backend-runtime-linux-render
  [closed : bool]
  [enabled : bool]
  [id : x64_template.CompilerX64ExecutableTemplateId]
  [text : String]) : String
  (if enabled
    (let
      [body : String
        (x64_catalog.compiler-x64-template-render-assembly id (LinuxX64) text)]
      (if closed
        (match id
          [(or (LinuxRuntimeMemcpy) (LinuxRuntimeArrayZero) (LinuxRuntimeArena)
               (LinuxRuntimeAlloc))
            (runtime_prune.optional-bundle body)]
          [_ body])
        body))
    ""))

(define (compiler-backend-runtime-functions
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]) : String
  (compiler-backend-runtime-functions-for-executable features false))

(define (compiler-backend-runtime-functions-for-executable
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]
  [closed : bool]) : String
  (let
    [profile : bool features.profile]
    [arena-debug : bool features.arena-debug]
    [debug-text : bool
      (runtime_common.compiler-backend-runtime-arena-debug-text? arena-debug)]
    (str_cat.str-cat
      (compiler-backend-runtime-linux-render
        closed
        true
        (LinuxRuntimeMemcpy)
        (compiler-backend-runtime-memcpy-functions))
      (compiler-backend-runtime-linux-render
        closed
        (runtime_common.compiler-backend-runtime-features-leaf? features 4)
        (LinuxRuntimeCopyFwd)
        (compiler-backend-runtime-copy-fwd-functions))
      (compiler-backend-runtime-linux-render
        closed
        (runtime_common.compiler-backend-runtime-features-leaf? features 8)
        (LinuxRuntimeCopy8Fwd)
        (compiler-backend-runtime-copy8-fwd-functions))
      (compiler-backend-runtime-linux-render
        closed
        (runtime_common.compiler-backend-runtime-features-leaf? features 1)
        (LinuxRuntimeMemchr)
        (compiler-backend-runtime-memchr-functions))
      (compiler-backend-runtime-linux-render
        closed
        true
        (LinuxRuntimeArrayZero)
        (compiler-backend-runtime-array-zero-functions))
      (compiler-backend-runtime-linux-render
        closed
        (runtime_common.compiler-backend-runtime-features-leaf? features 16)
        (LinuxRuntimeMemFill8)
        (compiler-backend-runtime-mem-fill8-functions))
      (compiler-backend-runtime-linux-render
        closed
        (runtime_common.compiler-backend-runtime-features-leaf? features 2)
        (LinuxRuntimeTlciImage)
        (compiler-backend-runtime-tlci-entry-functions))
      (compiler-backend-runtime-linux-render
        closed
        features.tlci-macro-entry
        (LinuxRuntimeTlciMacro)
        (compiler-backend-runtime-tlci-macro-entry-functions))
      (compiler-backend-runtime-linux-render
        closed
        features.backtrace
        (LinuxRuntimeBacktrace)
        (compiler-backend-runtime-backtrace-functions))
      (compiler-backend-runtime-linux-render
        closed
        true
        (x64_catalog.compiler-x64-template-with-sanitizer
          (x64_catalog.compiler-x64-template-select-four
            (LinuxRuntimeArena)
            (LinuxRuntimeArenaDebug)
            (LinuxRuntimeArenaProfile)
            (LinuxRuntimeArenaProfileDebug)
            profile
            arena-debug)
          (runtime_common.compiler-backend-runtime-features-leaf? features 64))
        (if (runtime_common.compiler-backend-runtime-features-leaf? features 64)
          (sanitize.runtime-sanitize-linux-arena
            (compiler-backend-runtime-linux-arena-functions profile debug-text))
          (compiler-backend-runtime-linux-arena-functions profile debug-text)))
      (compiler-backend-runtime-linux-render
        closed
        profile
        (CommonProfile)
        (runtime_common.compiler-backend-runtime-profile-functions))
      (compiler-backend-runtime-linux-render
        closed
        features.startup-profile
        (CommonStartupProfile)
        (runtime_common.compiler-backend-runtime-startup-profile-functions true))
      (compiler-backend-runtime-linux-render
        closed
        features.alloc
        (x64_catalog.compiler-x64-template-select-four
          (LinuxRuntimeAlloc)
          (LinuxRuntimeAllocDebug)
          (LinuxRuntimeAllocProfile)
          (LinuxRuntimeAllocProfileDebug)
          profile
          arena-debug)
        (str_cat.str-cat
          (compiler-backend-runtime-linux-alloc-functions-base
            profile
            debug-text)
          (compiler-backend-runtime-linux-aligned-alloc-functions-base
            profile
            debug-text)
          (compiler-backend-runtime-linux-alloc-zeroed-functions profile)))
      (compiler-backend-runtime-linux-render
        closed
        (and
          features.alloc
          (runtime_common.compiler-backend-runtime-features-leaf? features 32))
        (LinuxRuntimeGlobalAlloc)
        (runtime_common.compiler-backend-runtime-global-alloc-functions
          (compiler-backend-current-arena-load "%r13")
          (compiler-backend-current-arena-store "%rbx")
          (compiler-backend-current-arena-store "%r13")
          true))
      (compiler-backend-runtime-linux-render
        closed
        features.region-mark
        (LinuxRuntimeRegionMark)
        (compiler-backend-runtime-region-mark-functions))
      (compiler-backend-runtime-linux-render
        closed
        features.region-reset
        (x64_catalog.compiler-x64-template-with-sanitizer
          (x64_catalog.compiler-x64-template-select-four
            (LinuxRuntimeRegionReset)
            (LinuxRuntimeRegionResetDebug)
            (LinuxRuntimeRegionResetProfile)
            (LinuxRuntimeRegionResetProfileDebug)
            profile
            arena-debug)
          (runtime_common.compiler-backend-runtime-features-leaf? features 64))
        (if (runtime_common.compiler-backend-runtime-features-leaf? features 64)
          (sanitize.runtime-sanitize-linux-reset
            (compiler-backend-runtime-region-reset-functions profile debug-text))
          (compiler-backend-runtime-region-reset-functions profile debug-text))))))

(define (compiler-backend-runtime-externs
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]) : String
  "")