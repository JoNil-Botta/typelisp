(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (status-peak-kib [status : (& status str)]) : i64
  (let
    [offset : i64 0]
    [length : i64 (string.string-length status)]
    (while (< offset length)
      (let
        [end : i64 (string.index-of-byte status offset (cast '\n' : u8))]
        (when (< end 0) (return -1))
        (when
          (and
            (>= (- end offset) 6)
            (string.eq (string.substring-view status offset 6) "VmHWM:"))
          (let
            [value : (& status str)
              (string.trim-left-view
                (string.substring-view status (+ offset 6) (- end (+ offset 6))))]
            [space : i64 (string.index-of-byte value 0 (cast ' ' : u8))]
            (when (< space 0) (return -1))
            (return
              (match (string.parse-i64 (string.substring-view value 0 space))
                [(OkParseI64 kib) kib]
                [(ErrParseI64 _) -1]))))
        (set! offset (+ end 1))))
    -1))

;; The REPL runs this probe in a child, so VmHWM describes the compiler
;; that processed all the preceding queries, including the final eval.
(define (repl-rss-bounded?) : bool
  (let
    [linux-get-parent-pid : i64 110]
    [parent : i64
      (unsafe
        (syscall linux-get-parent-pid))]
    [path : String
      (str_cat.str-cat "/proc/" (string.int->string parent) "/status")]
    (match (io.file-open (& path) (OpenRead))
      [(OkIoFile handle)
        (let
          [read : io.ResultIoRead (io.file-read-chunk (& handle) 4096)]
          [closed : io.ResultIoUnit (io.file-close handle)]
          (match read
            [(OkIoRead chunk)
              (let
                [peak : i64
                  (status-peak-kib
                    (& (byte_buf.to-string (io.file-read-bytes chunk))))]
                (and
                  (io.result-unit-ok? closed)
                  (> peak 0)
                  (< peak (* 192 1024))))]
            [(ErrIoRead _) false]))]
      [(ErrIoFile _) false])))