; Encode one file for offline interoperability checks and performance measurements.
(import stdlib.byte_buf)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.io)

(define (decimal [text : (& text str)]) : i64
  (let
    [bytes (byte_buf.str-as-bytes text)]
    [value : i64 0]
    [index : i64 0]
    (while (< index (byte_buf.bytes-length bytes))
      (let
        [digit : i64 (- (cast (byte_buf.bytes-ref bytes index) : i64) 48)]
        (when (or (< digit 0) (> digit 9) (> value 32768)) (return -1))
        (set! value (+ (* 10 value) digit))
        (set! index (+ index 1))))
    value))

(define (main) : i64
  (unless (or (= (io.arg-count) 6) (= (io.arg-count) 7)) (return 2))
  (let
    [format : i64 (decimal (& (io.arg 1)))]
    [mode : i64 (decimal (& (io.arg 2)))]
    [block : i64 (decimal (& (io.arg 3)))]
    [window : i64 (decimal (& (io.arg 4)))]
    [input : byte_buf.ByteBuf (io.read-file (io.arg 5))]
    [limits : deflate.EncodeLimits (deflate.default-encode-limits)]
    [options : deflate.EncodeOptions
      (deflate.EncodeOptions
        (cond
          [(= mode 0) (deflate.Stored)]
          [(= mode 1) (deflate.Fixed)]
          [else (deflate.Dynamic)])
        block
        window)]
    (unless
      (and (>= format 0) (<= format 1) (>= mode 0) (<= mode 2))
      (return 2))
    (let
      [bytes (byte_buf.as-bytes (& input))]
      [result : deflate.EncodeResult
        (if (= (io.arg-count) 7)
          (let
            [dictionary : byte_buf.ByteBuf (io.read-file (io.arg 6))]
            [preset (byte_buf.as-bytes (& dictionary))]
            (if (= format 0)
              (deflate.encode-with-dictionary
                bytes
                (& options)
                (& limits)
                preset)
              (zlib.encode-with-dictionary bytes (& options) (& limits) preset)))
          (if (= format 0)
            (deflate.encode bytes (& options) (& limits))
            (zlib.encode bytes (& options) (& limits))))]
      (match result
        [(deflate.EncodeErr _) 1]
        [(deflate.EncodeOk encoded)
          (io.stdout-write (byte_buf.as-bytes (& encoded.bytes)))
          0]))))