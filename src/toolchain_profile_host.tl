;# Host helpers shared by the toolchain discovery routes (#7510, #7513):
;# string vectors as arrays, file-kind checks, create-new writes and the
;# canonical quoting of rendered requests.
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (to-array [values : (& svec.Vec)]) : (__tl_dyn-array String)
  (let
    [n : i64 (svec.len values)]
    [out : (__tl_dyn-array String) (__tl_make-array String n)]
    (for [i (iterator.range 0 n)]
      (set! (array-ref out i) (svec.get values i "")))
    out))

(define (regular-file? [path : (& str)]) : bool
  (match (fs.try-file-metadata path)
    [(OkFsMetadata metadata)
      (fs.file-kind-regular? (fs.metadata-kind metadata))]
    [(ErrFsMetadata _) false]))

(define (directory? [path : (& str)]) : bool
  (match (fs.try-file-metadata path)
    [(OkFsMetadata metadata)
      (fs.file-kind-directory? (fs.metadata-kind metadata))]
    [(ErrFsMetadata _) false]))

;: Write `text` with a create-new open, which fails on any existing path, a
;: symlink included, instead of following or truncating it.
(define (write-new [path : (& str)] [text : (& str)]) : bool
  (match (io.file-open path (OpenWriteCreateNew))
    [(ErrIoFile _) false]
    [(OkIoFile handle)
      (let
        [written : bool
          (match (io.file-write (& handle) (byte_buf.str-as-bytes text))
            [(OkIoUnit) true]
            [(ErrIoUnit _) false])]
        (match (io.file-close handle)
          [(OkIoUnit) written]
          [(ErrIoUnit _) false]))]))

;: `text` in double quotes with `"` and `\` escaped.
(define (quoted [text : (& str)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (text_buf.append! out "\"")
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c : char (string.string-ref text i)]
        (when
          (or (string.char-eq c '"') (string.char-eq c '\\'))
          (text_buf.append! out "\\"))
        (text_buf.append-char! out c)))
    (text_buf.append! out "\"")
    (text_buf.render out)))