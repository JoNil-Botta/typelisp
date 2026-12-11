(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import compiler_backend_program_data as be_data)
(import compiler_builtin_ids as cbi)
(import compiler_backend_runtime_common as common)
(import compiler_backend_runtime_linux as linux)
(import compiler_backend_runtime_windows as windows)
(import compiler_ir_types as ir)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.test)

(define (leaf-name [i : i64]) : String
  (cond
    [(= i 0) "tl_memchr"]
    [(= i 1) "tl_tlci_call_image_entry"]
    [(= i 2) "tl_mem_copy_fwd"]
    [(= i 3) "tl_mem_copy8_fwd"]
    [else "tl_mem_fill8"]))

(define (check-reference [which : i64] [mode : i64]) : unit
  (let
    [name : String (leaf-name which)]
    [link : i64 (ci.intern (string.copy (& name)))]
    [alias : i64 (ci.intern "runtime-leaf-alias")]
    [source : i64 (ci.intern "runtime-leaf-source")]
    [state
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [externs
      (ir.compiler-ir-extern-seq1
        (Extern
          alias
          source
          name
          (Unit)
          (C)
          link
          (ast.ast-extern-link-input-list-new)
          false
          (ir.CompilerIrReturnStorage.None)
          false
          (ir.CompilerIrGlobalStorage.Word)
          false))]
    [index (be_data.compiler-backend-runtime-index-empty)]
    [refs (be_state.compiler-backend-symbol-set-new 1)]
    ;; An unused extern declaration is deliberately insufficient. Keep the
    ;; linked helper for either call identity or an address-taking reference.
    (when
      (and (> mode 0) (< mode 4))
      (let
        [instr : ir.CompilerIrInstr
          (Call
            0
            (if (= mode 1)
              link
              (if (= mode 2)
                alias
                source))
            (Nil)
            (Unit))]
        (be_data.compiler-backend-runtime-index-instr (&mut index) (& instr))))
    (when
      (and (>= mode 4) (<= mode 6))
      (be_state.compiler-backend-symbol-set-add!
        (&mut refs)
        (if (= mode 4)
          link
          (if (= mode 5)
            alias
            source))
        1))
    (when
      (= mode 7)
      (let
        [instr : ir.CompilerIrInstr (TailCall alias (Nil) (Unit))]
        (be_data.compiler-backend-runtime-index-instr (&mut index) (& instr))))
    (test.assert-i64-eq
      (be_data.compiler-backend-runtime-used-leaf-mask
        state
        index
        (& refs)
        externs)
      (if (= mode 0)
        0
        (shl 1 which))
      "direct, alias and address-taken runtime leaf references")))

(test
  runtime-leaf-reference-inventory
  (for [which (iterator.range 0 5)]
    (for [mode (iterator.range 0 8)]
      (check-reference which mode))))

(define (leaf-features [mask : i64]) : common.CompilerBackendRuntimeFeatures
  (common.CompilerBackendRuntimeFeatures
    false
    false
    false
    false
    false
    false
    false
    false
    mask))

(test
  runtime-member-requires-the-complete-default-recipe
  (for [variant (iterator.range 0 11)]
    (let
      [features
        (common.CompilerBackendRuntimeFeatures
          (!= variant 1)
          (!= variant 2)
          (!= variant 3)
          (= variant 4)
          (= variant 5)
          (= variant 6)
          (= variant 7)
          (= variant 8)
          (cond [(= variant 9) 31] [(= variant 10) 127] [else 63]))]
      (test.assert-true
        (=
          (common.compiler-backend-runtime-default? (& features))
          (= variant 0))
        "only the ordinary full Linux runtime can use the archive member"))))

(test
  runtime-leaf-recipe-subsets
  (for [mask (iterator.range 0 32)]
    (let
      [features (leaf-features mask)]
      [asm (linux.compiler-backend-runtime-functions (& features))]
      [win (windows.compiler-backend-runtime-functions (& features))]
      [full (leaf-features 31)]
      (test.assert-true
        (string.contains (& asm) ".globl tl_memcpy\n")
        "forward copy leaves retain their common copy core")
      (test.assert-true
        (string.eq win (windows.compiler-backend-runtime-functions (& full)))
        "Linux leaf selection preserves Windows runtime")
      (for [which (iterator.range 0 5)]
        (let
          [anchor (str_cat.str-cat ".globl " (leaf-name which) "\n" "")]
          (test.assert-true
            (=
              (string.contains (& asm) (& anchor))
              (!= (bit-and mask (shl 1 which)) 0))
            "only selected runtime leaves are emitted"))))))

(test
  runtime-leaf-selection-keeps-library-and-windows-recipes
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [index (be_data.compiler-backend-runtime-index-empty)]
    [refs (be_state.compiler-backend-symbol-set-new 1)]
    [externs (ir.compiler-ir-extern-seq-empty)]
    [sanitizer : i64 (ci.intern "tl_arena_sanitize_enable")]
    [state
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    (match (be_data.compiler-backend-runtime-plan-for-with-backend-state
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))
      (ir.compiler-ir-function-seq-empty)
      (ir.clone-compiler-ir-extern-seq (& externs)))
      [(Ok plan)
        (let
          [executable
            (be_data.compiler-backend-runtime-features-for-emission
              (Linux)
              plan
              state
              index
              (& refs)
              (& externs)
              true)]
          [library
            (be_data.compiler-backend-runtime-features-for-emission
              (Linux)
              plan
              state
              index
              (& refs)
              (& externs)
              false)]
          [win
            (be_data.compiler-backend-runtime-features-for-emission
              (Windows)
              plan
              state
              index
              (& refs)
              (& externs)
              true)]
          (test.assert-i64-eq
            executable.leaf-mask
            0
            "unused executable helpers")
          (test.assert-i64-eq
            library.leaf-mask
            31
            "entryless library helper exports")
          (test.assert-i64-eq win.leaf-mask 31 "Windows helper selection")
          (be_state.compiler-backend-state-set-archive-runtime!
            state
            true
            false)
          (for [count (iterator.range 0 2)]
            (let
              [archive-refs (be_state.compiler-backend-symbol-set-new 1)]
              (when
                (= count 1)
                (be_state.compiler-backend-symbol-set-add!
                  (&mut archive-refs)
                  sanitizer
                  1))
              (let
                [archive
                  (be_data.compiler-backend-runtime-features-for-emission
                    (Linux)
                    plan
                    state
                    index
                    (& archive-refs)
                    (& (ir.compiler-ir-extern-seq-empty))
                    true)]
                (test.assert-i64-eq
                  archive.leaf-mask
                  (+ 63 (* 64 count))
                  "archive runtime enables the sanitizer only when referenced")))))]
      [_ (test.assert-true false "runtime plan")])))