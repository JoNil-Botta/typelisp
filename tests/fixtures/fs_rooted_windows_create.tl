(import stdlib.byte_buf)
(import stdlib.fs_rooted_windows as rooted)

(define (never) : bool
  false)

(define (main) : i64
  (with
    ([dir (rooted.open-root "." never) rooted.drop-directory]
      [file (rooted.create-file (& dir) "child" 255 never) rooted.drop-file])
    (let
      [data : String "payload"]
      [result
        (rooted.finish!
          (&mut file)
          (byte_buf.str-as-bytes (& data))
          7
          false
          true
          never)]
      (match result.status.operation
        [(Ok)
          (match result.status.close
            [(Ok) 42]
            [_ 2])]
        [_ 1]))))