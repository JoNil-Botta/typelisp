;; compiler_backend_runtime_tests.tl - Focused runtime leaf composition tests.
(import compiler_backend_runtime_common as runtime_common)
(import compiler_backend_runtime_linux as runtime_linux)
(import compiler_backend_runtime_windows as runtime_windows)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)
(import stdlib.hash)
(import stdlib.string)
(import stdlib.test)

(test
  compiler-builtin-global-allocator-lifecycle
  (ci.intern-reset!)
  (cbi.compiler-builtin-reset!)
  (cbi.compiler-builtin-initialize-for-parse!)
  (cbi.compiler-builtin-refresh!)
  (let
    [snapshot : cbi.CompilerBuiltinIdsState (cbi.state-capture)]
    [global-id : i64 cbi.compiler-builtin-id-tl-alloc-global]
    (cbi.compiler-builtin-reset!)
    (cbi.state-install! snapshot)
    (test.assert-true
      (and
        (= cbi.compiler-builtin-id-tl-alloc-global global-id)
        (= (cbi.state-ref snapshot 324) global-id)
        (!= global-id cbi.compiler-builtin-id-tl-alloc)
        (!= global-id cbi.compiler-builtin-id-c-fn-check)
        (!= global-id cbi.compiler-builtin-id-tl-c-fn-null-abort)
        (!= global-id cbi.compiler-builtin-id-tl-thread-local-word-addr)
        (!= global-id cbi.compiler-builtin-id-tl-linux-clone)
        (cbi.compiler-builtin-backend-runtime-core-id? global-id)
        (cbi.compiler-builtin-backend-tl-alloc-id? global-id)
        (string.eq (ci.intern-str global-id) "tl_alloc_global"))
      "global allocator identity survives capture/reset/install without collision")))

(define (compiler-backend-runtime-test-contains?
  [text : (& text str)]
  [needle : String]) : bool
  (string.contains text (& needle)))

(define (compiler-backend-runtime-test-minimal-features) : runtime_common.CompilerBackendRuntimeFeatures
  (runtime_common.CompilerBackendRuntimeFeatures
    false
    false
    false
    false
    false
    false
    false
    false
    31))

(define (compiler-backend-runtime-test-full-features) : runtime_common.CompilerBackendRuntimeFeatures
  (runtime_common.CompilerBackendRuntimeFeatures
    true
    true
    true
    true
    true
    true
    true
    true
    63))

(test
  compiler-backend-runtime-global-storage-page
  (let
    [features : runtime_common.CompilerBackendRuntimeFeatures
      (compiler-backend-runtime-test-full-features)]
    [linux : String
      (runtime_linux.compiler-backend-runtime-data (& features) false)]
    [windows : String
      (runtime_windows.compiler-backend-runtime-data (& features) false)]
    [header : String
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
.L_tl_global_aggregate_storage_end:"]
    (test.assert-true
      (and
        (string.contains (& linux) (& header))
        (string.contains (& windows) (& header)))
      "both targets start with a fully committed atomic page and a self-owned root")))

(test
  compiler-backend-runtime-memchr-parity
  (let
    [linux : String (runtime_linux.compiler-backend-runtime-memchr-functions)]
    [windows : String
      (runtime_windows.compiler-backend-runtime-memchr-functions)]
    [normalized : String
      (runtime_common.compiler-backend-runtime-replace-all
        (runtime_common.compiler-backend-runtime-replace-all
          (runtime_common.compiler-backend-runtime-replace-all
            (string.replace
              (string.replace linux "    .type tl_memchr,@function\n" "")
              "    .size tl_memchr, . - tl_memchr\n"
              "")
            "%rdi"
            "%rcx")
          "%rsi"
          "%rdx")
        "%dl"
        "%r8b")]
    (test.assert-true
      (string.eq (& normalized) (& windows))
      "both ABIs use the same bounded search and volatile scratch registers")
    (test.assert-true
      (and
        (string.contains (& windows) "    cmpq $16, %rdx\n")
        (string.contains (& windows) "    movdqu (%rcx,%rax), %xmm1\n")
        (string.contains (& windows) "    pcmpeqb %xmm0, %xmm1\n")
        (string.contains (& windows) "    bsfl %r9d, %r9d\n"))
      "full blocks compare bytes in parallel and return the first matching byte")))

(test
  compiler-backend-runtime-leaf-feature-subsets
  (let
    [minimal : runtime_common.CompilerBackendRuntimeFeatures
      (compiler-backend-runtime-test-minimal-features)]
    [full : runtime_common.CompilerBackendRuntimeFeatures
      (compiler-backend-runtime-test-full-features)]
    [linux-min-data : String
      (runtime_linux.compiler-backend-runtime-data (& minimal) false)]
    [windows-min-data : String
      (runtime_windows.compiler-backend-runtime-data (& minimal) false)]
    [linux-full-data : String
      (runtime_linux.compiler-backend-runtime-data (& full) false)]
    [windows-full-data : String
      (runtime_windows.compiler-backend-runtime-data (& full) false)]
    [linux-min-functions : String
      (runtime_linux.compiler-backend-runtime-functions (& minimal))]
    [windows-min-functions : String
      (runtime_windows.compiler-backend-runtime-functions (& minimal))]
    [linux-full-functions : String
      (runtime_linux.compiler-backend-runtime-functions (& full))]
    [windows-full-functions : String
      (runtime_windows.compiler-backend-runtime-functions (& full))]
    [linux-externs : String
      (runtime_linux.compiler-backend-runtime-externs (& full))]
    [windows-min-externs : String
      (runtime_windows.compiler-backend-runtime-externs (& minimal))]
    [windows-full-externs : String
      (runtime_windows.compiler-backend-runtime-externs (& full))]
    [linux-ordinary-alloc : String
      (runtime_linux.compiler-backend-runtime-linux-alloc-functions-base
        false
        false)]
    [linux-profile-ordinary-alloc : String
      (runtime_linux.compiler-backend-runtime-linux-alloc-functions-base
        true
        false)]
    [windows-ordinary-alloc : String
      (runtime_windows.compiler-backend-runtime-windows-alloc-functions-base
        false
        false)]
    [windows-profile-ordinary-alloc : String
      (runtime_windows.compiler-backend-runtime-windows-alloc-functions-base
        true
        false)]
    [windows-aligned-alloc : String
      (runtime_windows.compiler-backend-runtime-windows-aligned-alloc-functions-base
        false
        false)]
    (begin
      (test.assert-true
        (and
          (not
            (compiler-backend-runtime-test-contains?
              (& linux-min-data)
              ".L_tl_global_aggregate_arena:"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-min-data)
              ".L_tl_global_aggregate_arena:"))
          (not
            (compiler-backend-runtime-test-contains?
              (& linux-min-functions)
              "tl_alloc_global:"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-min-functions)
              "tl_alloc_global:"))
          (compiler-backend-runtime-test-contains?
            (& linux-full-data)
            ".L_tl_global_aggregate_arena:")
          (compiler-backend-runtime-test-contains?
            (& windows-full-data)
            ".L_tl_global_aggregate_arena:")
          (compiler-backend-runtime-test-contains?
            (& linux-full-functions)
            "tl_alloc_global:")
          (compiler-backend-runtime-test-contains?
            (& windows-full-functions)
            "tl_alloc_global:"))
        "global storage emits its private owner and allocator together only when selected")
      (test.assert-true
        (compiler-backend-runtime-test-contains? (& linux-min-data) ".tbss")
        "Linux runtime data owns the TLS arena slot")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& linux-min-data)
            "tl_backtrace_stack_low"))
        "minimal Linux data omits backtrace TLS bounds")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-full-data)
          "tl_backtrace_stack_low")
        "backtrace Linux data emits TLS bounds")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& linux-min-data)
            ".L_tl_startup_profile_process_entry_tick"))
        "minimal data omits the process-entry timestamp")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-full-data)
          ".L_tl_startup_profile_process_entry_tick")
        "full Linux data emits the process-entry timestamp")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-full-functions)
          "call QueryPerformanceCounter")
        "full Windows entry captures QPC before argv setup")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-full-functions)
          "tl_startup_profile_process_entry_tick:")
        "full Linux runtime exposes the process-entry timestamp")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains? (& windows-min-data) ".tbss"))
        "Windows runtime data does not emit ELF TLS")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& linux-min-data)
            "tl_profile_alloc_total_bytes"))
        "minimal data omits profile counters")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-full-data)
          "tl_profile_alloc_total_bytes")
        "full Linux data emits profile counters")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-full-data)
          ".L_tl_region_reset_msg")
        "full Windows data emits region-reset diagnostics")
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& windows-min-data)
            "typelisp runtime: 1 GiB main-stack reservation failed")
          (compiler-backend-runtime-test-contains?
            (& windows-min-data)
            "typelisp runtime: stack overflow"))
        "minimal Windows data keeps the main-stack diagnostics")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".globl tl_memcpy")
        "minimal Linux functions keep common memory helpers")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".globl tl_memcpy_fresh")
        "minimal Windows functions keep fresh-copy helper")
      (test.assert-true
        (and
          (not
            (compiler-backend-runtime-test-contains?
              (& linux-min-functions)
              "tl_backtrace_map_begin"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-min-functions)
              "tl_backtrace_map_begin")))
        "minimal runtimes omit backtrace accessors")
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& linux-full-functions)
            "tl_backtrace_map_begin")
          (compiler-backend-runtime-test-contains?
            (& windows-full-functions)
            "tl_backtrace_map_begin"))
        "backtrace runtimes emit map accessors")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          "tl_memcpy:\n    cmpq $1, %rdx\n    je .Ltl_memcpy_one\n    movq %rdx, %rcx\n    cmpq $64, %rcx\n    jbe .Ltl_memcpy_small")
        "Linux tl_memcpy keeps 1-byte shortcut and checks <=64B before overlap")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".Ltl_memcpy_fwd_bulk:\n    movq -8(%rsi,%rdx), %r8\n    leaq -8(%rdi,%rdx), %r9\n    shrq $3, %rcx\n    rep movsq\n    movq %r8, (%r9)\n    ret")
        "Linux tl_memcpy bulk forward path uses rep movsq with preloaded 8B overlap-safe tail")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          "tl_memcpy_fresh:\n    cmpq $1, %rdx\n    je .Ltl_memcpy_one\n    movq %rdx, %rcx\n    cmpq $64, %rcx\n    jbe .Ltl_memcpy_small\n    jmp .Ltl_memcpy_fwd_bulk\n.Ltl_memcpy_fwd:\n    cmpq $8, %rcx\n    jae .Ltl_memcpy_fwd_bulk\n    rep movsb\n    ret")
        "Linux fresh-copy entry keeps 1-byte shortcut and shares the >64B bulk forward core")
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "tl_memcpy:\n    cmpq $64, %r8\n    jbe .Ltl_memcpy_small\n.Ltl_memcpy_setup:")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "tl_memcpy_fresh:\n    cmpq $64, %r8\n    jbe .Ltl_memcpy_small\n.Ltl_memcpy_fresh_setup:\n    movq %rdi, %rax\n    movq %rsi, %r10"))
        "Windows tl_memcpy and tl_memcpy_fresh check <=64B before setup and preserve nonvolatile registers")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".globl tl_memchr")
        "minimal Windows functions keep memchr")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".globl tl_array_zero")
        "minimal Linux functions keep array zero")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".globl tl_mem_fill8")
        "minimal Linux functions keep the general slot fill")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".globl tl_mem_fill8")
        "minimal Windows functions keep the general slot fill")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".globl tl_mem_copy_fwd")
        "minimal Linux functions keep the forward byte copy")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".globl tl_mem_copy_fwd")
        "minimal Windows functions keep the forward byte copy")
      ;; The forward copy must never take memmove's backward arm: `std` in this
      ;; helper would reverse the propagating-overlap case copy_call depends on.
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          "tl_mem_copy_fwd:\n    testq %rdx, %rdx")
        "Linux forward byte copy guards a non-positive count before rep movsb")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".globl tl_mem_copy8_fwd")
        "minimal Linux functions keep the forward slot copy")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".globl tl_mem_copy8_fwd")
        "minimal Windows functions keep the forward slot copy")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          "tl_mem_copy8_fwd:\n    testq %rdx, %rdx")
        "Linux forward slot copy guards a non-positive count before rep movsq")
      ;; The word helper's whole reason to exist: the propagating overlap gets a
      ;; scalar eight-byte loop, not the wide `rep movsq`. Losing that arm is
      ;; the silent miscompile copy_call's word tier would ride on.
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".Ltl_mem_copy8_fwd_loop:\n    movq (%rsi), %rax\n    movq %rax, (%rdi)")
        "Linux forward slot copy keeps a scalar eight-byte propagating loop")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".Ltl_mem_copy8_fwd_loop:\n    movq (%rsi), %r9\n    movq %r9, (%rdi)")
        "Windows forward slot copy keeps a scalar eight-byte propagating loop")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".globl tl_tlci_call_image_entry")
        "minimal Windows functions keep the TLCI image bridge")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".globl tl_arena_current")
        "minimal Linux functions keep the arena API")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          ".globl tl_thread_init")
        "minimal Linux functions keep thread initialization")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-min-functions)
          "tl_thread_init:\n    movq $4096, %rsi\n    xorq %rdi, %rdi\n    movq $3, %rdx\n    movq $0x22, %r10\n    movq $-1, %r8\n    xorq %r9, %r9\n    movq $9, %rax\n    syscall")
        "Linux thread initialization mmap passes fd -1")
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& linux-min-functions)
            ".globl tl_linux_clone")
          (compiler-backend-runtime-test-contains?
            (& linux-min-functions)
            "tl_linux_clone:\n    cmpq $48, %rsi\n    jb .L_tl_linux_clone_einval\n    testq %rcx, %rcx\n    jz .L_tl_linux_clone_einval\n    andq $-16, %rsi\n    subq $32, %rsi\n    movq 0(%rcx), %r8\n    movq 8(%rcx), %r9\n    movq %r8, 0(%rsi)\n    movq %r9, 8(%rsi)\n    movq %rdx, 16(%rsi)\n    movq %rdx, %r10\n    xorq %rdx, %rdx\n    xorq %r8, %r8\n    movq $56, %rax\n    syscall\n    testq %rax, %rax\n    jnz .L_tl_linux_clone_parent\n    xorq %rbp, %rbp\n    pop %rax\n    pop %rdi\n    pop %rsi\n    addq $8, %rsp\n    call *%rax\n    movq %rax, %rdi\n    movq $60, %rax\n    syscall\n    ud2\n.L_tl_linux_clone_einval:\n    movq $-22, %rax\n.L_tl_linux_clone_parent:\n    ret\n    .size tl_linux_clone, . - tl_linux_clone"))
        "minimal Linux functions emit the register-only tl_linux_clone trampoline")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "tl_linux_clone"))
        "Windows runtime omits Linux clone trampoline")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".globl tl_thread_entry_ptr")
        "minimal Windows functions keep the thread entry bridge")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& linux-min-functions)
            "tl_arena_debug"))
        "minimal Linux functions omit arena debug guards")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "tl_arena_debug"))
        "minimal Windows functions omit arena debug guards")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& linux-min-data)
            ".L_tl_arena_debug_roots"))
        "minimal Linux data omits the arena debug registry")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& windows-min-data)
            ".L_tl_arena_debug_roots"))
        "minimal Windows data omits the arena debug registry")
      (let
        [text : String
          (runtime_linux.compiler-backend-runtime-linux-arena-functions
            false
            false)]
        (test.assert-true
          (not (compiler-backend-runtime-test-contains? (& text) "arena_debug"))
          "disabled Linux arena debug emits no arena-debug hooks"))
      (let
        [text : String
          (runtime_linux.compiler-backend-runtime-region-reset-functions
            false
            false)]
        (test.assert-true
          (not (compiler-backend-runtime-test-contains? (& text) "arena_debug"))
          "disabled Linux reset debug emits no arena-debug hooks"))
      (let
        [text : String
          (runtime_linux.compiler-backend-runtime-linux-aligned-alloc-functions-base
            false
            false)]
        (test.assert-true
          (not (compiler-backend-runtime-test-contains? (& text) "arena_debug"))
          "disabled Linux allocator debug emits no arena-debug hooks"))
      (let
        [text : String
          (runtime_windows.compiler-backend-runtime-windows-arena-functions
            false
            false)]
        (test.assert-true
          (not (compiler-backend-runtime-test-contains? (& text) "arena_debug"))
          "disabled Windows arena debug emits no arena-debug hooks"))
      (let
        [text : String
          (runtime_windows.compiler-backend-runtime-windows-region-reset-functions
            false
            false)]
        (test.assert-true
          (not (compiler-backend-runtime-test-contains? (& text) "arena_debug"))
          "disabled Windows reset debug emits no arena-debug hooks"))
      (let
        [text : String
          (runtime_windows.compiler-backend-runtime-windows-aligned-alloc-functions-base
            false
            false)]
        (test.assert-true
          (not (compiler-backend-runtime-test-contains? (& text) "arena_debug"))
          "disabled Windows allocator debug emits no arena-debug hooks"))
      (test.assert-true
        (and
          (= (string.string-length (& linux-ordinary-alloc)) 7315)
          (= (hash.string-key (& linux-ordinary-alloc)) 1026944384)
          (= (string.string-length (& linux-profile-ordinary-alloc)) 13948)
          (= (hash.string-key (& linux-profile-ordinary-alloc)) 614218927)
          (= (string.string-length (& windows-ordinary-alloc)) 13900)
          (= (hash.string-key (& windows-ordinary-alloc)) 1070032323)
          (= (string.string-length (& windows-profile-ordinary-alloc)) 20573)
          (= (hash.string-key (& windows-profile-ordinary-alloc)) 1677209187))
        "ordinary tl_alloc assembly matches the reviewed base/profile payloads")
      (test.assert-true
        (and
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-aligned-alloc)
              "%rbx"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-aligned-alloc)
              "%rsi"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-aligned-alloc)
              "%rdi"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-aligned-alloc)
              "%r12"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-aligned-alloc)
              "%r13"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-aligned-alloc)
              "%r14"))
          (not
            (compiler-backend-runtime-test-contains?
              (& windows-aligned-alloc)
              "%r15")))
        "Win64 aligned allocator preserves every nonvolatile register except framed rbp")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& linux-min-functions)
            ".globl tl_alloc"))
        "minimal Linux functions omit optional allocation")
      (test.assert-true
        (not
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "tl_tlci_call_macro_entry:"))
        "minimal Windows functions omit the macro-entry bridge")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-full-functions)
          ".globl tl_region_reset")
        "full Linux functions emit region reset")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-full-functions)
          ".globl tl_alloc")
        "full Windows functions emit the allocator")
      (let
        [linux-zeroed : String
          (runtime_linux.compiler-backend-runtime-linux-alloc-zeroed-functions
            false)]
        [windows-zeroed : String
          (runtime_windows.compiler-backend-runtime-windows-alloc-zeroed-functions
            false)]
        (test.assert-true
          (and
            (compiler-backend-runtime-test-contains?
              (& linux-zeroed)
              ".L_tl_alloc_zeroed_check:\n    testq $5, 48(%r9)\n    jnz .L_tl_alloc_zeroed_fill\n    ret\n")
            (compiler-backend-runtime-test-contains?
              (& windows-zeroed)
              ".L_tl_alloc_zeroed_check:\n    testq $5, 48(%r9)\n    jnz .L_tl_alloc_zeroed_fill\n    ret\n")
            (compiler-backend-runtime-test-contains?
              (& linux-zeroed)
              "cmpq $16, %rdx\n    ja .L_tl_alloc_zeroed_gt16\n    cmpq $8, %rdx\n    jb .L_tl_alloc_zeroed_lt8\n    movq $0, (%rax)\n    movq $0, -8(%rax,%rdx)")
            (compiler-backend-runtime-test-contains?
              (& linux-zeroed)
              ".L_tl_alloc_zeroed_bulk:\n    pxor %xmm0, %xmm0\n    cmpq $128, %rdx\n    jb .L_tl_alloc_zeroed_64_127\n    movq %rax, %r8\n    movq %rdx, %rcx\n    subq $128, %rcx\n.L_tl_alloc_zeroed_128:\n    movups %xmm0, (%r8)")
            (compiler-backend-runtime-test-contains?
              (& linux-zeroed)
              ".L_tl_alloc_zeroed_tail64:\n    movups %xmm0, -64(%rax,%rdx)")
            (not
              (compiler-backend-runtime-test-contains?
                (& linux-zeroed)
                "rep stos"))
            (not
              (compiler-backend-runtime-test-contains?
                (& windows-zeroed)
                "rep stos"))
            (not
              (compiler-backend-runtime-test-contains?
                (& windows-zeroed)
                "%rdi")))
          "tl_alloc_zeroed applies virgin skip to all sizes, uses 8B/<8B + SSE2 fills, and never touches Win64 %rdi"))
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& linux-full-functions)
            ".globl tl_alloc_aligned")
          (compiler-backend-runtime-test-contains?
            (& windows-full-functions)
            ".globl tl_alloc_aligned")
          (compiler-backend-runtime-test-contains?
            (& linux-full-functions)
            "cmpq $4096, %rsi")
          (compiler-backend-runtime-test-contains?
            (& windows-full-functions)
            "cmpq $4096, %rdx")
          (compiler-backend-runtime-test-contains?
            (& linux-full-functions)
            "testq %rdi, %rdi\n    js .L_tl_alloc_aligned_abort")
          (compiler-backend-runtime-test-contains?
            (& windows-full-functions)
            "testq %rcx, %rcx\n    js .L_tl_alloc_aligned_win_abort")
          (compiler-backend-runtime-test-contains?
            (& linux-full-functions)
            "addq $7, %rdi\n    jc .L_tl_alloc_aligned_abort\n    jo .L_tl_alloc_aligned_abort")
          (compiler-backend-runtime-test-contains?
            (& windows-full-functions)
            "addq $7, %rcx\n    jc .L_tl_alloc_aligned_win_abort\n    jo .L_tl_alloc_aligned_win_abort")
          (compiler-backend-runtime-test-contains?
            (& linux-full-functions)
            ".L_tl_alloc_aligned_atomic_cas:")
          (compiler-backend-runtime-test-contains?
            (& windows-full-functions)
            ".L_tl_alloc_aligned_win_atomic_cas:"))
        "aligned allocators validate size, rounding, cap, and atomic CAS paths")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-full-functions)
          ".L_tl_arena_mmap:\n    movq $3, %rdx\n    movq $0x22, %r10\n    movq $-1, %r8\n    xorq %r9, %r9\n    movq $9, %rax\n    syscall")
        "Linux arena mmap passes fd -1")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-full-functions)
          "tl_tlci_call_macro_entry:")
        "full Windows functions emit the macro-entry bridge")
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "movl $0x10000, %ecx\n    movl $0x40000000, %edx")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "leaq .L_tl_main_fiber(%rip), %r9")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "call CreateFiberEx\n    testq %rax, %rax")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "leaq .L_tl_stack_overflow_filter(%rip), %rcx\n    call SetUnhandledExceptionFilter\n    xorl %ecx, %ecx\n    call ConvertThreadToFiber")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            "movl $0x10000, 32(%rsp)\n    leaq 32(%rsp), %rcx\n    call SetThreadStackGuarantee"))
        "minimal Windows entry reserves the guarded 1 GiB main fiber")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-functions)
          ".L_tl_main_stack_reservation_failed:\n    movl $-12, %ecx")
        "Windows main-stack failure stays on the bootstrap stack")
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            ".L_tl_stack_overflow_filter:\n    subq $40, %rsp\n    .seh_stackalloc 40\n    .seh_endprologue\n    movq (%rcx), %rax\n    cmpl $0xc00000fd, (%rax)")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            ".seh_proc _tl_start")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            ".seh_proc .L_tl_main_fiber")
          (compiler-backend-runtime-test-contains?
            (& windows-min-functions)
            ".seh_proc .L_tl_stack_overflow_filter"))
        "Windows entry and callbacks carry SEH unwind metadata")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& linux-full-functions)
          "%fs:tl_current_arena@tpoff")
        "Linux functions use the ELF TLS arena slot")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-full-functions)
          "%gs:0x28")
        "Windows functions use the TEB arena slot")
      (cfg
        (any compiler-arena-debug test)
        (begin
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& linux-full-functions)
              ".globl tl_arena_debug_protect_never_reset")
            "debug Linux runtime emits the protect operation")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& windows-full-functions)
              ".globl tl_arena_debug_assert_pool_install")
            "debug Windows runtime emits the pool-install assertion")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& linux-full-functions)
              "pushq %rcx\n    movq %rax, %rdi\n    call .L_tl_arena_debug_register_root\n    popq %rcx")
            "debug Linux arena root registration preserves %rcx around the table scan")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& windows-full-functions)
              "call .L_tl_arena_debug_unregister_root")
            "debug Windows destruction unregisters roots")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& linux-full-functions)
              "orq $8, 48(%rdi)")
            "debug protection uses a flag separate from atomic state")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& linux-full-data)
              ".L_tl_arena_debug_roots")
            "debug Linux data emits the root registry")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& windows-full-data)
              ".L_tl_arena_debug_roots")
            "debug Windows data emits the root registry")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& linux-full-functions)
              "jnz tl_arena_debug_destroy_abort")
            "debug Linux destroy fails before release")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& windows-full-functions)
              "call tl_arena_debug_reset_abort")
            "debug Windows reset fails through the stable operation abort")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& windows-full-functions)
              "testq $8, 48(%r13)\n    jz .L_tl_region_reset_win_mark_debug_guard_done\n    subq $32, %rsp\n    call tl_arena_debug_reset_abort\n.L_tl_region_reset_win_mark_debug_guard_done:")
            "debug Windows marked reset calls abort with aligned shadow space")
          (test.assert-true
            (compiler-backend-runtime-test-contains?
              (& linux-full-functions)
              "lock cmpxchgq %rcx, 48(%r9)")
            "debug mode preserves the atomic 1/3 lock protocol"))
        unit)
      (test.assert-true
        (string.eq linux-externs "")
        "Linux leaf has no backend runtime extern set")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-min-externs)
          ".extern WriteFile")
        "minimal Windows externs keep startup failure write support")
      (test.assert-true
        (and
          (compiler-backend-runtime-test-contains?
            (& windows-min-externs)
            ".extern ConvertThreadToFiber")
          (compiler-backend-runtime-test-contains?
            (& windows-min-externs)
            ".extern CreateFiberEx")
          (compiler-backend-runtime-test-contains?
            (& windows-min-externs)
            ".extern SwitchToFiber")
          (compiler-backend-runtime-test-contains?
            (& windows-min-externs)
            ".extern SetThreadStackGuarantee")
          (compiler-backend-runtime-test-contains?
            (& windows-min-externs)
            ".extern SetUnhandledExceptionFilter"))
        "minimal Windows externs include the fiber stack API")
      (test.assert-true
        (compiler-backend-runtime-test-contains?
          (& windows-full-externs)
          ".extern QueryPerformanceCounter")
        "full Windows externs include the entry clock dependency"))))