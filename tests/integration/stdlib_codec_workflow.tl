(import stdlib.byte_buf)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.profile)
(import stdlib.test)
(import stdlib_decode_adapters as streams)
(import stdlib_deflate_encode as fixtures)

;; Each driver uses either member from the same API. The raw constructor does
;; not write a zlib header or charge its framing work.
(defstruct Encoders
  (raw deflate.Encoder)
  (framed zlib.Encoder))

(define (new-encoders
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]
  [preset? : bool]
  [dictionary : (& dictionary bytes)]) : Encoders
  (match (deflate.encoder-new-with-dictionary options limits dictionary)
    [(deflate.EncoderNewOk raw)
      (let
        [result
          (if preset?
            (zlib.encoder-new-with-dictionary options limits dictionary)
            (zlib.encoder-new options limits))]
        (match result
          [(zlib.EncoderNewOk framed) (Encoders raw framed)]
          [_ (io.panic "cannot construct zlib encoder")]))]
    [_ (io.panic "cannot construct raw encoder")]))

(define (encoder [state : (&mut state Encoders)] [framed? : bool]) : (zlib.EncodeMember
    state)
  (if framed?
    (zlib.ZlibEncodeMember (&mut state.framed))
    (zlib.RawEncodeMember (&mut state.raw))))

(define (drive-encode!
  [state : (&mut state Encoders)]
  [framed? : bool]
  [pull? : bool]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [quantum : i64]) : i64
  (let
    [stage (fixtures.buffer 73)]
    [staging (byte_buf.as-mut-bytes (&mut stage))]
    [pending (zlib.DecodeRange 0 0)]
    [source (streams.new-input)]
    [totals (streams.Totals 0 0 0 0 0 0)]
    [size (byte_buf.bytes-length input)]
    [space (byte_buf.bytes-mut-length output)]
    [allocated (profile.alloc-total)]
    (while (< totals.calls (+ 16 (* 4 (+ size space))))
      (set! totals.calls (+ totals.calls 1))
      (let
        [blocked
          (=
            (% totals.calls 2)
            (if pull?
              1
              0))]
        [step
          (if pull?
            (zlib.encode-pull!
              (encoder state framed?)
              staging
              (&mut source)
              (byte_buf.bytes-mut-slice-view
                output
                totals.produced
                (streams.min-count 11 (- space totals.produced)))
              (byte_buf.bytes-slice-view
                input
                totals.transferred
                (streams.min-count quantum (- size totals.transferred)))
              (if blocked
                streams.read-blocked
                streams.read-short)
              false)
            (let
              [left (- size totals.consumed)]
              [offer (streams.min-count quantum left)]
              (zlib.encode-push!
                (encoder state framed?)
                (byte_buf.bytes-slice-view input totals.consumed offer)
                (= left offer)
                staging
                (&mut pending)
                (byte_buf.bytes-mut-slice-view
                  output
                  totals.transferred
                  (streams.min-count 7 (- space totals.transferred)))
                (if blocked
                  streams.write-blocked
                  streams.write-short)
                false)))]
        (set! totals.consumed (+ totals.consumed step.consumed))
        (set! totals.produced (+ totals.produced step.produced))
        (set! totals.transferred (+ totals.transferred step.transferred))
        (match step.status
          [(EncodeAdvanced)
            (test.assert-true
              (> (+ step.consumed (+ step.produced step.transferred)) 0)
              "encode adapter advanced")]
          [(EncodeInputNeeded)
            (test.assert-true
              (and (not pull?) (> step.consumed 0))
              "push needs input")]
          [(EncodeOutputNeeded)
            (test.assert-true
              (and pull? (> step.produced 0))
              "pull output is full")]
          [(EncodeSourceEof)
            (test.assert-true pull? "pull observes EOF")
            (set! totals.eof (+ totals.eof 1))]
          [(EncodeReaderBlocked)
            (test.assert-true pull? "read checkpoint")
            (set! totals.blocked (+ totals.blocked 1))]
          [(EncodeWriterBlocked)
            (test.assert-true (not pull?) "write checkpoint")
            (test.assert-i64-eq
              (+ step.consumed step.produced)
              0
              "writer pauses encoder")
            (set! totals.blocked (+ totals.blocked 1))]
          [(EncodeMemberDone)
            (test.assert-true (> totals.blocked 0) "backpressure exercised")
            (test.assert-i64-eq totals.consumed size "exact source consumption")
            (if pull?
              (begin
                (test.assert-i64-eq totals.eof 1 "EOF observed exactly once")
                (test.assert-i64-eq totals.transferred size "exact read count")
                (test.assert-i64-eq
                  source.range.start
                  source.range.end
                  "source drained"))
              (begin
                (test.assert-i64-eq
                  totals.transferred
                  totals.produced
                  "exact write count")
                (test.assert-i64-eq
                  pending.start
                  pending.end
                  "final bytes drained")))
            (test.assert-i64-eq
              (profile.alloc-total)
              allocated
              "adapter steps allocate no workspace")
            (return totals.produced)]
          [_ (io.panic "unexpected encode checkpoint")])))
    (io.panic "encoding did not finish")))

(define (check-decode
  [framed? : bool]
  [pull? : bool]
  [input : (& input bytes)]
  [encoded : (& encoded bytes)]
  [dictionary : (& dictionary bytes)]) : unit
  (with-arena
    decode-job
    (let
      [preset? (> (byte_buf.bytes-length dictionary) 0)]
      [size (byte_buf.bytes-length input)]
      [limits (deflate.default-limits)]
      [stage (fixtures.buffer 137)]
      [cursor (streams.new-input)]
      (set! limits.max-output size)
      (let
        [decoders (streams.new-engines (& limits) preset?)]
        (when
          (and preset? (not framed?))
          (test.assert-true
            (deflate.decoder-prime! (&mut decoders.raw) 0 dictionary)
            "raw preset accepted"))
        (streams.run-member
          (&mut decoders)
          (&
            (streams.Plan
              framed?
              pull?
              89
              0
              (byte_buf.bytes-length encoded)
              size))
          encoded
          input
          dictionary
          (byte_buf.as-mut-bytes (&mut stage))
          (&mut cursor)
          0)
        unit))))

(define (round-trip
  [input : (& input bytes)]
  [dictionary : (& dictionary bytes)]
  [options : (& options deflate.EncodeOptions)]
  [framed? : bool]
  [quantum : i64]) : unit
  (with-arena
    round-trip-arena
    (let
      [preset? (> (byte_buf.bytes-length dictionary) 0)]
      [limits (deflate.default-encode-limits)]
      [reference
        (cond
          [(not framed?)
            (deflate.encode-with-dictionary input options (& limits) dictionary)]
          [preset?
            (zlib.encode-with-dictionary input options (& limits) dictionary)]
          [else (zlib.encode input options (& limits))])]
      (match reference
        [(deflate.EncodeOk expected)
          (let
            [gold (byte_buf.as-bytes (& expected.bytes))]
            [size (byte_buf.bytes-length gold)]
            [out (fixtures.buffer (+ size 1))]
            [live (profile.alloc-live)]
            (for [direction (iterator.range 0 2)]
              (with-arena
                encode-job
                (let
                  [state (new-encoders options (& limits) preset? dictionary)]
                  [count
                    (drive-encode!
                      (&mut state)
                      framed?
                      (= direction 1)
                      input
                      (byte_buf.as-mut-bytes (&mut out))
                      quantum)]
                  (test.assert-i64-eq count size "split encoding size")
                  (let
                    [bytes
                      (byte_buf.bytes-slice-view
                        (byte_buf.as-bytes (& out))
                        0
                        count)]
                    (test.assert-true
                      (fixtures.equals? gold bytes)
                      "split encoding bytes")
                    (check-decode
                      framed?
                      (= direction 0)
                      input
                      bytes
                      dictionary)))))
            (test.assert-i64-eq
              (profile.alloc-live)
              live
              "completed job arenas released"))]
        [_ (io.panic "one-shot encode failed")]))))

(define (check-push-stops
  [state : (&mut state Encoders)]
  [input : (& input bytes)]
  [stage : (&mut stage bytes)]
  [out : (&mut out bytes)]) : unit
  (let
    [pending (zlib.DecodeRange 0 0)]
    [first
      (zlib.encode-push!
        (encoder state true)
        input
        true
        stage
        (&mut pending)
        out
        streams.write-failed
        false)]
    (test.assert-i64-eq first.consumed 1 "input accepted before writer event")
    (test.assert-i64-eq first.produced 4 "staging filled")
    (test.assert-i64-eq first.transferred 0 "initial push only stages")
    (for [event (iterator.range 0 4)]
      (let
        [writer
          (cond
            [(= event 1) streams.write-blocked]
            [(= event 2) streams.write-zero]
            [else streams.write-failed])]
        [step
          (zlib.encode-push!
            (encoder state true)
            input
            true
            stage
            (&mut pending)
            out
            writer
            (= event 0))]
        (test.assert-i64-eq
          (+ step.consumed (+ step.produced step.transferred))
          0
          "push stop commits no progress")
        (test.assert-i64-eq pending.start 0 "push stop retains pending start")
        (test.assert-i64-eq pending.end 4 "push stop retains pending end")
        (test.assert-i64-eq
          (match step.status
            [(EncodeCanceled) 0]
            [(EncodeWriterBlocked) 1]
            [(EncodeInvalidWriteCount count) (+ 2 count)]
            [(EncodeWriterFailed code) (- code 70)]
            [_ -1])
          event
          "distinct push stops")))
    (let
      [step
        (zlib.encode-push!
          (encoder state true)
          input
          true
          stage
          (&mut pending)
          out
          streams.write-short
          false)]
      (test.assert-i64-eq
        step.transferred
        1
        "push can resume with a short write")
      (test.assert-i64-eq pending.start 1 "writer accepts exactly a prefix"))))

(define (check-pull-stops
  [state : (&mut state Encoders)]
  [input : (& input bytes)]
  [stage : (&mut stage bytes)]
  [out : (&mut out bytes)]) : unit
  (let
    [source (zlib.DecodeInput (zlib.DecodeRange 0 1) false)]
    (byte_buf.bytes-set! stage 0 (byte_buf.bytes-ref input 0))
    (let
      [step
        (zlib.encode-pull!
          (encoder state false)
          stage
          (&mut source)
          out
          input
          streams.read-failed
          false)]
      (match step.status
        [(EncodeReaderFailed code)
          (test.assert-i64-eq code 31 "reader error code")]
        [_ (io.panic "expected reader error")])
      (test.assert-i64-eq
        step.consumed
        1
        "reader failure preserves codec consumption")
      (test.assert-i64-eq step.transferred 0 "reader failure transfers nothing"))
    (let
      [canceled
        (zlib.encode-pull!
          (encoder state false)
          stage
          (&mut source)
          out
          input
          streams.read-failed
          true)]
      (match canceled.status
        [(EncodeCanceled) unit]
        [_ (io.panic "expected pull cancellation")]))
    (let
      [blocked
        (zlib.encode-pull!
          (encoder state false)
          stage
          (&mut source)
          out
          input
          streams.read-blocked
          false)]
      (match blocked.status
        [(EncodeReaderBlocked) unit]
        [_ (io.panic "expected read backpressure")]))
    (let
      [invalid
        (zlib.encode-pull!
          (encoder state false)
          stage
          (&mut source)
          out
          input
          streams.read-bad-count
          false)]
      (match invalid.status
        [(EncodeInvalidReadCount count)
          (test.assert-i64-eq count 5 "oversize read rejected")]
        [_ (io.panic "expected invalid read count")])
      (test.assert-i64-eq
        invalid.transferred
        0
        "invalid read transfers nothing"))
    (test.assert-i64-eq source.range.start 1 "pull stops preserve cursor")
    (test.assert-i64-eq source.range.end 1 "pull stops preserve cursor end")
    (test.assert-true (not source.eof) "pull stops do not set EOF")))

(define (check-stops [input : (& input bytes)]) : unit
  (let
    [empty (byte_buf.str-as-bytes "")]
    [options (deflate.EncodeOptions deflate.Fixed 3 256)]
    [limits (deflate.default-encode-limits)]
    [out (fixtures.buffer 1)]
    [live (profile.alloc-live)]
    (for [job (iterator.range 0 16)]
      (with-arena
        abandoned
        (let
          [state (new-encoders (& options) (& limits) false empty)]
          [stage (fixtures.buffer 4)]
          [staging (byte_buf.as-mut-bytes (&mut stage))]
          [destination (byte_buf.as-mut-bytes (&mut out))]
          (check-push-stops (&mut state) input staging destination)
          (check-pull-stops (&mut state) input staging destination))))
    (test.assert-i64-eq
      (profile.alloc-live)
      live
      "abandoned jobs release arenas")
    (test.assert-i64-eq
      (byte_buf.len (& out))
      1
      "caller buffer survives abandonment")
    (with-arena
      bounded
      (set! limits.max-input 0)
      (let
        [state (new-encoders (& options) (& limits) false empty)]
        [stage (fixtures.buffer 4)]
        [pending (zlib.DecodeRange 0 0)]
        [step
          (zlib.encode-push!
            (encoder (&mut state) true)
            input
            true
            (byte_buf.as-mut-bytes (&mut stage))
            (&mut pending)
            (byte_buf.as-mut-bytes (&mut out))
            streams.write-failed
            false)]
        (match step.status
          [(EncodeCodecFailed error)
            (match error.kind
              [(EncodeInputLimit) unit]
              [_ (io.panic "expected input limit")])
            (test.assert-i64-eq error.input 0 "failure input offset")
            (test.assert-i64-eq error.output 2 "failure output offset")]
          [_ (io.panic "expected codec failure")])
        (test.assert-i64-eq step.produced 2 "failed prefix is visible")
        (test.assert-i64-eq step.transferred 0 "failed prefix is not written")
        (test.assert-i64-eq pending.end 0 "failed prefix is not queued")))))

(defstruct ContainerResult
  (consumed i64)
  (tentative i64)
  (committed bool))

;; A caller can publish a staged destination only after the checksum and
;; exact-length check both pass. Read-ahead stays in the caller's cursor.
(define (container-member
  [input : (& input bytes)]
  [stage : (&mut stage bytes)]
  [cursor : (&mut cursor zlib.DecodeInput)]
  [expected-length : i64]) : ContainerResult
  (let
    [limits (deflate.default-limits)]
    [out (fixtures.buffer 3)]
    [consumed : i64 0]
    [tentative : i64 0]
    [fetched : i64 0]
    (set! limits.max-output expected-length)
    (let
      [state (streams.new-engines (& limits) false)]
      (for [attempt (iterator.range 0 128)]
        (let
          [step
            (zlib.decode-pull!
              (zlib.ZlibMember (&mut state.framed))
              stage
              cursor
              (byte_buf.as-mut-bytes (&mut out))
              (byte_buf.bytes-slice-view
                input
                fetched
                (- (byte_buf.bytes-length input) fetched))
              streams.read-short
              false)]
          (set! consumed (+ consumed step.consumed))
          (set! tentative (+ tentative step.produced))
          (set! fetched (+ fetched step.transferred))
          (match step.status
            [(MemberDone)
              (return
                (ContainerResult
                  consumed
                  tentative
                  (= tentative expected-length)))]
            [(ZlibFailed error)
              (match error.kind
                [(ChecksumMismatch)
                  (return (ContainerResult consumed tentative false))]
                [_ (io.panic "unexpected member failure")])]
            [(Advanced) unit]
            [(OutputNeeded) unit]
            [_ (io.panic "unexpected container checkpoint")])))
      (io.panic "container did not finish"))))

(define (check-container [plain : (& plain bytes)]) : unit
  (let
    [empty (byte_buf.str-as-bytes "")]
    [options (deflate.EncodeOptions deflate.Dynamic 5 256)]
    [limits (deflate.default-encode-limits)]
    [size (byte_buf.bytes-length plain)]
    [joined (fixtures.buffer 128)]
    [stage (fixtures.buffer 128)]
    [staging (byte_buf.as-mut-bytes (&mut stage))]
    [cursor (streams.new-input)]
    [first
      (with-arena
        encode-first
        (let
          [state (new-encoders (& options) (& limits) false empty)]
          (drive-encode!
            (&mut state)
            true
            false
            plain
            (byte_buf.as-mut-bytes (&mut joined))
            2)))]
    [second
      (with-arena
        encode-second
        (let
          [state (new-encoders (& options) (& limits) false empty)]
          (drive-encode!
            (&mut state)
            true
            true
            plain
            (byte_buf.bytes-mut-slice-view
              (byte_buf.as-mut-bytes (&mut joined))
              first
              (- 127 first))
            1)))]
    [end (+ first second)]
    (set! (array-ref joined.slots end) (cast 165 : u8))
    (let
      [bytes
        (byte_buf.bytes-slice-view (byte_buf.as-bytes (& joined)) 0 (+ end 1))]
      [valid (container-member bytes staging (&mut cursor) size)]
      (test.assert-true valid.committed "correct length and checksum commit")
      (test.assert-i64-eq valid.consumed first "exact first member boundary")
      (test.assert-i64-eq
        cursor.range.end
        (+ end 1)
        "read ahead into next member")
      (let
        [mismatch (container-member empty staging (&mut cursor) (+ size 1))]
        (test.assert-true
          (not mismatch.committed)
          "valid checksum with short output cannot commit")
        (test.assert-i64-eq
          mismatch.tentative
          size
          "length failure after tentative output")
        (test.assert-i64-eq
          mismatch.consumed
          second
          "exact second member boundary")
        (test.assert-i64-eq
          cursor.range.start
          end
          "trailing container byte preserved")
        (test.assert-i64-eq
          (cast (byte_buf.bytes-ref staging end) : i64)
          165
          "container sentinel")))
    (set!
      (array-ref joined.slots (- first 1))
      (bit-xor (byte_buf.ref joined (- first 1)) (cast 1 : u8)))
    (set! cursor (streams.new-input))
    (let
      [corrupt
        (container-member
          (byte_buf.bytes-slice-view (byte_buf.as-bytes (& joined)) 0 (+ end 1))
          staging
          (&mut cursor)
          size)]
      (test.assert-true
        (not corrupt.committed)
        "bad checksum cannot commit correct length")
      (test.assert-i64-eq
        corrupt.consumed
        first
        "checksum failure at exact first boundary")
      (test.assert-i64-eq
        corrupt.tentative
        size
        "checksum failure after tentative output")
      (test.assert-i64-eq
        cursor.range.start
        first
        "checksum failure preserves next member"))))

(define (main) : i64
  (let
    [empty (byte_buf.str-as-bytes "")]
    [small (byte_buf.str-as-bytes "abcabcabc")]
    [preset (byte_buf.str-as-bytes "abc")]
    [noise (fixtures.generated 98317 false)]
    [repeated (fixtures.generated 65536 true)]
    (round-trip
      empty
      empty
      (& (deflate.EncodeOptions deflate.Stored 5 256))
      false
      1)
    (round-trip
      empty
      empty
      (& (deflate.EncodeOptions deflate.Fixed 5 256))
      true
      1)
    (round-trip
      small
      preset
      (& (deflate.EncodeOptions deflate.Fixed 3 256))
      false
      1)
    (round-trip
      small
      preset
      (& (deflate.EncodeOptions deflate.Dynamic 3 256))
      true
      2)
    (round-trip
      (byte_buf.as-bytes (& noise))
      empty
      (& (deflate.EncodeOptions deflate.Stored 32768 32768))
      false
      4093)
    (round-trip
      (byte_buf.as-bytes (& repeated))
      empty
      (& (deflate.EncodeOptions deflate.Dynamic 32768 32768))
      true
      4093))
  42)