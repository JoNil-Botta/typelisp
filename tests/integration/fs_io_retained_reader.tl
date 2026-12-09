(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.fs_rooted_linux as rooted)
(import stdlib.io)
(import stdlib.string)

(define (length-mismatch? [result : rooted.FsLinuxRootedResult]) : bool
  (match result
    [(LinuxRootedLengthMismatch) true]
    [_ false]))

(define (cancel-now) : bool
  true)

(define (cancelled? [result : rooted.FsLinuxRootedResult]) : bool
  (match result
    [(LinuxRootedCancelled) true]
    [_ false]))

(define (read-retained [directory : (& directory str)]) : i64
  (with
    ([root
        (rooted.linux-rooted-open-root
          directory
          rooted.linux-rooted-never-cancelled)
        rooted.cleanup-linux-rooted-directory])
    (with
      ([reader
          (rooted.linux-rooted-reopen-file
            (& root)
            "before"
            rooted.linux-rooted-never-cancelled)
          rooted.cleanup-linux-rooted-read-file])
      (unless (rooted.linux-rooted-read-file-open? (& reader)) (return 11))
      (unless
        (rooted.linux-rooted-result-ok?
          (rooted.linux-rooted-rename-no-replace
            (& root)
            "before"
            (& root)
            "after"
            rooted.linux-rooted-never-cancelled))
        (return 12))
      (let
        [exact
          (rooted.linux-rooted-read-file-check-length
            (& reader)
            5
            rooted.linux-rooted-never-cancelled)]
        (unless (rooted.linux-rooted-result-ok? exact) (return 13)))
      (let
        [shorter
          (rooted.linux-rooted-read-file-check-length
            (& reader)
            4
            rooted.linux-rooted-never-cancelled)]
        (unless (length-mismatch? shorter) (return 14)))
      (let
        [buf : byte_buf.ByteBuf (byte_buf.from-string ".......")]
        [first
          (rooted.linux-rooted-read-file-into!
            (&mut reader)
            (byte_buf.as-mut-bytes (&mut buf))
            7
            rooted.linux-rooted-never-cancelled)]
        (unless
          (= (rooted.linux-rooted-read-into-count (& first)) 5)
          (return 15))
        (unless (= (byte_buf.ref (& buf) 5) (cast 46 : u8)) (return 16))
        (unless
          (cancelled?
            (rooted.linux-rooted-read-file-rewind! (&mut reader) cancel-now))
          (return 17))
        (unless
          (rooted.linux-rooted-result-ok?
            (rooted.linux-rooted-read-file-rewind!
              (&mut reader)
              rooted.linux-rooted-never-cancelled))
          (return 18))
        (byte_buf.bytes-set!
          (byte_buf.as-mut-bytes (&mut buf))
          0
          (cast 46 : u8))
        (let
          [next
            (rooted.linux-rooted-read-file-into!
              (&mut reader)
              (byte_buf.as-mut-bytes (&mut buf))
              1
              rooted.linux-rooted-never-cancelled)]
          (unless
            (= (rooted.linux-rooted-read-into-count (& next)) 1)
            (return 19))
          (unless (= (byte_buf.ref (& buf) 0) (cast 97 : u8)) (return 20))
          42)))))

(define (read-chunk-is?
  [result : io.ResultIoRead]
  [expected : (& expected str)]
  [eof : bool]) : bool
  (match result
    [(ErrIoRead _) false]
    [(OkIoRead read)
      (let
        [terminal : bool read.eof]
        [text : String (byte_buf.to-string (io.file-read-bytes read))]
        (and (= terminal eof) (string.eq (& text) expected)))]))

(define (stream-ok? [path : (& path str)]) : bool
  (match (io.file-open path (OpenRead))
    [(ErrIoFile _) false]
    [(OkIoFile handle)
      (let
        [prefix : bool
          (read-chunk-is? (io.file-read-chunk (& handle) 8) "abcde" false)]
        [end : bool (read-chunk-is? (io.file-read-chunk (& handle) 8) "" true)]
        [closed : bool (io.result-unit-ok? (io.file-close handle))]
        (unless prefix (return false))
        (unless end (return false))
        closed)]))

(define (scenario [directory : (& directory str)]) : i64
  (let
    [before : String (fs.path-join directory "before")]
    [after : String (fs.path-join directory "after")]
    (unless
      (= (io.write-file-status (& before) (byte_buf.str-as-bytes "abc")) 0)
      (return 21))
    (unless
      (= (io.append-file-status (& before) (byte_buf.str-as-bytes "de")) 0)
      (return 22))
    (unless (stream-ok? (& before)) (return 30))
    (let
      [status : i64 (read-retained directory)]
      (unless (= status 42) (return status))
      (unless (= (fs.file-size (& after)) 5) (return 23))
      (unless (= (io.read-file-status (& after)) 0) (return 24))
      (unless (= (io.read-file-status (& before)) 2) (return 25))
      (unless (= (fs.remove-file-status (& after)) 0) (return 26))
      (unless (= (fs.remove-file-status (& after)) 2) (return 27))
      42)))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "target" "c131-reader")
    [(ErrIoString _) 28]
    [(OkIoString dir)
      (let
        [result : i64 (scenario (& dir))]
        (unless (= result 42) (return result))
        (unless (= (fs.remove-dir-status (& dir)) 0) (return 29))
        42)]))