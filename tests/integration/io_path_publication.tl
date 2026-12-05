(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.string)

(define (scenario [src : (& src str)] [dst : (& dst str)]) : i64
  (let
    [first (io.try-append-file src (byte_buf.str-as-bytes "abc"))]
    (unless (io.result-unit-ok? first) (return 1))
    (unless
      (io.result-unit-ok? (io.try-append-file src (byte_buf.str-as-bytes "de")))
      (return 2))
    (match (io.try-append-file "" (byte_buf.str-as-bytes "unused"))
      [(ErrIoUnit (IoInvalidPath path))
        (unless (= (string-length (& path)) 0) (return 3))]
      [_ (return 4)])
    (let
      [original
        (match (fs.file-identity src)
          [(OkFsFileIdentity identity) identity]
          [(ErrFsFileIdentity _) (return 5)])]
      (unless (io.result-unit-ok? (fs.try-rename src dst)) (return 6))
      (match (fs.file-identity dst)
        [(OkFsFileIdentity moved)
          (unless (= moved.device original.device) (return 7))
          (unless (= moved.file original.file) (return 8))]
        [(ErrFsFileIdentity _) (return 9)])
      (let
        [missing
          (match (fs.file-identity src)
            [(ErrFsFileIdentity (IoNotFound _)) true]
            [_ false])]
        (unless missing (return 10)))
      (match (io.try-read-file dst)
        [(OkIoBytes data)
          (unless (string.eq (byte_buf.to-string data) "abcde") (return 11))]
        [(ErrIoBytes _) (return 12)])
      (let
        [missing-source
          (match (fs.try-rename src dst)
            [(ErrIoUnit (IoNotFound _)) true]
            [_ false])]
        (unless missing-source (return 13)))
      42)))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "target" "io-publication")
    [(ErrIoString _) 14]
    [(OkIoString root)
      (let
        [src (fs.path-join (& root) "stage")]
        [dst (fs.path-join (& root) "published")]
        [result (scenario (& src) (& dst))]
        [clean-src (fs.try-remove-file-if-exists (& src))]
        [clean-dst (fs.try-remove-file-if-exists (& dst))]
        [clean-dir (fs.try-remove-dir (& root))]
        (unless (io.result-unit-ok? clean-src) (return 15))
        (unless (io.result-unit-ok? clean-dst) (return 16))
        (unless (io.result-unit-ok? clean-dir) (return 17))
        result)]))