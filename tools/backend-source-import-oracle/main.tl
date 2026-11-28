;; Test-only driver for the public standalone backend source helpers.
(import compiler_backend_state as be_state)
(import compiler_backend as backend)
(import compiler_diagnostic as diagnostic)
(import compiler_backend_source_tests as source_tests)
(import stdlib.io)
(import stdlib.byte_buf)
(import stdlib.string)

(define (main) : i64
  (unless
    (= (io.arg-count) 5)
    (io.panic
      "usage: backend-source-import-oracle linux|windows asm|object SOURCE OUTPUT"))
  (let
    [target : be_state.CompilerBackendTarget
      (if (string.eq (io.arg 1) "linux")
        (be_state.CompilerBackendTarget.Linux)
        (if (string.eq (io.arg 1) "windows")
          (be_state.CompilerBackendTarget.Windows)
          (io.panic "expected linux or windows")))]
    [source : String (byte_buf.to-string (io.read-file (io.arg 3)))]
    (let
      [result : be_state.ResultCompilerBackend
        (if (string.eq (io.arg 2) "asm")
          (backend.compiler-backend-emit-source-for-target source target)
          (if (string.eq (io.arg 2) "object")
            (source_tests.assemble-source-for-target source target)
            (io.panic "expected asm or object")))]
      (match result
        [(Ok bytes)
          (io.write-file (io.arg 4) (byte_buf.str-as-bytes (& bytes)))
          0]
        [(Err error)
          (io.eprintln
            "{}"
            (diagnostic.compiler-diagnostic-render (& (__tl-box-place error))))
          1]))))