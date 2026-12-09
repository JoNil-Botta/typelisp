(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.test)

(define (expect-file [result : io.ResultIoFile]) : io.FileHandle
  (match result
    [(OkIoFile handle) handle]
    [(ErrIoFile error) (io.panic (io.error-message error))]))

(define (expect-ok [result : io.ResultIoUnit]) : unit
  (match result
    [(OkIoUnit) unit]
    [(ErrIoUnit error) (io.panic (io.error-message error))]))

(define (expect-system-error
  [result : io.ResultIoUnit]
  [code : i64]
  [label : String]) : unit
  (match result
    [(ErrIoUnit (IoSystemCode actual _)) (test.assert-i64-eq actual code label)]
    [(ErrIoUnit error) (io.panic (io.error-message error))]
    [(OkIoUnit) (io.panic label)]))

(define (expect-missing [path : (& str)]) : unit
  (match (io.file-open path OpenRead)
    [(ErrIoFile (IoNotFound _)) unit]
    [(ErrIoFile error) (io.panic (io.error-message error))]
    [(OkIoFile handle)
      (expect-ok (io.file-close handle))
      (io.panic "missing file opened")]))

(define (check-open-errors [root : (& str)] [path : (& str)]) : unit
  (let
    [missing-parent : String (fs.path-join root "absent/child")]
    (expect-missing (& missing-parent))
    (match (io.file-open path OpenWriteCreateNew)
      [(ErrIoFile (IoSystemCode code _))
        (test.assert-i64-eq code 17 "exclusive open collision")]
      [(ErrIoFile error) (io.panic (io.error-message error))]
      [(OkIoFile handle)
        (expect-ok (io.file-close handle))
        (io.panic "exclusive open replaced existing file")])
    (match (io.file-open root OpenRead)
      [(ErrIoFile (IoPermissionDenied _)) unit]
      [(ErrIoFile error) (io.panic (io.error-message error))]
      [(OkIoFile handle)
        (expect-ok (io.file-close handle))
        (io.panic "directory opened as a file")])))

(define (main) : i64
  (test.assert-i64-eq
    (io.io-windows-open-descriptor (cast 0x80000004 : i32))
    0x80000004
    "opening preserves high-bit handle bits in a non-negative descriptor")
  (test.assert-i64-eq
    (io.io-windows-open-descriptor (cast -1 : i32))
    -1
    "opening preserves the invalid handle sentinel")
  (let
    [root : String
      (match (fs.try-create-temp-dir-in "." "windows-file-errors")
        [(OkIoString path) path]
        [(ErrIoString error) (io.panic (io.error-message error))])]
    [path : String (fs.path-join (& root) "file")]
    [missing : String (fs.path-join (& root) "absent")]
    [data : String "seed"]
    [writer : io.FileHandle
      (expect-file (io.file-open (& path) OpenWriteCreateNew))]
    (expect-ok (io.file-write (& writer) (byte_buf.str-as-bytes (& data))))
    (expect-ok (io.file-flush (& writer)))
    (let
      [reader : io.FileHandle (expect-file (io.file-open (& path) OpenRead))]
      (check-open-errors (& root) (& path))
      (expect-missing (& missing))
      (expect-system-error
        (unsafe
          (io.file-seek (& reader) -1))
        131
        "negative seek")
      (expect-ok (io.file-close reader))
      (expect-ok (io.file-close writer)))
    (expect-ok (fs.try-remove-file (& path)))
    (expect-ok (fs.try-remove-dir (& root)))
    42))