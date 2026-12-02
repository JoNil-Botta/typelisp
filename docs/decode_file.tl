;; Decode a single zlib member to a new staging file. See decode-adapters.md.
(import stdlib.byte_buf)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)

(define (read-chunk! [file : io.FileHandle] [out : (&mut out bytes)]) : zlib.DecodeRead
  (let
    [count : i64
      (with-arena
        scratch
        (match (io.file-read-chunk file (byte_buf.bytes-mut-length out))
          [(io.OkIoRead read)
            (if read.eof
              -1
              (let
                [buf read.bytes]
                [length (byte_buf.len (& buf))]
                (for [i (iterator.range 0 length)]
                  (byte_buf.bytes-set! out i (byte_buf.ref buf i)))
                length))]
          [(io.ErrIoRead _) -2]))]
    (cond
      [(= count -1) zlib.ReadEof]
      [(= count -2) (zlib.ReadError 1)]
      [else (zlib.ReadProgress count)])))

(define (empty-input) : zlib.DecodeInput
  (zlib.DecodeInput (zlib.DecodeRange 0 0) false))

(define (transform!
  [src : io.FileHandle]
  [dst : io.FileHandle]
  [decoder : (&mut decoder zlib.Decoder)]
  [stage : (&mut stage bytes)]
  [out : (&mut out bytes)]) : bool
  (let
    [cursor (empty-input)]
    [unused ""]
    [reader
      (lambda ([_unused : (& unused bytes)] [chunk : (&mut chunk bytes)]) : zlib.DecodeRead
        (read-chunk! src chunk))]
    (while true
      (let
        [step
          (zlib.decode-pull!
            (zlib.ZlibMember decoder)
            stage
            (&mut cursor)
            out
            (byte_buf.str-as-bytes (& unused))
            reader
            false)]
        (match (& step.status)
          [(ZlibFailed _) (return false)]
          [(ReaderFailed _) (return false)]
          [(InvalidReadCount _) (return false)]
          [_ unit])
        (when
          (> step.produced 0)
          (match (io.file-write
            dst
            (byte_buf.bytes-slice-view out 0 step.produced))
            [(io.OkIoUnit) unit]
            [(io.ErrIoUnit _) (return false)]))
        (match step.status
          [(MemberDone) (return true)]
          [(Advanced) unit]
          [(OutputNeeded) unit]
          [(SourceEof) unit]
          [_ (return false)])))
    false))

(define (chunk-buffer) : byte_buf.ByteBuf
  (byte_buf.from-array (__tl_make-array u8 8192)))

(define (decode-file [src : io.FileHandle] [dst : io.FileHandle]) : bool
  (with-arena
    job
    (let
      [limits (deflate.default-limits)]
      [policy : zlib.ZlibDictionaryPolicy zlib.ForbidDictionary]
      (match (zlib.decoder-new (& limits) (& policy))
        [(zlib.ZlibNewOk decoder)
          (let
            [input (chunk-buffer)]
            [output (chunk-buffer)]
            (transform!
              src
              dst
              (&mut decoder)
              (byte_buf.as-mut-bytes (&mut input))
              (byte_buf.as-mut-bytes (&mut output))))]
        [(zlib.ZlibNewErr _) false]))))

(define (closed? [file : io.FileHandle]) : bool
  (match (io.file-close file)
    [(io.OkIoUnit) true]
    [(io.ErrIoUnit _) false]))

(define (with-staging-file
  [source : (& source str)]
  [staging-path : (& staging-path str)]
  [transform-file : (-> io.FileHandle io.FileHandle bool)]) : i64
  (match (io.file-open (& source) io.OpenRead)
    [(io.ErrIoFile _) 2]
    [(io.OkIoFile src)
      (match (io.file-open (& staging-path) io.OpenWriteCreateNew)
        [(io.ErrIoFile _)
          (closed? src)
          2]
        [(io.OkIoFile dst)
          (let
            [valid (transform-file src dst)]
            [src-closed (closed? src)]
            [dst-closed (closed? dst)]
            (if (and valid src-closed dst-closed)
              0
              (if (= (fs.remove-file-status (& staging-path)) 0)
                3
                4)))])]))

(define (main) : i64
  (unless (= (io.arg-count) 3) (return 2))
  (let
    [source (io.arg 1)]
    [staging-path (io.arg 2)]
    (with-staging-file (& source) (& staging-path) decode-file)))