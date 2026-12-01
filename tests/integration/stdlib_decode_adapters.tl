(import stdlib.io)
(import stdlib.compress.adler32)
(import stdlib.byte_buf)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.iterator)
(import stdlib.profile)
(import stdlib.test)
(import stdlib.tests.deflate_api as raw-fixtures)
(import stdlib.tests.zlib_api as zlib-fixtures)

(define (min-count [left : i64] [right : i64]) : i64
  (if (< left right)
    left
    right))

(define (copy-prefix!
  [source : (& source bytes)]
  [out : (&mut out bytes)]
  [count : i64]) : unit
  (for [i (iterator.range 0 count)]
    (byte_buf.bytes-set! out i (byte_buf.bytes-ref source i))))

(define (new-input) : zlib.DecodeInput
  (zlib.DecodeInput (zlib.DecodeRange 0 0) false))

(define (read-short [source : (& source bytes)] [chunk : (&mut chunk bytes)]) : zlib.DecodeRead
  (let
    [count
      (min-count
        (byte_buf.bytes-length source)
        (byte_buf.bytes-mut-length chunk))]
    (if (= count 0)
      zlib.ReadEof
      (begin
        (copy-prefix! source chunk count)
        (zlib.ReadProgress count)))))

(define (write-short
  [destination : (&mut destination bytes)]
  [chunk : (& chunk bytes)]) : zlib.DecodeWrite
  (let
    [count
      (min-count
        (byte_buf.bytes-mut-length destination)
        (byte_buf.bytes-length chunk))]
    (copy-prefix! chunk destination count)
    (zlib.WriteProgress count)))

(define (read-blocked
  [_source : (& source bytes)]
  [_chunk : (&mut chunk bytes)]) : zlib.DecodeRead
  zlib.ReadWouldBlock)

(define (write-blocked [_out : (&mut out bytes)] [_chunk : (& chunk bytes)]) : zlib.DecodeWrite
  zlib.WriteWouldBlock)

(define (read-bad-count
  [_source : (& source bytes)]
  [chunk : (&mut chunk bytes)]) : zlib.DecodeRead
  (zlib.ReadProgress (+ 1 (byte_buf.bytes-mut-length chunk))))

(define (write-zero [_out : (&mut out bytes)] [_chunk : (& chunk bytes)]) : zlib.DecodeWrite
  (zlib.WriteProgress 0))

(define (read-failed [_source : (& source bytes)] [_chunk : (&mut chunk bytes)]) : zlib.DecodeRead
  (zlib.ReadError 31))

(define (write-failed [_out : (&mut out bytes)] [_chunk : (& chunk bytes)]) : zlib.DecodeWrite
  (zlib.WriteError 73))

(defstruct Engines
  (raw deflate.Decoder)
  (framed zlib.Decoder))

(define (new-engines [limits : (& limits deflate.DeflateLimits)] [allow : bool]) : Engines
  (match (deflate.decoder-new limits)
    [(deflate.DeflateNewOk raw)
      (let
        [policy : zlib.ZlibDictionaryPolicy
          (if allow
            zlib.AllowDictionary
            zlib.ForbidDictionary)]
        (match (zlib.decoder-new limits (& policy))
          [(zlib.ZlibNewOk framed) (Engines raw framed)]
          [_ (io.panic "cannot initialize framed decoder")]))]
    [_ (io.panic "cannot initialize raw decoder")]))

(define (borrow-engine [engines : (&mut engines Engines)] [framed : bool]) : (zlib.DecodeMember
    engines)
  (if framed
    (zlib.ZlibMember (&mut engines.framed))
    (zlib.RawMember (&mut engines.raw))))

(defstruct Plan
  (framed bool)
  (pull bool)
  (quantum i64)
  (terminal i64)
  (consumed i64)
  (produced i64))

(defstruct Totals
  (consumed i64)
  (produced i64)
  (transferred i64)
  (calls i64)
  (blocked i64)
  (eof i64))

(define (terminal-code [status : (& status zlib.DecodeAdapterStatus)]) : i64
  (match status
    [(MemberDone) 0]
    [(RawFailed error) (+ 100 (raw-fixtures.kind-code (& error.kind)))]
    [(ZlibFailed error) (+ 200 (zlib-fixtures.kind-code (& error.kind)))]
    [(OutputNeeded) -2]
    [(InvalidStaging) -3]
    [(InvalidReadCount _) -4]
    [(InvalidWriteCount _) -5]
    [_ -1]))

(define (verify-bytes
  [expected : (& expected bytes)]
  [actual : (& actual bytes)]
  [count : i64]) : unit
  (for [i (iterator.range 0 count)]
    (test.assert-i64-eq
      (cast (byte_buf.bytes-ref actual i) : i64)
      (cast (byte_buf.bytes-ref expected i) : i64)
      "exact tentative output")))

(define (run-member
  [engines : (&mut engines Engines)]
  [plan : (& plan Plan)]
  [input : (& input bytes)]
  [expected : (& expected bytes)]
  [dictionary : (& dictionary bytes)]
  [staging : (&mut staging bytes)]
  [cursor : (&mut cursor zlib.DecodeInput)]
  [read-offset : i64]) : Totals
  (let
    [length (byte_buf.bytes-length input)]
    [collected
      (raw-fixtures.repeat-byte
        (if plan.pull
          0
          (byte_buf.bytes-length expected))
        (cast 0 : u8))]
    [out
      (raw-fixtures.repeat-byte
        (byte_buf.bytes-mut-length staging)
        (cast 0 : u8))]
    [pending (zlib.DecodeRange 0 0)]
    [totals (Totals 0 0 0 0 0 0)]
    [before (profile.alloc-total)]
    (while (<=
      totals.calls
      (+ 16 (* 6 (+ length (byte_buf.bytes-length expected)))))
      (set! totals.calls (+ totals.calls 1))
      (let
        [blocked (= (% totals.calls 2) 1)]
        [step : zlib.DecodeAdapterStep
          (if plan.pull
            (let
              [offset (+ read-offset totals.transferred)]
              (zlib.decode-pull!
                (borrow-engine engines plan.framed)
                staging
                cursor
                (byte_buf.as-mut-bytes (&mut out))
                (byte_buf.bytes-slice-view
                  input
                  offset
                  (min-count plan.quantum (- length offset)))
                (if blocked
                  read-blocked
                  read-short)
                false))
            (let
              [left (- length totals.consumed)]
              [offer (min-count left plan.quantum)]
              [space (- (byte_buf.len (& collected)) totals.transferred)]
              (zlib.decode-push!
                (borrow-engine engines plan.framed)
                (byte_buf.bytes-slice-view input totals.consumed offer)
                (= offer left)
                staging
                (&mut pending)
                (byte_buf.bytes-mut-slice-view
                  (byte_buf.as-mut-bytes (&mut collected))
                  totals.transferred
                  (min-count space 2))
                (if blocked
                  write-blocked
                  write-short)
                false)))]
        (when
          (and plan.pull (> step.produced 0))
          (verify-bytes
            (byte_buf.bytes-slice-view expected totals.produced step.produced)
            (byte_buf.as-bytes (& out))
            step.produced))
        (set! totals.consumed (+ totals.consumed step.consumed))
        (set! totals.produced (+ totals.produced step.produced))
        (set! totals.transferred (+ totals.transferred step.transferred))
        (match (& step.status)
          [(Advanced)
            (test.assert-true
              (> (+ step.consumed (+ step.produced step.transferred)) 0)
              "Advanced has positive progress")]
          [(OutputNeeded)
            (test.assert-true
              (and plan.pull (> step.produced 0))
              "pull output chunk is ready")]
          [(InputNeeded)
            (test.assert-true (not plan.pull) "pull handles refill")]
          [(ReaderBlocked) (set! totals.blocked (+ totals.blocked 1))]
          [(WriterBlocked)
            (test.assert-i64-eq
              (+ step.consumed step.produced)
              0
              "writer pressure pauses codec")
            (set! totals.blocked (+ totals.blocked 1))]
          [(SourceEof) (set! totals.eof (+ totals.eof 1))]
          [(DictionaryNeeded id)
            (test.assert-i64-eq
              id
              (adler32.checksum dictionary)
              "dictionary id")
            (match (zlib.set-dictionary! (&mut engines.framed) dictionary)
              [(DictionaryAccepted) unit]
              [_ (io.panic "dictionary rejected")])]
          [_
            (test.assert-i64-eq
              (terminal-code (& step.status))
              plan.terminal
              "typed terminal")
            (test.assert-i64-eq
              totals.consumed
              plan.consumed
              "member consumption")
            (test.assert-i64-eq
              totals.produced
              plan.produced
              "member output count")
            (unless
              plan.pull
              (test.assert-i64-eq
                totals.transferred
                (- totals.produced step.produced)
                "pending drained")
              (verify-bytes
                expected
                (byte_buf.as-bytes (& collected))
                totals.transferred)
              (verify-bytes
                (byte_buf.bytes-slice-view
                  expected
                  totals.transferred
                  step.produced)
                staging
                step.produced))
            (test.assert-i64-eq
              (profile.alloc-total)
              before
              "adapter calls allocate nothing")
            (return totals)])))
    (io.panic "short I/O failed to terminate")))

(define (check-member
  [plan : (& plan Plan)]
  [limits : (& limits deflate.DeflateLimits)]
  [input : (& input bytes)]
  [expected : (& expected bytes)]
  [dictionary : (& dictionary bytes)]
  [stage-size : i64]) : i64
  (with-arena
    job
    (let
      [engines (new-engines limits (> (byte_buf.bytes-length dictionary) 0))]
      [stage (raw-fixtures.repeat-byte stage-size (cast 0 : u8))]
      [cursor (new-input)]
      [totals
        (run-member
          (&mut engines)
          plan
          input
          expected
          dictionary
          (byte_buf.as-mut-bytes (&mut stage))
          (&mut cursor)
          0)]
      totals.eof)))

(define (check-fixtures) : unit
  (let
    [limits (deflate.default-limits)]
    [empty-text ""]
    [empty (byte_buf.str-as-bytes (& empty-text))]
    (for [i (iterator.range 0 21)]
      (with-arena
        fixture
        (let
          [input (raw-fixtures.fixture-input i)]
          [plain (raw-fixtures.fixture-output i)]
          (for [mode (iterator.range 0 2)]
            (check-member
              (&
                (Plan
                  false
                  (= mode 0)
                  3
                  0
                  (- (byte_buf.len (& input)) 2)
                  (byte_buf.len (& plain))))
              (& limits)
              (byte_buf.as-bytes (& input))
              (byte_buf.as-bytes (& plain))
              empty
              17)))))
    (for [i (iterator.range 0 17)]
      (with-arena
        fixture
        (let
          [input (zlib-fixtures.fixture-input i)]
          [plain (zlib-fixtures.fixture-output i)]
          [dict (zlib-fixtures.dictionary-bytes i)]
          (for [mode (iterator.range 0 2)]
            (check-member
              (&
                (Plan
                  true
                  (= mode 0)
                  1
                  0
                  (- (byte_buf.len (& input)) 2)
                  (byte_buf.len (& plain))))
              (& limits)
              (byte_buf.as-bytes (& input))
              (byte_buf.as-bytes (& plain))
              (byte_buf.as-bytes (& dict))
              7)))))))

(define (check-adjacent) : unit
  (let
    [limits (deflate.default-limits)]
    [first (new-engines (& limits) false)]
    [second (new-engines (& limits) false)]
    [stage (raw-fixtures.repeat-byte 128 (cast 0 : u8))]
    [cursor (new-input)]
    [input
      (zlib-fixtures.hex-bytes
        "789c0300000000017801010500faff68656c6c6f062c0215a55a")]
    [empty-text ""]
    [empty (byte_buf.str-as-bytes (& empty-text))]
    [hello-text "hello"]
    [hello (byte_buf.str-as-bytes (& hello-text))]
    [initial
      (run-member
        (&mut first)
        (& (Plan true true 128 0 8 0))
        (byte_buf.as-bytes (& input))
        empty
        empty
        (byte_buf.as-mut-bytes (&mut stage))
        (&mut cursor)
        0)]
    (test.assert-i64-eq
      initial.transferred
      26
      "read ahead into adjacent members")
    (let
      [next
        (run-member
          (&mut second)
          (& (Plan true true 128 0 16 5))
          (byte_buf.as-bytes (& input))
          hello
          empty
          (byte_buf.as-mut-bytes (&mut stage))
          (&mut cursor)
          initial.transferred)]
      (test.assert-i64-eq
        next.transferred
        0
        "second member uses preserved suffix")
      (test.assert-i64-eq
        cursor.range.start
        24
        "container starts after both members")
      (test.assert-i64-eq
        (cast (byte_buf.ref stage cursor.range.start) : i64)
        165
        "suffix intact"))))

(define (check-errors-and-caps) : unit
  (let
    [limits (deflate.default-limits)]
    [empty-text ""]
    [empty (byte_buf.str-as-bytes (& empty-text))]
    [plain (zlib-fixtures.fixture-output 2)]
    [member (zlib-fixtures.member-bytes 2)]
    [bad (zlib-fixtures.flipped (byte_buf.as-bytes (& member)) 19)]
    [expected (byte_buf.as-bytes (& plain))]
    (for [mode (iterator.range 0 2)]
      (let
        [pull (= mode 0)]
        [checksum (+ 200 (zlib-fixtures.kind-code (& (zlib.ChecksumMismatch))))]
        [truncated (+ 200 (zlib-fixtures.kind-code (& (zlib.Truncated))))]
        (check-member
          (& (Plan true pull 3 checksum 20 (byte_buf.len (& plain))))
          (& limits)
          (byte_buf.as-bytes (& bad))
          expected
          empty
          9)
        (check-member
          (&
            (Plan
              true
              pull
              4
              (+ 200 (zlib-fixtures.kind-code (& (zlib.InputLimit))))
              19
              22))
          (& (zlib-fixtures.limits-with 0 19))
          (byte_buf.as-bytes (& member))
          expected
          empty
          9)
        (test.assert-i64-eq
          (check-member
            (& (Plan true pull 1 truncated 19 (byte_buf.len (& plain))))
            (& limits)
            (byte_buf.bytes-slice-view (byte_buf.as-bytes (& member)) 0 19)
            expected
            empty
            5)
          (if pull
            1
            0)
          "explicit EOF is separate from truncation")))
    (let
      [dict-member (zlib-fixtures.member-bytes 14)]
      [malformed (raw-fixtures.hex-bytes "010100faff6ba55a")]
      [dict-failure
        (+ 200 (zlib-fixtures.kind-code (& (zlib.DictionaryForbidden))))]
      [raw-failure
        (+ 100 (raw-fixtures.kind-code (& (deflate.MalformedBlock))))]
      (for [mode (iterator.range 0 2)]
        (check-member
          (& (Plan true (= mode 0) 3 dict-failure 2 0))
          (& limits)
          (byte_buf.as-bytes (& dict-member))
          empty
          empty
          4)
        (check-member
          (& (Plan false (= mode 0) 2 raw-failure 5 0))
          (& limits)
          (byte_buf.as-bytes (& malformed))
          empty
          empty
          3)))
    (let
      [bomb (raw-fixtures.near-maximum-ratio-input)]
      [zeros (raw-fixtures.repeat-byte 65536 (cast 0 : u8))]
      [failure (+ 100 (raw-fixtures.kind-code (& (deflate.OutputLimit))))]
      [capped (deflate.DeflateLimits 10000 65536 32768 10000000 1032 1024)]
      (for [mode (iterator.range 0 2)]
        (check-member
          (&
            (Plan
              false
              (= mode 0)
              (if (= mode 0)
                31
                1)
              failure
              78
              65536))
          (& capped)
          (byte_buf.as-bytes (& bomb))
          (byte_buf.as-bytes (& zeros))
          empty
          1024)))
    (let
      [fixed (raw-fixtures.fixture-input 4)]
      [repeated (raw-fixtures.fixture-output 4)]
      [dynamic (raw-fixtures.fixture-input 8)]
      [plain-dynamic (raw-fixtures.fixture-output 8)]
      [ratio-code (+ 100 (raw-fixtures.kind-code (& (deflate.RatioLimit))))]
      [work-code (+ 100 (raw-fixtures.kind-code (& (deflate.WorkLimit))))]
      [ratio-cap (deflate.DeflateLimits 64 259 32768 50000 2 252)]
      [work-cap (deflate.DeflateLimits 64 3 32768 34601 1032 1024)]
      (for [mode (iterator.range 0 2)]
        (check-member
          (& (Plan false (= mode 0) 3 ratio-code 3 258))
          (& ratio-cap)
          (byte_buf.as-bytes (& fixed))
          (byte_buf.as-bytes (& repeated))
          empty
          7)
        (check-member
          (& (Plan false (= mode 0) 1 work-code 16 3))
          (& work-cap)
          (byte_buf.as-bytes (& dynamic))
          (byte_buf.as-bytes (& plain-dynamic))
          empty
          11)))
    (let
      [input (raw-fixtures.stored-boundary-input)]
      [output (raw-fixtures.stored-boundary-output)]
      (check-member
        (& (Plan false true 97 0 65540 65535))
        (& limits)
        (byte_buf.as-bytes (& input))
        (byte_buf.as-bytes (& output))
        empty
        251))
    unit))

;; RFC 1951 stored blocks, LEN=65535 and NLEN=0. Seeded xorshift32
;; bytes exercise a megabyte of high-entropy input without a host codec.
(define (check-large-stored) : unit
  (with-arena
    fixture
    (let
      [blocks : i64 16]
      [plain-size (* blocks 65535)]
      [member-size (* blocks 65540)]
      [input (raw-fixtures.repeat-byte member-size (cast 0 : u8))]
      [plain (raw-fixtures.repeat-byte plain-size (cast 0 : u8))]
      [empty-text ""]
      [limits (deflate.default-limits)]
      [seed : u32 9532]
      (for [block (iterator.range 0 blocks)]
        (let
          [header (* block 65540)]
          [start (* block 65535)]
          (set!
            (array-ref input.slots header)
            (cast
              (if (= block (- blocks 1))
                1
                0)
              : u8))
          (set! (array-ref input.slots (+ header 1)) (cast 255 : u8))
          (set! (array-ref input.slots (+ header 2)) (cast 255 : u8))
          (for [i (iterator.range 0 65535)]
            (set! seed (bit-xor seed (shl seed 13)))
            (set! seed (bit-xor seed (shr seed 17)))
            (set! seed (bit-xor seed (shl seed 5)))
            (set! (array-ref plain.slots (+ start i)) (cast seed : u8))
            (set!
              (array-ref input.slots (+ (+ header 5) i))
              (array-ref plain.slots (+ start i))))))
      (check-member
        (& (Plan false true 4093 0 member-size plain-size))
        (& limits)
        (byte_buf.as-bytes (& input))
        (byte_buf.as-bytes (& plain))
        (byte_buf.str-as-bytes (& empty-text))
        8192)
      unit)))

(define (check-io-stops
  [state : (&mut state Engines)]
  [stage-view : (&mut stage bytes)]
  [out-view : (&mut out bytes)]
  [cursor : (&mut cursor zlib.DecodeInput)]
  [pending : (&mut pending zlib.DecodeRange)]
  [member : (& member bytes)]) : unit
  (let
    [first
      (zlib.decode-pull!
        (zlib.ZlibMember (&mut state.framed))
        stage-view
        cursor
        out-view
        member
        read-bad-count
        false)]
    (match first.status
      [(InvalidReadCount n) (test.assert-i64-eq n 5 "oversize read rejected")]
      [_ (io.panic "oversize read status")]))
  (let
    [result
      (zlib.decode-pull!
        (zlib.ZlibMember (&mut state.framed))
        stage-view
        cursor
        out-view
        member
        read-failed
        false)]
    (test.assert-i64-eq
      (+ result.consumed (+ result.produced result.transferred))
      0
      "I/O-only stop commits no bytes")
    (match result.status
      [(ReaderFailed code) (test.assert-i64-eq code 31 "I/O status detail")]
      [_ (io.panic "read failure status")]))
  (let
    [result
      (zlib.decode-push!
        (zlib.RawMember (&mut state.raw))
        member
        false
        stage-view
        pending
        out-view
        write-zero
        false)]
    (test.assert-i64-eq
      (+ result.consumed (+ result.produced result.transferred))
      0
      "I/O-only stop commits no bytes")
    (match result.status
      [(InvalidWriteCount code) (test.assert-i64-eq code 0 "I/O status detail")]
      [_ (io.panic "zero writer count status")]))
  (let
    [result
      (zlib.decode-push!
        (zlib.RawMember (&mut state.raw))
        member
        false
        stage-view
        pending
        out-view
        write-failed
        false)]
    (test.assert-i64-eq
      (+ result.consumed (+ result.produced result.transferred))
      0
      "I/O-only stop commits no bytes")
    (match result.status
      [(WriterFailed code) (test.assert-i64-eq code 73 "I/O status detail")]
      [_ (io.panic "write failure status")]))
  (let
    [partial
      (zlib.decode-push!
        (zlib.RawMember (&mut state.raw))
        member
        false
        stage-view
        pending
        out-view
        write-short
        false)]
    (test.assert-i64-eq partial.transferred 1 "short write before cancellation"))
  (let
    [result
      (zlib.decode-push!
        (zlib.RawMember (&mut state.raw))
        member
        false
        stage-view
        pending
        out-view
        write-failed
        true)]
    (test.assert-i64-eq
      (+ result.consumed (+ result.produced result.transferred))
      0
      "I/O-only stop commits no bytes")
    (match result.status
      [(Canceled) unit]
      [_ (io.panic "cancellation before a pending write")]))
  (test.assert-i64-eq pending.start 1 "cancellation preserves remaining output")
  (test.assert-i64-eq state.raw.total-input 0 "writes do not advance codec")
  (test.assert-i64-eq cursor.range.end 0 "bad read commits no bytes")
  (let
    [partial
      (zlib.decode-pull!
        (zlib.ZlibMember (&mut state.framed))
        stage-view
        cursor
        out-view
        member
        read-short
        false)]
    (test.assert-i64-eq partial.transferred 1 "short read before cancellation"))
  (let
    [stopped
      (zlib.decode-pull!
        (zlib.ZlibMember (&mut state.framed))
        stage-view
        cursor
        out-view
        member
        read-failed
        true)]
    (match stopped.status
      [(Canceled) unit]
      [_ (io.panic "cancellation before consuming staged input")]))
  (test.assert-i64-eq
    cursor.range.start
    0
    "cancellation preserves unread input")
  (test.assert-i64-eq cursor.range.end 1 "short read stays staged")
  (test.assert-i64-eq
    (zlib.input-total (& state.framed))
    0
    "cancellation leaves codec alone"))

(define (check-io-and-cleanup) : unit
  (let
    [member-text "x"]
    [member (byte_buf.str-as-bytes (& member-text))]
    [limits (deflate.default-limits)]
    [out (raw-fixtures.repeat-byte 1 (cast 0 : u8))]
    [live (profile.alloc-live)]
    (for [job (iterator.range 0 16)]
      (with-arena
        canceled-job
        (let
          [state (new-engines (& limits) false)]
          [stage (raw-fixtures.repeat-byte 4 (cast 88 : u8))]
          [stage-view (byte_buf.as-mut-bytes (&mut stage))]
          [out-view (byte_buf.as-mut-bytes (&mut out))]
          [cursor (new-input)]
          [pending (zlib.DecodeRange 0 2)]
          (check-io-stops
            (&mut state)
            stage-view
            out-view
            (&mut cursor)
            (&mut pending)
            member))))
    (test.assert-i64-eq
      (profile.alloc-live)
      live
      "abandoned jobs release their arenas")
    (test.assert-i64-eq
      (byte_buf.len (& out))
      1
      "outer buffer survives cleanup")))

(define (main) : i64
  (check-fixtures)
  (check-adjacent)
  (check-errors-and-caps)
  (check-large-stored)
  (check-io-and-cleanup)
  42)