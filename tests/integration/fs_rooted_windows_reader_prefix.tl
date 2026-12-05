;; A short native read initializes only the prefix of a borrowed interior view.
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.fs_rooted_windows as rooted)
(import stdlib.io)
(import stdlib.string)

(define (never) : bool
  false)

(define (ok? [outcome : rooted.Outcome]) : bool
  (match outcome
    [(Ok) true]
    [_ false]))

(define (round-trip [path : (& str)]) : bool
  (with
    ([directory (rooted.open-root path never) rooted.drop-directory])
    (unless
      (ok? (rooted.directory-status (& directory)).operation)
      (return false))
    (with
      ([file
          (rooted.create-file (& directory) "payload" 255 never)
          rooted.drop-file])
      (let
        [data : String "xy"]
        [result
          (rooted.finish!
            (&mut file)
            (byte_buf.str-as-bytes (& data))
            2
            false
            true
            never)]
        (unless
          (and (ok? result.status.operation) (ok? result.status.close))
          (return false))))
    (with
      ([reader
          (rooted.open-reader (& directory) "payload" 255 never)
          rooted.drop-reader])
      (let
        [buffer : byte_buf.ByteBuf (byte_buf.from-string "......")]
        [result
          (rooted.read-into!
            (&mut reader)
            (byte_buf.bytes-mut-slice-view
              (byte_buf.as-mut-bytes (&mut buffer))
              1
              4)
            4
            never)]
        (and
          (match result
            [(Progress count) (= count 2)]
            [_ false])
          (string.eq (byte_buf.to-string buffer) ".xy...")
          (ok? (rooted.close-reader! (&mut reader)))
          (match (rooted.close-reader! (&mut reader))
            [(Closed) true]
            [_ false]))))))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "." "reader-prefix")
    [(ErrIoString _) 1]
    [(OkIoString root)
      (let
        [correct (round-trip (& root))]
        [child : String (fs.path-join (& root) "payload")]
        [removed (fs.try-remove-file-if-exists (& child))]
        [cleaned (fs.try-remove-dir (& root))]
        (if (and
          correct
          (io.result-unit-ok? removed)
          (io.result-unit-ok? cleaned))
          42
          2))]))