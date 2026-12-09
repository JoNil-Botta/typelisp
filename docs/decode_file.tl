;; Decode a single zlib member to a new staging file. See decode-adapters.md.
(import stdlib.byte_buf)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)

(define (read-chunk! [file : (& file io.FileHandle)] [out : (&mut out bytes)]) : zlib.DecodeRead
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

(define (copy-pending!
  [pending : (& pending bytes)]
  [chunk : (&mut chunk bytes)]) : zlib.DecodeRead
  (let
    [available (byte_buf.bytes-length pending)]
    [room (byte_buf.bytes-mut-length chunk)]
    [count
      (if (< available room)
        available
        room)]
    (if (= count 0)
      zlib.ReadEof
      (begin
        (for [i (iterator.range 0 count)]
          (byte_buf.bytes-set! chunk i (byte_buf.bytes-ref pending i)))
        (zlib.ReadProgress count)))))

(define (empty-input) : zlib.DecodeInput
  (zlib.DecodeInput (zlib.DecodeRange 0 0) false))

;: Refill `pending` from the file once the reader has taken every fetched byte.
(define (refill!
  [src : (& src io.FileHandle)]
  [pending : (&mut pending byte_buf.ByteBuf)]
  [cursor : (&mut cursor zlib.DecodeInput)]) : bool
  (when (< cursor.range.start cursor.range.end) (return true))
  (match (read-chunk! src (byte_buf.as-mut-bytes pending))
    [(ReadProgress count)
      (set! cursor.range (zlib.DecodeRange 0 count))
      true]
    [(ReadEof)
      (set! cursor.range (zlib.DecodeRange 0 0))
      (set! cursor.eof true)
      true]
    [_ false]))

(define (unread
  [pending : (& pending byte_buf.ByteBuf)]
  [cursor : (& cursor zlib.DecodeInput)]) : (& pending bytes)
  (byte_buf.bytes-slice-view
    (byte_buf.as-bytes pending)
    cursor.range.start
    (- cursor.range.end cursor.range.start)))

(define (transform!
  [src : (& src io.FileHandle)]
  [dst : (& dst io.FileHandle)]
  [decoder : (&mut decoder zlib.Decoder)]
  [stage : (&mut stage bytes)]
  [out : (&mut out bytes)]
  [pending : (&mut pending byte_buf.ByteBuf)]) : bool
  (let
    [cursor (empty-input)]
    [fetch (empty-input)]
    (while true
      (unless (refill! src pending (&mut fetch)) (return false))
      (let
        [step
          (zlib.decode-pull!
            (zlib.ZlibMember decoder)
            stage
            (&mut cursor)
            out
            (unread pending (& fetch))
            copy-pending!
            false)]
        (set! fetch.range.start (+ fetch.range.start step.transferred))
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

(define (decode-file
  [src : (& src io.FileHandle)]
  [dst : (& dst io.FileHandle)]) : bool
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
            [pending (chunk-buffer)]
            (transform!
              src
              dst
              (&mut decoder)
              (byte_buf.as-mut-bytes (&mut input))
              (byte_buf.as-mut-bytes (&mut output))
              (&mut pending)))]
        [(zlib.ZlibNewErr _) false]))))

(define (closed? [file : io.FileHandle]) : bool
  (match (io.file-close file)
    [(io.OkIoUnit) true]
    [(io.ErrIoUnit _) false]))

(define (with-staging-file
  [source : (& source str)]
  [staging-path : (& staging-path str)]
  [transform-file : (-> (& io.FileHandle) (& io.FileHandle) bool)]) : i64
  (match (io.file-open (& source) io.OpenRead)
    [(io.ErrIoFile _) 2]
    [(io.OkIoFile src)
      (match (io.file-open (& staging-path) io.OpenWriteCreateNew)
        [(io.ErrIoFile _)
          (closed? src)
          2]
        [(io.OkIoFile dst)
          (let
            [valid (transform-file (& src) (& dst))]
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