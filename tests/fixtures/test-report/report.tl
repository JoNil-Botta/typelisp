(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.runtime)
(import stdlib.test)

(define (write-bytes [values : (& (Slice i64))] [stdout? : bool]) : unit
  (let
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 (length values))]
    (for [index (iterator.range 0 (length values))]
      (set! (array-ref bytes index) (cast (array-ref values index) : u8)))
    (let
      [buf : byte_buf.ByteBuf (byte_buf.from-array bytes)]
      (if stdout?
        (io.stdout-write (byte_buf.as-bytes (& buf)))
        (io.stderr-write (byte_buf.as-bytes (& buf)))))))

(test
  pass-case
  (io.stdout-write (byte_buf.str-as-bytes "plain <&\"> out\nline2\n")))

(test fail-case (test.assert-i64-eq 1 2 "values <differ> & \"quoted\""))

(test
  hostile-output
  (:should-fail "binary output with an assertion")
  (write-bytes (& (array 65 0 255 66 10)) true)
  (write-bytes (& (array 101 114 114 13 10 1)) false)
  (test.assert-true false "expected ]]> failure"))

(test skipped (:ignore "flaky <host> & \"quoted\"") unit)

(test slow-case (:slow) unit)

(test
  crash
  (io.stdout-write (byte_buf.str-as-bytes "before exit\n"))
  (runtime.os-exit 3))

(test
  hang
  (:timeout-ms 300)
  (while true
    unit))

(test last-pass unit)