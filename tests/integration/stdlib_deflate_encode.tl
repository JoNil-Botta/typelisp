(import stdlib.byte_buf)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.iterator)
(import stdlib.profile)
(import stdlib.test)

(define (buffer [size : i64]) : byte_buf.ByteBuf
  (byte_buf.from-array (__tl_make-array u8 size)))

(define (equals? [left : (& left bytes)] [right : (& right bytes)]) : bool
  (let
    [size : i64 (byte_buf.bytes-length left)]
    (unless (= size (byte_buf.bytes-length right)) (return false))
    (for [index (iterator.range 0 size)]
      (unless
        (= (byte_buf.bytes-ref left index) (byte_buf.bytes-ref right index))
        (return false)))
    true))

(define (hex-nibble [byte : u8]) : i64
  (let
    [n : i64 (cast byte : i64)]
    (-
      n
      (if (< n 58)
        48
        87))))

(define (expect-hex
  [result : deflate.EncodeResult]
  [hex : (& hex str)]
  [consumed : i64]) : unit
  (match result
    [(deflate.EncodeErr _) (test.assert-true false "encode succeeded")]
    [(deflate.EncodeOk payload)
      (let
        [text (byte_buf.str-as-bytes hex)]
        (test.assert-i64-eq payload.consumed consumed "golden accepted bytes")
        (test.assert-i64-eq
          (* 2 payload.bytes.len)
          (byte_buf.bytes-length text)
          "golden length")
        (for [index (iterator.range 0 payload.bytes.len)]
          (test.assert-i64-eq
            (cast (array-ref payload.bytes.slots index) : i64)
            (+
              (* 16 (hex-nibble (byte_buf.bytes-ref text (* 2 index))))
              (hex-nibble (byte_buf.bytes-ref text (+ 1 (* 2 index)))))
            "independent golden byte")))]))

(define (goldens) : unit
  (let
    [stored : deflate.EncodeOptions
      (deflate.EncodeOptions (deflate.Stored) 32768 32768)]
    [fixed : deflate.EncodeOptions
      (deflate.EncodeOptions (deflate.Fixed) 32768 32768)]
    [dynamic : deflate.EncodeOptions
      (deflate.EncodeOptions (deflate.Dynamic) 32768 32768)]
    [limits : deflate.EncodeLimits (deflate.default-encode-limits)]
    [empty (byte_buf.str-as-bytes "")]
    [hello (byte_buf.str-as-bytes "hello")]
    [abc (byte_buf.str-as-bytes "abc")]
    (expect-hex (deflate.encode empty (& stored) (& limits)) "010000ffff" 0)
    (expect-hex (deflate.encode empty (& fixed) (& limits)) "0300" 0)
    (expect-hex
      (deflate.encode empty (& dynamic) (& limits))
      "05c081000000000090ff6b00"
      0)
    (expect-hex
      (deflate.encode hello (& stored) (& limits))
      "010500faff68656c6c6f"
      5)
    (expect-hex (deflate.encode hello (& fixed) (& limits)) "cb48cdc9c90700" 5)
    (expect-hex
      (deflate.encode (byte_buf.str-as-bytes "A") (& dynamic) (& limits))
      "05c08100000000009036ff5308"
      1)
    (expect-hex
      (deflate.encode-with-dictionary abc (& fixed) (& limits) abc)
      "032200"
      3)
    (expect-hex
      (zlib.encode hello (& stored) (& limits))
      "7801010500faff68656c6c6f062c0215"
      5)
    (expect-hex
      (zlib.encode hello (& fixed) (& limits))
      "7801cb48cdc9c90700062c0215"
      5)
    (expect-hex
      (zlib.encode empty (& dynamic) (& limits))
      "780105c081000000000090ff6b0000000001"
      0)
    (expect-hex
      (zlib.encode-with-dictionary abc (& fixed) (& limits) abc)
      "7820024d0127032200024d0127"
      3)))

(define (assert-decoded
  [result : deflate.DeflateDecodeResult]
  [input : (& input bytes)]
  [size : i64]) : unit
  (match result
    [(deflate.DeflateDecodeErr _) (test.assert-true false "raw member decodes")]
    [(deflate.DeflateDecodeOk member)
      (test.assert-i64-eq member.consumed size "entire raw member")
      (test.assert-true
        (equals? (byte_buf.as-bytes (& member.bytes)) input)
        "raw round trip")]))

(define (assert-zlib-decoded
  [result : zlib.ZlibDecodeResult]
  [input : (& input bytes)]
  [size : i64]) : unit
  (match result
    [(zlib.ZlibDecodeErr _) (test.assert-true false "zlib member decodes")]
    [(zlib.ZlibDecodeOk member)
      (test.assert-i64-eq member.consumed size "entire zlib member")
      (test.assert-true
        (equals? (byte_buf.as-bytes (& member.bytes)) input)
        "zlib round trip")]))

;: Insert a split at every input offset and continue with one-byte output.
(define (zlib-splits
  [input : (& input bytes)]
  [dictionary : (& dictionary bytes)]
  [expected : (& expected bytes)]
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]) : unit
  (let
    [size : i64 (byte_buf.bytes-length input)]
    (for [split (iterator.range 0 (+ size 1))]
      (with-arena
        scratch
        (match (zlib.encoder-new-with-dictionary options limits dictionary)
          [(zlib.EncoderNewErr _)
            (test.assert-true false "stream construction")]
          [(zlib.EncoderNewOk state)
            (let
              [output : byte_buf.ByteBuf
                (buffer (byte_buf.bytes-length expected))]
              [at : i64 0]
              [out : i64 0]
              [end : i64 split]
              [finish? : bool false]
              (while true
                (let
                  [available : i64
                    (if (< out output.len)
                      1
                      0)]
                  [step : deflate.EncodeStep
                    (zlib.encoder-step!
                      (&mut state)
                      (byte_buf.bytes-slice-view input at (- end at))
                      (byte_buf.bytes-mut-slice-view
                        (byte_buf.as-mut-bytes (&mut output))
                        out
                        available)
                      finish?)]
                  (set! at (+ at step.consumed))
                  (set! out (+ out step.produced))
                  (match step.status
                    [(deflate.EncodeFailed _)
                      (test.assert-true false "split probe failed")
                      (break)]
                    [(deflate.EncodeNeedInput)
                      (test.assert-false finish? "finish needs no more input")
                      (test.assert-i64-eq at split "exact first chunk")
                      (set! finish? true)
                      (set! end size)]
                    [(deflate.EncodeNeedOutput)
                      (test.assert-true
                        (> available 0)
                        "stream has expected output capacity")]
                    [(deflate.EncodeDone) (break)])))
              (test.assert-i64-eq at size "stream accepted bytes")
              (test.assert-i64-eq out output.len "stream emitted bytes")
              (test.assert-true
                (equals? (byte_buf.as-bytes (& output)) expected)
                "split-invariant member")
              (zlib.encoder-cancel! (&mut state))
              (let
                [again : deflate.EncodeStep
                  (zlib.encoder-step!
                    (&mut state)
                    input
                    (byte_buf.as-mut-bytes (&mut output))
                    true)]
                (test.assert-i64-eq
                  (+ again.consumed again.produced)
                  0
                  "repeated finish is idle")
                (match again.status
                  [(deflate.EncodeDone) unit]
                  [_ (test.assert-true false "done is terminal")])))])))))

(define (dictionary-round-trip [mode : deflate.EncodeMode] [btype : i64]) : unit
  (let
    [options : deflate.EncodeOptions (deflate.EncodeOptions mode 7 256)]
    [limits : deflate.EncodeLimits (deflate.default-encode-limits)]
    [input (byte_buf.str-as-bytes "abc-abc-abc-abc-abc")]
    [dictionary : byte_buf.ByteBuf (buffer 259)]
    (set! (array-ref dictionary.slots 256) (cast 97 : u8))
    (set! (array-ref dictionary.slots 257) (cast 98 : u8))
    (set! (array-ref dictionary.slots 258) (cast 99 : u8))
    (let
      [preset (byte_buf.as-bytes (& dictionary))]
      (match (zlib.encode-with-dictionary input (& options) (& limits) preset)
        [(deflate.EncodeErr _)
          (test.assert-true false "dictionary encode succeeded")]
        [(deflate.EncodeOk encoded)
          (let
            [bytes (byte_buf.as-bytes (& encoded.bytes))]
            [decode-limits : deflate.DeflateLimits (deflate.default-limits)]
            (set! decode-limits.window-bytes 256)
            (test.assert-i64-eq
              (bit-and (shr (cast (byte_buf.bytes-ref bytes 6) : i64) 1) 3)
              btype
              "requested BTYPE")
            (assert-zlib-decoded
              (zlib.decode-with-dictionary bytes (& decode-limits) preset)
              input
              encoded.bytes.len)
            (match (zlib.decode-with-dictionary
              bytes
              (& decode-limits)
              (byte_buf.bytes-slice-view preset 3 256))
              [(zlib.ZlibDecodeErr error)
                (match error.kind
                  [(zlib.DictionaryMismatch) unit]
                  [_ (test.assert-true false "hash includes entire dictionary")])]
              [_ (test.assert-true false "truncated dictionary is rejected")])
            (zlib-splits input preset bytes (& options) (& limits)))]))))

(define (generated [size : i64] [repetitive? : bool]) : byte_buf.ByteBuf
  (let
    [data : byte_buf.ByteBuf (buffer size)]
    [seed : i64 1]
    (for [index (iterator.range 0 size)]
      (set! seed (bit-and (+ (* seed 1664525) 1013904223) 4294967295))
      (set!
        (array-ref data.slots index)
        (cast
          (if repetitive?
            (% index 29)
            (shr seed 24))
          : u8)))
    data))

(define (raw-chunks
  [input : (& input bytes)]
  [expected : (& expected bytes)]
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]
  [input-width : i64]
  [output-width : i64]) : unit
  (match (deflate.encoder-new options limits)
    [(deflate.EncoderNewErr _) (test.assert-true false "raw construction")]
    [(deflate.EncoderNewOk state)
      (let
        [size : i64 (byte_buf.bytes-length input)]
        [out : byte_buf.ByteBuf (buffer (byte_buf.bytes-length expected))]
        [at : i64 0]
        [sent : i64 0]
        [allocated : i64 (profile.alloc-total)]
        (while true
          (let
            [count : i64 (deflate.encode-min (- size at) input-width)]
            [room : i64 (deflate.encode-min (- out.len sent) output-width)]
            [step : deflate.EncodeStep
              (deflate.encoder-step!
                (&mut state)
                (byte_buf.bytes-slice-view input at count)
                (byte_buf.bytes-mut-slice-view
                  (byte_buf.as-mut-bytes (&mut out))
                  sent
                  room)
                (= at size))]
            (set! at (+ at step.consumed))
            (set! sent (+ sent step.produced))
            (match step.status
              [(deflate.EncodeFailed _)
                (test.assert-true false "raw stream failed")
                (break)]
              [(deflate.EncodeNeedInput)
                (test.assert-i64-eq step.consumed count "raw input progress")]
              [(deflate.EncodeNeedOutput)
                (test.assert-true (> room 0) "raw output progress")]
              [(deflate.EncodeDone) (break)])))
        (test.assert-i64-eq
          (profile.alloc-total)
          allocated
          "raw steps allocate no workspace")
        (test.assert-i64-eq at size "raw accepted full input")
        (test.assert-i64-eq sent out.len "raw exact output")
        (test.assert-true
          (equals? (byte_buf.as-bytes (& out)) expected)
          "raw split-invariant bytes"))]))

(define (large-raw
  [input : (& input bytes)]
  [mode : deflate.EncodeMode]
  [btype : i64]
  [compressible? : bool]) : unit
  (let
    [options : deflate.EncodeOptions (deflate.EncodeOptions mode 32768 32768)]
    [limits : deflate.EncodeLimits (deflate.default-encode-limits)]
    (match (deflate.encode input (& options) (& limits))
      [(deflate.EncodeErr _) (test.assert-true false "large encode succeeds")]
      [(deflate.EncodeOk result)
        (let
          [bytes (byte_buf.as-bytes (& result.bytes))]
          (test.assert-i64-eq
            (bit-and (shr (cast (byte_buf.bytes-ref bytes 0) : i64) 1) 3)
            btype
            "raw block type")
          (test.assert-i64-eq
            result.consumed
            (byte_buf.bytes-length input)
            "large input fully consumed")
          (when
            (and compressible? (> btype 0))
            (test.assert-true
              (< (* 10 result.bytes.len) (byte_buf.bytes-length input))
              "meaningful compression"))
          (assert-decoded
            (deflate.decode bytes (& (deflate.default-limits)))
            input
            result.bytes.len)
          (raw-chunks input bytes (& options) (& limits) 1 11)
          (raw-chunks input bytes (& options) (& limits) 837 1))])))

(define (history-edge) : unit
  (let
    [data : byte_buf.ByteBuf (buffer 33026)]
    [prefix : byte_buf.ByteBuf (generated 258 false)]
    [options : deflate.EncodeOptions
      (deflate.EncodeOptions (deflate.Fixed) 32768 32768)]
    [limits : deflate.EncodeLimits (deflate.default-encode-limits)]
    (for [index (iterator.range 0 258)]
      (let
        [byte : u8 (array-ref prefix.slots index)]
        (set! (array-ref data.slots index) byte)
        (set! (array-ref data.slots (+ 32768 index)) byte)))
    (let
      [input (byte_buf.as-bytes (& data))]
      (match (deflate.encode input (& options) (& limits))
        [(deflate.EncodeErr _)
          (test.assert-true false "maximum-distance encode")]
        [(deflate.EncodeOk full)
          (set! options.window-bytes 32767)
          (match (deflate.encode input (& options) (& limits))
            [(deflate.EncodeErr _)
              (test.assert-true false "shorter-window encode")]
            [(deflate.EncodeOk short)
              (test.assert-true
                (> (- short.bytes.len full.bytes.len) 200)
                "cross-block match reaches distance 32768")])
          (assert-decoded
            (deflate.decode
              (byte_buf.as-bytes (& full.bytes))
              (& (deflate.default-limits)))
            input
            full.bytes.len)]))))

(define (assert-failure
  [result : deflate.EncodeResult]
  [kind : deflate.EncodeErrorKind]
  [input : i64]
  [output : i64]) : unit
  (match result
    [(deflate.EncodeOk _) (test.assert-true false "encode fails")]
    [(deflate.EncodeErr error)
      (test.assert-i64-eq
        (encode-error-number (& error.kind))
        (encode-error-number (& kind))
        "error kind")
      (test.assert-i64-eq error.input input "error input offset")
      (test.assert-i64-eq error.output output "error output offset")]))

(define (encode-error-number [kind : (& kind deflate.EncodeErrorKind)]) : i64
  (match kind
    [(deflate.InvalidEncodeOptions) 0]
    [(deflate.EncodeInputLimit) 1]
    [(deflate.EncodeOutputLimit) 2]
    [(deflate.EncodeWorkLimit) 3]
    [(deflate.EncodeMemoryLimit) 4]
    [(deflate.EncodeCancelled) 5]))

(define (resource-limits) : unit
  (let
    [input (byte_buf.str-as-bytes "abc")]
    [options : deflate.EncodeOptions
      (deflate.EncodeOptions (deflate.Stored) 4 256)]
    [limits : deflate.EncodeLimits (deflate.EncodeLimits 3 8 35 4109)]
    (expect-hex
      (deflate.encode input (& options) (& limits))
      "010300fcff616263"
      3)
    (set! limits.max-input 2)
    (assert-failure
      (deflate.encode input (& options) (& limits))
      (deflate.EncodeInputLimit)
      2
      0)
    (set! limits.max-input 3)
    (set! limits.max-output 7)
    (assert-failure
      (deflate.encode input (& options) (& limits))
      (deflate.EncodeOutputLimit)
      3
      7)
    (set! limits.max-output 8)
    (set! limits.max-work 34)
    (assert-failure
      (deflate.encode input (& options) (& limits))
      (deflate.EncodeWorkLimit)
      3
      7)
    (set! limits.max-work 12)
    (assert-failure
      (deflate.encode input (& options) (& limits))
      (deflate.EncodeWorkLimit)
      0
      0)
    (set! limits.max-work 35)
    (set! limits.max-memory 4108)
    (assert-failure
      (deflate.encode input (& options) (& limits))
      (deflate.EncodeMemoryLimit)
      0
      0)
    (set! limits.max-memory 9223372036854775807)
    (set! limits.max-work 9223372036854775807)
    (set! limits.max-output 9223372036854775807)
    (set! limits.max-input 9223372036854775807)
    (expect-hex
      (deflate.encode input (& options) (& limits))
      "010300fcff616263"
      3)
    (set! options.block-bytes 9223372036854775807)
    (assert-failure
      (deflate.encode input (& options) (& limits))
      (deflate.InvalidEncodeOptions)
      0
      0)
    (set! options.block-bytes 4)
    (set! options.window-bytes 257)
    (assert-failure
      (zlib.encode input (& options) (& limits))
      (deflate.InvalidEncodeOptions)
      0
      0)
    (set! options.window-bytes 256)
    (set! limits.max-output -1)
    (assert-failure
      (deflate.encode input (& options) (& limits))
      (deflate.InvalidEncodeOptions)
      0
      0)
    (set! limits.max-output 13)
    (assert-failure
      (zlib.encode input (& options) (& limits))
      (deflate.EncodeOutputLimit)
      3
      13)
    (set! limits.max-output 14)
    (set! limits.max-work 51)
    (assert-failure
      (zlib.encode input (& options) (& limits))
      (deflate.EncodeWorkLimit)
      3
      13)
    (set! limits.max-work 52)
    (expect-hex
      (zlib.encode input (& options) (& limits))
      "081d010300fcff616263024d0127"
      3)))

(define (assert-sticky
  [step : deflate.EncodeStep]
  [kind : deflate.EncodeErrorKind]
  [input : i64]
  [output : i64]) : unit
  (test.assert-i64-eq (+ step.consumed step.produced) 0 "terminal step is idle")
  (match step.status
    [(deflate.EncodeFailed error)
      (test.assert-i64-eq
        (encode-error-number (& error.kind))
        (encode-error-number (& kind))
        "sticky error kind")
      (test.assert-i64-eq error.input input "sticky input offset")
      (test.assert-i64-eq error.output output "sticky output offset")]
    [_ (test.assert-true false "terminal step repeats error")]))

(define (cancellation) : unit
  (let
    [input (byte_buf.str-as-bytes "abc")]
    [empty (byte_buf.bytes-slice-view input 0 0)]
    [options : deflate.EncodeOptions
      (deflate.EncodeOptions (deflate.Stored) 4 256)]
    [limits : deflate.EncodeLimits (deflate.default-encode-limits)]
    [out : byte_buf.ByteBuf (buffer 10)]
    (match (deflate.encoder-new (& options) (& limits))
      [(deflate.EncoderNewErr _) (test.assert-true false "cancel setup")]
      [(deflate.EncoderNewOk state)
        (let
          [step : deflate.EncodeStep
            (deflate.encoder-step!
              (&mut state)
              input
              (byte_buf.bytes-mut-slice-view
                (byte_buf.as-mut-bytes (&mut out))
                0
                0)
              true)]
          (test.assert-i64-eq
            step.consumed
            3
            "zero output accepts the pending block")
          (match step.status
            [(deflate.EncodeNeedOutput) unit]
            [_ (test.assert-true false "pending raw bytes")]))
        (deflate.encoder-cancel! (&mut state))
        (deflate.encoder-cancel! (&mut state))
        (assert-sticky
          (deflate.encoder-step!
            (&mut state)
            empty
            (byte_buf.as-mut-bytes (&mut out))
            true)
          (deflate.EncodeCancelled)
          3
          0)])
    (match (zlib.encoder-new (& options) (& limits))
      [(zlib.EncoderNewErr _) (test.assert-true false "trailer cancel setup")]
      [(zlib.EncoderNewOk state)
        (let
          [step : deflate.EncodeStep
            (zlib.encoder-step!
              (&mut state)
              input
              (byte_buf.as-mut-bytes (&mut out))
              true)]
          (test.assert-i64-eq
            step.produced
            10
            "header and raw block fit before trailer")
          (match step.status
            [(deflate.EncodeNeedOutput) unit]
            [_ (test.assert-true false "trailer backpressure")]))
        (zlib.encoder-cancel! (&mut state))
        (assert-sticky
          (zlib.encoder-step!
            (&mut state)
            empty
            (byte_buf.as-mut-bytes (&mut out))
            true)
          (deflate.EncodeCancelled)
          3
          10)])
    (set! limits.max-output 0)
    (match (deflate.encoder-new (& options) (& limits))
      [(deflate.EncoderNewErr _) (test.assert-true false "output limit setup")]
      [(deflate.EncoderNewOk state)
        (let
          [step : deflate.EncodeStep
            (deflate.encoder-step!
              (&mut state)
              input
              (byte_buf.as-mut-bytes (&mut out))
              true)]
          (test.assert-i64-eq
            step.consumed
            3
            "initial error reports partial progress"))
        (deflate.encoder-cancel! (&mut state))
        (assert-sticky
          (deflate.encoder-step!
            (&mut state)
            empty
            (byte_buf.as-mut-bytes (&mut out))
            true)
          (deflate.EncodeOutputLimit)
          3
          0)])))

(define (skewed-alphabet) : unit
  (let
    [data : byte_buf.ByteBuf (buffer 28656)]
    [first : i64 1]
    [second : i64 1]
    [at : i64 0]
    [options : deflate.EncodeOptions
      (deflate.EncodeOptions (deflate.Dynamic) 32768 0)]
    (for [symbol (iterator.range 0 21)]
      (for [index (iterator.range at (+ at first))]
        (set! (array-ref data.slots index) (cast symbol : u8)))
      (set! at (+ at first))
      (let
        [next : i64 (+ first second)]
        (set! first second)
        (set! second next)))
    (test.assert-i64-eq at data.len "Fibonacci frequencies fill the input")
    (let
      [input (byte_buf.as-bytes (& data))]
      (match (deflate.encode
        input
        (& options)
        (& (deflate.default-encode-limits)))
        [(deflate.EncodeErr _)
          (test.assert-true false "length-limited tree encode")]
        [(deflate.EncodeOk encoded)
          (assert-decoded
            (deflate.decode
              (byte_buf.as-bytes (& encoded.bytes))
              (& (deflate.default-limits)))
            input
            encoded.bytes.len)]))))

(define (main) : i64
  (goldens)
  (resource-limits)
  (cancellation)
  (skewed-alphabet)
  (dictionary-round-trip (deflate.Stored) 0)
  (dictionary-round-trip (deflate.Fixed) 1)
  (dictionary-round-trip (deflate.Dynamic) 2)
  (history-edge)
  (with-arena
    generated-input
    (let
      [noise : byte_buf.ByteBuf (generated 98317 false)]
      [repeated : byte_buf.ByteBuf (generated 65536 true)]
      (large-raw (byte_buf.as-bytes (& noise)) (deflate.Stored) 0 false)
      (large-raw (byte_buf.as-bytes (& noise)) (deflate.Fixed) 1 false)
      (large-raw (byte_buf.as-bytes (& noise)) (deflate.Dynamic) 2 false)
      (large-raw (byte_buf.as-bytes (& repeated)) (deflate.Fixed) 1 true)
      (large-raw (byte_buf.as-bytes (& repeated)) (deflate.Dynamic) 2 true)))
  42)