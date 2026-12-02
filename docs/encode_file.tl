;; Encode one bounded zlib member to a private staging file. See encode-adapters.md.
(import decode_file as files)
(import stdlib.byte_buf)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.io)

(define (transform!
  [src : io.FileHandle]
  [dst : io.FileHandle]
  [state : (&mut state zlib.Encoder)]
  [stage : (&mut stage bytes)]
  [out : (&mut out bytes)]) : bool
  (let
    [cursor (zlib.DecodeInput (zlib.DecodeRange 0 0) false)]
    [reader
      (lambda ([_unused : (& unused bytes)] [chunk : (&mut chunk bytes)]) : zlib.DecodeRead
        (files.read-chunk! src chunk))]
    (while true
      (let
        [step
          (zlib.encode-pull!
            (zlib.ZlibEncodeMember state)
            stage
            (&mut cursor)
            out
            (byte_buf.str-as-bytes "")
            reader
            false)]
        (match (& step.status)
          [(EncodeAdvanced) unit]
          [(EncodeOutputNeeded) unit]
          [(EncodeSourceEof) unit]
          [(EncodeMemberDone) unit]
          [_ (return false)])
        (when
          (> step.produced 0)
          (match (io.file-write
            dst
            (byte_buf.bytes-slice-view out 0 step.produced))
            [(io.OkIoUnit) unit]
            [(io.ErrIoUnit _) (return false)]))
        (match step.status
          [(EncodeMemberDone) (return true)]
          [_ unit])))
    false))

(define (encode-file [src : io.FileHandle] [dst : io.FileHandle]) : bool
  (with-arena
    job
    (let
      [options (deflate.default-encode-options)]
      [limits (deflate.default-encode-limits)]
      (match (zlib.encoder-new (& options) (& limits))
        [(EncoderNewOk state)
          (let
            [input (files.chunk-buffer)]
            [output (files.chunk-buffer)]
            (transform!
              src
              dst
              (&mut state)
              (byte_buf.as-mut-bytes (&mut input))
              (byte_buf.as-mut-bytes (&mut output))))]
        [(EncoderNewErr _) false]))))

(define (main) : i64
  (unless (= (io.arg-count) 3) (return 2))
  (let
    [source (io.arg 1)]
    [staging-path (io.arg 2)]
    (files.with-staging-file (& source) (& staging-path) encode-file)))