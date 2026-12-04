(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as string_vec)

(define (nonempty-env [name : (& str)] [fallback : String]) : String
  (match (env.get name)
    [(EnvSomeString value)
      (if (string.eq (& value) "")
        fallback
        value)]
    [(EnvNoString) fallback]))

;; The integration gate exports its bootstrapped compiler. Keep the runner's
;; stage0 selection for direct invocation of the integration script.
(define (compiler-command) : String
  (let
    [stage0 (nonempty-env "TYPELISP_STAGE0_DIR" "target/stage0")]
    (nonempty-env
      "TYPELISP_BIN"
      (fs.path-join (& stage0) (cfg windows "typelisp.exe" "typelisp")))))

(define (run [payload : (& str)]) : i64
  (let
    [case-dir : String (fs.dirname (& (io.arg 0)))]
    [argv : string_vec.Vec (string_vec.with-capacity 9)]
    (string_vec.push-ref! (&mut argv) "run")
    (string_vec.push-ref! (&mut argv) (fs.path-join (& case-dir) payload))
    (string_vec.push-ref! (&mut argv) "--stdlib-root")
    (string_vec.push-ref! (&mut argv) (fs.path-join (& case-dir) "stdlib"))
    (string_vec.push-ref! (&mut argv) "--no-prebuilt-stdlib")
    (string_vec.push-ref! (&mut argv) "--opt-level")
    (string_vec.push-ref! (&mut argv) "2")
    (string_vec.push-ref! (&mut argv) "--cfg")
    (string_vec.push-ref!
      (&mut argv)
      (cfg windows "rooted-windows-test" "fs-rooted-linux-test-hooks"))
    (match (process.run
      (process.command-from-argv-vec (compiler-command) (& argv)))
      [(OkProcessOutput output)
        (let
          [status : i64 (process.output-status (& output))]
          (unless
            (= status 42)
            (io.print-error (& (process.output-stdout (& output))))
            (io.print-error (& (process.output-stderr (& output))))
            (io.panic "checkout fault fixture did not complete"))
          status)]
      [(ErrProcessOutput error) (io.panic (& (process.error-message error)))])))

(define (main) : i64
  (run "git_checkout_materialize_fault_payload.tl"))