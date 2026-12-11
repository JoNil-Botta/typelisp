;; The TypeLisp half of the glibc C-runtime PIE oracle (#7042), compiled with
;; the shared-object code model: the C runtime calls this `main`, which calls
;; libc's `getpid` and the C object's `crt_scale` and exits with its result.
(import stdlib.io)
(import stdlib.string)

(extern (crt_scale [value : i64]) : i64)
(extern (getpid) : i32)

(define (main) : i64
  (let
    [pid : i32 (getpid)]
    [value : i64 (crt_scale 21)]
    (io.print
      "typelisp: {} {}\n"
      (string.int->string value)
      (if (> pid 0)
        "pid"
        "no pid"))
    value))