;; Hosted Linux stack oracle using the production final assembler.
(import compiler_backend_operands as be_operand)
(import compiler_backend_state as be_state)
(import build_run_core as build)
(import compiler_backend as backend)
(import compiler_backend_scalar as be_scalar)
(import compiler_assemble_linux_x64 as asm)
(import compiler_x64_mir_object as mir_obj)
(import stdlib.vector)
(import (vector.vector String) as roots)
(import sym_i64_env as cfg)
(import stdlib.io)
(import stdlib.byte_buf)
(import stdlib.string)
(import stdlib.str_cat)

(define (generate-small [path : String]) : unit
  (let
    [source : String
      "(define (dive [n : i64]) (:export-symbol \"stack_dive\") : i64\n  (let [child : i64 (dive (+ n 1))]\n    (+ child n)))\n(define (main) : i64 (+ (dive 1) 1))\n"]
    (io.write-file path (byte_buf.str-as-bytes (& source)))))

(define (main) : i64
  (cond
    [(and
        (= (io.arg-count) 5)
        (or (string.eq (io.arg 1) "combo") (string.eq (io.arg 1) "combo-plain")))
      (let
        [entry : i64 (string.>int (io.arg 2))]
        [staging : i64 (string.>int (io.arg 3))]
        [raw : String
          (str_cat.str-cat
            ".text\n.globl combo\n.type combo,@function\ncombo:\n"
            (be_scalar.compiler-backend-emit-stack-sub
              (be_state.compiler-backend-target-policy-new
                (be_state.CompilerBackendTarget.Linux))
              entry)
            (be_operand.compiler-backend-emit-call-space-sub staging)
            "    movb $0, (%rsp)\n    incq body_count(%rip)\n"
            (be_operand.compiler-backend-emit-call-space-add staging)
            (be_operand.compiler-backend-emit-call-space-add entry)
            "    ret\n.size combo, .-combo\n")]
        [assembly : String
          (if (string.eq (io.arg 1) "combo-plain")
            raw
            (backend.compiler-backend-peephole-asm-drop-fallthrough-target
              raw
              (be_state.CompilerBackendTarget.Linux)
              true))]
        (io.write-file (io.arg 4) (byte_buf.str-as-bytes (& assembly)))
        0)]
    [(and
        (= (io.arg-count) 5)
        (or (string.eq (io.arg 1) "plan") (string.eq (io.arg 1) "transient")))
      (let
        [size : i64 (string.>int (io.arg 2))]
        [entry? : bool (string.eq (io.arg 1) "plan")]
        [assembly : String
          (str_cat.str-cat
            ".text\n.globl probe\nprobe:\n    pushq %rbp\n    movq %rsp, %rbp\n"
            (if (>
              size
              (if entry?
                32768
                4096))
              (be_operand.compiler-backend-emit-stack-probe size)
              (be_scalar.compiler-backend-emit-stack-sub
                (be_state.compiler-backend-target-policy-new
                  (be_state.CompilerBackendTarget.Linux))
                size)))]
        (io.write-file (io.arg 3) (byte_buf.str-as-bytes (& assembly)))
        (match (asm.assemble-linux-x64 (& assembly))
          [(Ok bytes)
            (io.write-file (io.arg 4) (byte_buf.str-as-bytes (& bytes)))
            0]
          [(Err message)
            (io.eprintln "{}" message)
            1]))]
    [(and (= (io.arg-count) 3) (string.eq (io.arg 1) "generate-small"))
      (generate-small (io.arg 2))
      0]
    [(and (= (io.arg-count) 5) (string.eq (io.arg 1) "object"))
      (let
        [search : roots.Vec (roots.new)]
        [link-inputs : build.SourceToolLinkInputs
          (build.source-tool-link-inputs-empty)]
        (roots.push-ref! (&mut search) "stdlib")
        (roots.push-ref! (&mut search) "src")
        (match (build.source-tool-emit-program-assembly
          (io.arg 2)
          (build.SourceToolProgram.Source
            search
            (cfg.sym-i64-empty)
            build.SourceToolLint.Disabled)
          (be_state.CompilerBackendTarget.Linux)
          (string.>int (io.arg 3))
          (be_state.CompilerBackendMode.Scalar)
          (&mut link-inputs))
          [(Ok object-unit)
            (match (mir_obj.emit-obj
              (& object-unit)
              (be_state.CompilerBackendTarget.Linux)
              (io.arg 2)
              (io.arg 4))
              [(Ok) 0]
              [(Err message)
                (io.eprintln "{}" message)
                1])]
          [(Err message)
            (io.eprintln "{}" message)
            1]))]
    [else
      (io.eprintln
        "usage: linux-stack-protection plan|transient SIZE ASM OBJECT | combo ENTRY STAGING ASM | generate-small SOURCE | object SOURCE OPT OUTPUT")
      2]))