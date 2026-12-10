;; Build this tool against each compiler source tree for object
;; identity. Source roots under test are supplied separately from its backend.
(import compiler_backend_state as be_state)
(import build_run_core as build)
(import compiler_x64_mir_object as mir_obj)
(import stdlib.vector)
(import (vector.vector String) as roots)
(import sym_i64_env as cfg)
(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (when (not (= (io.arg-count) 7)) (return 2))
  (let
    [search : roots.Vec (roots.new)]
    [link-inputs : build.SourceToolLinkInputs
      (build.source-tool-link-inputs-empty)]
    [target : be_state.CompilerBackendTarget
      (if (string.eq (io.arg 1) "windows")
        (be_state.CompilerBackendTarget.Windows)
        (be_state.CompilerBackendTarget.Linux))]
    (roots.push-ref! (&mut search) (io.arg 5))
    (roots.push-ref! (&mut search) (io.arg 6))
    (match (build.source-tool-emit-program-assembly
      (io.arg 2)
      (build.SourceToolProgram.Source
        search
        (cfg.sym-i64-empty)
        build.SourceToolLint.Disabled)
      target
      (string.>int (io.arg 3))
      (be_state.CompilerBackendMode.Scalar)
      (&mut link-inputs))
      [(Ok object-unit)
        (match (mir_obj.emit-obj (& object-unit) target (io.arg 2) (io.arg 4))
          [(Ok) 0]
          [(Err message)
            (io.eprintln "{}" message)
            1])]
      [(Err message)
        (io.eprintln "{}" message)
        1])))