;# Bounded incremental zlib encoding and decoding (RFC 1950).
;#
;# `decoder-new` validates limits and allocates the raw DEFLATE history once.
;# `step!` parses the header, an optional preset-dictionary identifier, the raw
;# body through `stdlib.compress.deflate` and the Adler-32 trailer. It borrows
;# chunks per call, reports exact counts and never allocates. One member is
;# consumed; following bytes stay with the caller. `Done` follows only a
;# matching trailer, so earlier output is tentative. `decoder-reset!` prepares
;# a completed decoder for the next member, reusing its history.
;#
;# Usage: `(import stdlib.compress.zlib)` with `deflate.default-limits` and a
;# dictionary policy for decoding. `encoder-new` and `encode` take
;# `deflate.EncodeOptions` and `deflate.EncodeLimits`. See `docs/zlib.md`.
(import stdlib.byte_buf)
(import stdlib.compress.adler32)
(import stdlib.compress.deflate)

;: Stable failure categories: every raw DEFLATE kind plus zlib framing kinds.
(defenum ZlibErrorKind
  (InvalidLimits)
  (InvalidState)
  (InvalidMethod)
  (InvalidWindow)
  (InvalidHeaderCheck)
  (DictionaryForbidden)
  (DictionaryRequired i64)
  (DictionaryMismatch)
  (ChecksumMismatch)
  (MalformedBlock)
  (MalformedTree)
  (InvalidCode)
  (Truncated)
  (ReservedEncoding)
  (InvalidDistance)
  (Overflow)
  (InputLimit)
  (OutputLimit)
  (WindowLimit)
  (WorkLimit)
  (RatioLimit))

;: A failure at cumulative member-input and emitted-output byte counts.
(defstruct ZlibError
  (kind ZlibErrorKind)
  (input i64)
  (output i64))

;: Whether a member may name a preset dictionary. Git objects forbid one.
(defenum ZlibDictionaryPolicy
  (ForbidDictionary)
  (AllowDictionary))

;: Owning resumable state. Public fields are checked; do not mutate them.
;: Phases: 0 header, 1 dictionary identifier, 2 awaiting a dictionary, 3 body,
;: 4 trailer, 5 Done and 6 a sticky failure. `framing` counts header bytes
;: until the body starts and trailer bytes after it ends.
(defstruct Decoder
  (raw deflate.Decoder)
  (allow-dictionary bool)
  (phase i64)
  (field i64)
  (field-read i64)
  (framing i64)
  (dictionary-id i64)
  (checksum i64)
  (failure ZlibError))

;: Construction result, including invalid limits or insufficient initial work.
(defenum ZlibNewResult
  (ZlibNewOk Decoder)
  (ZlibNewErr ZlibError))

;: Reset result; a rejected reset leaves the decoder unchanged.
(defenum ZlibResetResult
  (ZlibResetOk)
  (ZlibResetErr ZlibError))

;: Outcome of an incremental call. `NeedDictionary` carries the identifier and
;: repeats until `set-dictionary!`. A terminal outcome is repeated unchanged.
(defenum ZlibStatus
  (NeedInput)
  (NeedOutput)
  (NeedDictionary i64)
  (Done)
  (Error ZlibError))

;: Per-call counts, including partial progress before a suspension or error.
(defstruct ZlibStep
  (consumed i64)
  (produced i64)
  (status ZlibStatus))

;: Dictionary installation outcome; a rejection after a check is sticky.
(defenum ZlibDictionaryResult
  (DictionaryAccepted)
  (DictionaryRejected ZlibError))

;: One-shot result: owned output and the exact member length.
(defenum ZlibDecodeResult
  (ZlibDecodeOk deflate.DeflateDecoded)
  (ZlibDecodeErr ZlibError))

;: The same category for a raw decoder failure.
(define (zlib-raw-kind [kind : (& kind deflate.DeflateErrorKind)]) : ZlibErrorKind
  (match kind
    [(deflate.InvalidLimits) (InvalidLimits)]
    [(deflate.InvalidState) (InvalidState)]
    [(deflate.MalformedBlock) (MalformedBlock)]
    [(deflate.MalformedTree) (MalformedTree)]
    [(deflate.InvalidCode) (InvalidCode)]
    [(deflate.Truncated) (Truncated)]
    [(deflate.ReservedEncoding) (ReservedEncoding)]
    [(deflate.InvalidDistance) (InvalidDistance)]
    [(deflate.Overflow) (Overflow)]
    [(deflate.InputLimit) (InputLimit)]
    [(deflate.OutputLimit) (OutputLimit)]
    [(deflate.WindowLimit) (WindowLimit)]
    [(deflate.WorkLimit) (WorkLimit)]
    [(deflate.RatioLimit) (RatioLimit)]))

;: Fresh framing for `policy`; the raw decoder is prepared separately.
(define (zlib-start!
  [state : (&mut state Decoder)]
  [policy : (& policy ZlibDictionaryPolicy)]) : unit
  (set!
    state.allow-dictionary
    (match policy
      [(ForbidDictionary) false]
      [(AllowDictionary) true]))
  (set! state.phase 0)
  (set! state.field 0)
  (set! state.field-read 0)
  (set! state.framing 0)
  (set! state.dictionary-id -1)
  (set! state.checksum (adler32.initial))
  (set! state.failure (ZlibError (InvalidState) 0 0)))

;: The same failure at the zlib layer.
(define (zlib-raw-error [error : (& error deflate.DeflateError)]) : ZlibError
  (ZlibError (zlib-raw-kind (& error.kind)) error.input error.output))

;: Construct a decoder; all allocation is the raw decoder's bounded history.
(define (decoder-new
  [limits : (& limits deflate.DeflateLimits)]
  [policy : (& policy ZlibDictionaryPolicy)]) : ZlibNewResult
  (match (deflate.decoder-new limits)
    [(deflate.DeflateNewErr error) (ZlibNewErr (zlib-raw-error (& error)))]
    [(deflate.DeflateNewOk raw)
      (let
        [state : Decoder
          (Decoder raw false 0 0 0 0 0 0 (ZlibError (InvalidState) 0 0))]
        (zlib-start! (&mut state) policy)
        (ZlibNewOk state))]))

;: Prepare a decoder that reported `Done` for the next member under that
;: member's limits and policy, exactly as `decoder-new` would, but reusing its
;: history allocation: `limits.window-bytes` must equal the current window.
;: A rejection, including `InvalidState` for an unfinished decoder, changes
;: nothing.
(define (decoder-reset!
  [state : (&mut state Decoder)]
  [limits : (& limits deflate.DeflateLimits)]
  [policy : (& policy ZlibDictionaryPolicy)]) : ZlibResetResult
  (unless
    (and (zlib-state-valid? state) (= state.phase 5))
    (return
      (ZlibResetErr
        (ZlibError (InvalidState) (input-total state) state.raw.total-output))))
  (match (deflate.decoder-reset! (&mut state.raw) limits)
    [(deflate.DeflateResetErr error) (ZlibResetErr (zlib-raw-error (& error)))]
    [(deflate.DeflateResetOk)
      (zlib-start! state policy)
      (ZlibResetOk)]))

;: Member bytes accepted so far, including framing.
(define (input-total [state : (& state Decoder)]) : i64
  (+ state.raw.total-input state.framing))

;: Decoded bytes emitted so far; they are tentative until `Done`.
(define (output-total [state : (& state Decoder)]) : i64
  state.raw.total-output)

;: Work charged so far, including framing and dictionary bytes.
(define (work-total [state : (& state Decoder)]) : i64
  (+ state.raw.work state.framing))

;: Copy a failure without retaining any caller storage.
(define (zlib-error-copy [error : (& error ZlibError)]) : ZlibError
  (match error
    [(ZlibError kind input output) (ZlibError kind input output)]))

;: Enter the sticky failed phase.
(define (zlib-fail! [state : (&mut state Decoder)] [kind : ZlibErrorKind]) : unit
  (let
    [input : i64 (input-total state)]
    (set! state.phase 6)
    (set! state.failure (ZlibError kind input state.raw.total-output))))

;: Bytes in the field read by `phase`. A failure may interrupt any field;
;: other phases keep no partial field.
(define (zlib-width [phase : i64]) : i64
  (cond [(= phase 0) 2] [(or (= phase 1) (= phase 4) (= phase 6)) 4] [else 1]))

;: Check public state shapes and framing counts before an active call.
(define (zlib-state-valid? [state : (& state Decoder)]) : bool
  (and
    (deflate.limits-valid? (& state.raw.limits))
    (>= state.raw.total-input 0)
    (<= state.raw.total-input state.raw.limits.max-input)
    (>= state.raw.work 0)
    (<= state.raw.work state.raw.limits.max-work)
    (>= state.phase 0)
    (<= state.phase 6)
    (>= state.field-read 0)
    (< state.field-read (zlib-width state.phase))
    (>= state.field 0)
    (< state.field (shl 1 (* 8 state.field-read)))
    (>= state.framing 0)
    (<= state.framing (- state.raw.limits.max-input state.raw.total-input))
    (<= state.framing (- state.raw.limits.max-work state.raw.work))
    (>= state.dictionary-id -1)
    (<= state.dictionary-id 4294967295)
    (>= state.checksum 0)
    (< (bit-and state.checksum 65535) 65521)
    (< (shr state.checksum 16) 65521)
    (cond
      [(= state.phase 0)
        (and (= state.raw.phase 0) (= state.framing state.field-read))]
      [(= state.phase 1)
        (and (= state.raw.phase 0) (= state.framing (+ 2 state.field-read)))]
      [(= state.phase 2) (and (= state.raw.phase 0) (= state.framing 6))]
      [(= state.phase 3) (= state.framing 0)]
      [(= state.phase 4)
        (and (= state.raw.phase 17) (= state.framing state.field-read))]
      [(= state.phase 5) (and (= state.raw.phase 17) (= state.framing 4))]
      [else true])))

;: Return the sticky failure when present, or `status`.
(define (zlib-stop
  [state : (& state Decoder)]
  [cursor : (& cursor deflate.DeflateCursor)]
  [status : ZlibStatus]) : ZlibStep
  (ZlibStep
    cursor.input
    cursor.output
    (if (= state.phase 6)
      (Error (zlib-error-copy (& state.failure)))
      status)))

;: Suspend for input, interpreting explicit EOF only when another byte is needed.
(define (zlib-input-stop!
  [state : (&mut state Decoder)]
  [cursor : (& cursor deflate.DeflateCursor)]
  [eof : bool]) : ZlibStep
  (when (and (!= state.phase 6) eof) (zlib-fail! state (Truncated)))
  (zlib-stop state cursor (NeedInput)))

;: Read the rest of a big-endian field, returning -1 on suspension or failure.
;: Byte availability precedes the input and work limits, as in the raw decoder.
(define (zlib-field!
  [state : (&mut state Decoder)]
  [input : (& input bytes)]
  [cursor : (&mut cursor deflate.DeflateCursor)]
  [width : i64]) : i64
  (while (< state.field-read width)
    (when (>= cursor.input (byte_buf.bytes-length input)) (return -1))
    (when
      (>= state.framing (- state.raw.limits.max-input state.raw.total-input))
      (zlib-fail! state (InputLimit))
      (return -1))
    (when
      (>= state.framing (- state.raw.limits.max-work state.raw.work))
      (zlib-fail! state (WorkLimit))
      (return -1))
    (set!
      state.field
      (+
        (* state.field 256)
        (cast (byte_buf.bytes-ref input cursor.input) : i64)))
    (set! state.field-read (+ state.field-read 1))
    (set! state.framing (+ state.framing 1))
    (set! cursor.input (+ cursor.input 1)))
  (let
    [value : i64 state.field]
    (set! state.field 0)
    (set! state.field-read 0)
    value))

;: Move accepted header bytes into the raw counters, preload any dictionary
;: and start the body.
(define (zlib-body!
  [state : (&mut state Decoder)]
  [dictionary : (& dictionary bytes)]) : unit
  (if (deflate.decoder-prime! (&mut state.raw) state.framing dictionary)
    (begin
      (set! state.framing 0)
      (set! state.phase 3))
    (zlib-fail!
      state
      (if (= state.raw.phase 18)
        (zlib-raw-kind (& state.raw.failure.kind))
        (InvalidState)))))

;: Check CMF/FLG in zlib's order, then await a dictionary or start the body.
(define (zlib-header!
  [state : (&mut state Decoder)]
  [header : i64]
  [empty : (& empty bytes)]) : unit
  (let
    [cmf : i64 (shr header 8)]
    (cond
      [(!= (% header 31) 0) (zlib-fail! state (InvalidHeaderCheck))]
      [(!= (bit-and cmf 15) 8) (zlib-fail! state (InvalidMethod))]
      [(> cmf 127) (zlib-fail! state (InvalidWindow))]
      [(> (shl 1 (+ (shr cmf 4) 8)) state.raw.limits.window-bytes)
        (zlib-fail! state (WindowLimit))]
      [(= (bit-and header 32) 0) (zlib-body! state empty)]
      [state.allow-dictionary (set! state.phase 1)]
      [else (zlib-fail! state (DictionaryForbidden))])))

;: Supply the dictionary named by `NeedDictionary`. A mismatch or work-limit
;: failure is sticky; a call in any other phase is rejected without change.
(define (set-dictionary!
  [state : (&mut state Decoder)]
  [dictionary : (& dictionary bytes)]) : ZlibDictionaryResult
  (unless
    (and (zlib-state-valid? state) (= state.phase 2))
    (return
      (DictionaryRejected
        (ZlibError (InvalidState) (input-total state) state.raw.total-output))))
  (zlib-body! state dictionary)
  (when
    (and
      (= state.phase 3)
      (!= (adler32.checksum dictionary) state.dictionary-id))
    (zlib-fail! state (DictionaryMismatch)))
  (if (= state.phase 6)
    (DictionaryRejected (zlib-error-copy (& state.failure)))
    (DictionaryAccepted)))

;: Decode as far as caller chunks permit, without retaining a chunk borrow.
;: EOF applies to this chunk's end; retries supply its unconsumed suffix.
;: No byte after the trailer is read. A checksum failure never reports Done.
(define (step!
  [state : (&mut state Decoder)]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [eof : bool]) : ZlibStep
  (let
    [cursor : deflate.DeflateCursor (deflate.DeflateCursor 0 0)]
    (unless
      (zlib-state-valid? state)
      (zlib-fail! state (InvalidState))
      (return (zlib-stop state (& cursor) (Done))))
    (while (< state.phase 5)
      (cond
        [(= state.phase 0)
          (let
            [header : i64 (zlib-field! state input (&mut cursor) 2)]
            (when (< header 0) (return (zlib-input-stop! state (& cursor) eof)))
            (zlib-header! state header (byte_buf.bytes-slice-view input 0 0)))]
        [(= state.phase 1)
          (let
            [id : i64 (zlib-field! state input (&mut cursor) 4)]
            (when (< id 0) (return (zlib-input-stop! state (& cursor) eof)))
            (set! state.dictionary-id id)
            (set! state.phase 2))]
        [(= state.phase 2)
          (return
            (zlib-stop state (& cursor) (NeedDictionary state.dictionary-id)))]
        [(= state.phase 3)
          (let
            [start : i64 cursor.output]
            [result : deflate.DeflateStep
              (deflate.step!
                (&mut state.raw)
                (byte_buf.bytes-slice-view
                  input
                  cursor.input
                  (- (byte_buf.bytes-length input) cursor.input))
                (byte_buf.bytes-mut-slice-view
                  output
                  start
                  (- (byte_buf.bytes-mut-length output) start))
                eof)]
            (set! cursor.input (+ cursor.input result.consumed))
            (set! cursor.output (+ start result.produced))
            (set!
              state.checksum
              (adler32.update
                state.checksum
                (byte_buf.bytes-slice-view output start result.produced)))
            (match result.status
              [(deflate.Done) (set! state.phase 4)]
              [(deflate.NeedInput)
                (return (zlib-stop state (& cursor) (NeedInput)))]
              [(deflate.NeedOutput)
                (return (zlib-stop state (& cursor) (NeedOutput)))]
              [(deflate.Error error)
                (set! state.phase 6)
                (set! state.failure (zlib-raw-error (& error)))]))]
        [else
          (let
            [value : i64 (zlib-field! state input (&mut cursor) 4)]
            (when (< value 0) (return (zlib-input-stop! state (& cursor) eof)))
            (if (= value state.checksum)
              (set! state.phase 5)
              (zlib-fail! state (ChecksumMismatch))))]))
    (zlib-stop state (& cursor) (Done))))

;: Borrow the existing engine for one adapter call. The caller owns its arena.
(defenum DecodeMember
  (:lifetimes state)
  (RawMember (&mut state deflate.Decoder))
  (ZlibMember (&mut state Decoder)))

;: A reader fills the leading bytes of a nonempty borrowed view in one attempt.
(defenum DecodeRead
  (ReadProgress i64)
  (ReadEof)
  (ReadWouldBlock)
  (ReadError i64))

;: A writer accepts the leading bytes of a nonempty borrowed view in one attempt.
(defenum DecodeWrite
  (WriteProgress i64)
  (WriteWouldBlock)
  (WriteError i64))

;: Read/write errors carry the caller's numeric I/O code.
(defenum DecodeAdapterStatus
  (Advanced)
  (InputNeeded)
  (OutputNeeded)
  (DictionaryNeeded i64)
  (MemberDone)
  (SourceEof)
  (ReaderBlocked)
  (WriterBlocked)
  (Canceled)
  (InvalidStaging)
  (InvalidReadCount i64)
  (InvalidWriteCount i64)
  (ReaderFailed i64)
  (WriterFailed i64)
  (RawFailed deflate.DeflateError)
  (ZlibFailed ZlibError))

;: Per-call codec counts and the bytes transferred by this call's I/O attempt.
;: Push transfers to the writer, pull transfers from the reader.
(defstruct DecodeAdapterStep
  (consumed i64)
  (produced i64)
  (transferred i64)
  (status DecodeAdapterStatus))

;: Pending bytes [start, end) in the corresponding caller-owned buffer.
(defstruct DecodeRange
  (start i64)
  (end i64))

;: Pull input staging. On completion, reuse the cursor and buffer with a fresh
;: decoder to continue at the unread suffix. A true EOF applies at range.end.
(defstruct DecodeInput
  (range DecodeRange)
  (eof bool))

;: Check a staging range before borrowing any part of it.
(define (decode-range-valid? [range : (& range DecodeRange)] [length : i64]) : bool
  (and (>= range.start 0) (<= range.start range.end) (<= range.end length)))

;: Checked outcomes of a single pull-side staging read.
(defenum StagedRead
  (StagedInput i64)
  (StagedEof)
  (StagedReadBlocked)
  (StagedReadFailed i64)
  (StagedReadInvalid i64))

;: Refill exhausted staging and advance its cursor only on a valid read.
(define (read-staged!
  [staging : (&mut staging bytes)]
  [source : (&mut source DecodeInput)]
  [reader-input : (& reader-input bytes)]
  [read-once : (-> (& reader-input bytes) (&mut chunk bytes) DecodeRead)]) : StagedRead
  (let
    [length (byte_buf.bytes-mut-length staging)]
    (match (read-once reader-input staging)
      [(ReadProgress count)
        (if (and (> count 0) (<= count length))
          (begin
            (set! source.range (DecodeRange 0 count))
            (StagedInput count))
          (StagedReadInvalid count))]
      [(ReadEof)
        (set! source.eof true)
        StagedEof]
      [(ReadWouldBlock) StagedReadBlocked]
      [(ReadError code) (StagedReadFailed code)])))

;: Checked outcomes of a single push-side staging write.
(defenum StagedWrite
  (StagedOutput i64)
  (StagedWriteBlocked)
  (StagedWriteFailed i64)
  (StagedWriteInvalid i64))

;: Offer pending bytes and advance their cursor only on a valid write.
(define (write-staged!
  [staging : (& staging bytes)]
  [pending : (&mut pending DecodeRange)]
  [destination : (&mut destination bytes)]
  [write-once : (-> (&mut destination bytes) (& chunk bytes) DecodeWrite)]) : StagedWrite
  (let
    [count (- pending.end pending.start)]
    (match (write-once
      destination
      (byte_buf.bytes-slice-view staging pending.start count))
      [(WriteProgress accepted)
        (if (and (> accepted 0) (<= accepted count))
          (begin
            (set! pending.start (+ pending.start accepted))
            (StagedOutput accepted))
          (StagedWriteInvalid accepted))]
      [(WriteWouldBlock) StagedWriteBlocked]
      [(WriteError code) (StagedWriteFailed code)])))

;: Translate the selected engine's per-call outcome into adapter status.
(define (decode-member-step!
  [member : (DecodeMember state)]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [eof : bool]) : DecodeAdapterStep
  (match member
    [(RawMember raw)
      (let
        [step (deflate.step! raw input output eof)]
        (DecodeAdapterStep
          step.consumed
          step.produced
          0
          (match step.status
            [(deflate.NeedInput) InputNeeded]
            [(deflate.NeedOutput) OutputNeeded]
            [(deflate.Done) MemberDone]
            [(deflate.Error error) (RawFailed error)])))]
    [(ZlibMember framed)
      (let
        [step (step! framed input output eof)]
        (DecodeAdapterStep
          step.consumed
          step.produced
          0
          (match step.status
            [(NeedInput) InputNeeded]
            [(NeedOutput) OutputNeeded]
            [(NeedDictionary id) (DictionaryNeeded id)]
            [(Done) MemberDone]
            [(Error error) (ZlibFailed error)])))]))

;: Push input into a short writer with one caller-owned output staging buffer.
;: Initialize pending to (DecodeRange 0 0). Retry the unconsumed input suffix.
;: Drain pending output before advancing the codec or offering more input.
;: Bytes written before MemberDone are tentative. On a codec error, the
;: produced prefix of staging remains inspectable and is never queued.
(define (decode-push!
  [member : (DecodeMember state)]
  [input : (& input bytes)]
  [eof : bool]
  [staging : (&mut staging bytes)]
  [pending : (&mut pending DecodeRange)]
  [destination : (&mut destination bytes)]
  [write-once : (-> (&mut destination bytes) (& chunk bytes) DecodeWrite)]
  [canceled : bool]) : DecodeAdapterStep
  (let
    [length (byte_buf.bytes-mut-length staging)]
    (when canceled (return (DecodeAdapterStep 0 0 0 Canceled)))
    (unless
      (and (> length 0) (decode-range-valid? pending length))
      (return (DecodeAdapterStep 0 0 0 InvalidStaging)))
    (when
      (< pending.start pending.end)
      (return
        (match (write-staged! staging pending destination write-once)
          [(StagedOutput count) (DecodeAdapterStep 0 0 count Advanced)]
          [(StagedWriteBlocked) (DecodeAdapterStep 0 0 0 WriterBlocked)]
          [(StagedWriteFailed code)
            (DecodeAdapterStep 0 0 0 (WriterFailed code))]
          [(StagedWriteInvalid count)
            (DecodeAdapterStep 0 0 0 (InvalidWriteCount count))])))
    (let
      [step (decode-member-step! member input staging eof)]
      (match (& step.status)
        [(RawFailed _) step]
        [(ZlibFailed _) step]
        [_
          (if (> step.produced 0)
            (begin
              (set! pending.start 0)
              (set! pending.end step.produced)
              (DecodeAdapterStep step.consumed step.produced 0 Advanced))
            step)]))))

;: Pull tentative output from a short reader with one caller-owned input
;: staging buffer. Initialize source to (DecodeInput (DecodeRange 0 0) false)
;: for an empty buffer. Retain the produced output prefix before another call.
;: SourceEof signals the read result. The next step lets the engine distinguish
;: a complete member from truncation. No read is attempted on completion.
(define (decode-pull!
  [member : (DecodeMember state)]
  [staging : (&mut staging bytes)]
  [source : (&mut source DecodeInput)]
  [output : (&mut output bytes)]
  [reader-input : (& reader-input bytes)]
  [read-once : (-> (& reader-input bytes) (&mut chunk bytes) DecodeRead)]
  [canceled : bool]) : DecodeAdapterStep
  (let
    [length (byte_buf.bytes-mut-length staging)]
    (when canceled (return (DecodeAdapterStep 0 0 0 Canceled)))
    (unless
      (and (> length 0) (decode-range-valid? (& source.range) length))
      (return (DecodeAdapterStep 0 0 0 InvalidStaging)))
    (when
      (= (byte_buf.bytes-mut-length output) 0)
      (return (DecodeAdapterStep 0 0 0 OutputNeeded)))
    (let
      [step
        (decode-member-step!
          member
          (byte_buf.bytes-slice-view
            staging
            source.range.start
            (- source.range.end source.range.start))
          output
          source.eof)]
      (set! source.range.start (+ source.range.start step.consumed))
      (match (& step.status)
        [(InputNeeded)
          (match (read-staged! staging source reader-input read-once)
            [(StagedInput count)
              (DecodeAdapterStep step.consumed step.produced count Advanced)]
            [(StagedEof)
              (DecodeAdapterStep step.consumed step.produced 0 SourceEof)]
            [(StagedReadBlocked)
              (DecodeAdapterStep step.consumed step.produced 0 ReaderBlocked)]
            [(StagedReadFailed code)
              (DecodeAdapterStep
                step.consumed
                step.produced
                0
                (ReaderFailed code))]
            [(StagedReadInvalid count)
              (DecodeAdapterStep
                step.consumed
                step.produced
                0
                (InvalidReadCount count))])]
        [_ step]))))

;: Decode one member with the shared engine. Without a supplied dictionary,
;: FDICT reports DictionaryForbidden or DictionaryRequired with its identifier.
(define (zlib-decode
  [input : (& input bytes)]
  [limits : (& limits deflate.DeflateLimits)]
  [policy : (& policy ZlibDictionaryPolicy)]
  [supplied : bool]
  [dictionary : (& dictionary bytes)]) : ZlibDecodeResult
  (match (decoder-new limits policy)
    [(ZlibNewErr error) (ZlibDecodeErr error)]
    [(ZlibNewOk state)
      (let
        [out : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 0))]
        [consumed : i64 0]
        [limit : i64 state.raw.limits.max-output]
        (while true
          (let
            [live : i64 out.len]
            [capacity : i64 (array-length out.slots)]
            (set! out.len capacity)
            (let
              [result : ZlibStep
                (step!
                  (&mut state)
                  (byte_buf.bytes-slice-view
                    input
                    consumed
                    (- (byte_buf.bytes-length input) consumed))
                  (byte_buf.bytes-mut-slice-view
                    (byte_buf.as-mut-bytes (&mut out))
                    live
                    (- capacity live))
                  true)]
              (set! consumed (+ consumed result.consumed))
              (set! out.len (+ live result.produced))
              (match result.status
                [(Done)
                  (return (ZlibDecodeOk (deflate.DeflateDecoded out consumed)))]
                [(Error error) (return (ZlibDecodeErr error))]
                [(NeedDictionary id)
                  (unless
                    supplied
                    (return
                      (ZlibDecodeErr
                        (ZlibError (DictionaryRequired id) consumed out.len))))
                  (match (set-dictionary! (&mut state) dictionary)
                    [(DictionaryAccepted) unit]
                    [(DictionaryRejected error) (return (ZlibDecodeErr error))])]
                [(NeedInput)
                  (return
                    (ZlibDecodeErr (ZlibError (Truncated) consumed out.len)))]
                [(NeedOutput)
                  (unless
                    (deflate.deflate-grow-output! (&mut out) limit)
                    (return
                      (ZlibDecodeErr (ZlibError (OutputLimit) consumed out.len))))]))))
        (ZlibDecodeErr (ZlibError (InvalidState) consumed out.len)))]))

;: Decode one member without a dictionary. Its output capacity never exceeds
;: max-output; `consumed` excludes trailing container bytes.
(define (decode
  [input : (& input bytes)]
  [limits : (& limits deflate.DeflateLimits)]
  [policy : (& policy ZlibDictionaryPolicy)]) : ZlibDecodeResult
  (zlib-decode input limits policy false (byte_buf.bytes-slice-view input 0 0)))

;: Decode one member that may name `dictionary`; a member that names none
;: leaves it unused.
(define (decode-with-dictionary
  [input : (& input bytes)]
  [limits : (& limits deflate.DeflateLimits)]
  [dictionary : (& dictionary bytes)]) : ZlibDecodeResult
  (zlib-decode input limits (& (AllowDictionary)) true dictionary))

;: Owning zlib encoder. Phases 0 through 3 are header, raw body, trailer and done.
(defstruct Encoder
  (raw deflate.Encoder)
  (phase i64)
  (frame i64)
  (left i64)
  (checksum i64))

;: Either a zlib encoder ready to emit its header or its initialization error.
(defenum EncoderNewResult
  (EncoderNewOk Encoder)
  (EncoderNewErr deflate.EncodeError))

;: Construct a framed encoder and prepare its header and optional dictionary identifier.
(define (zlib-encoder-new
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]
  [preset? : bool]
  [dictionary : (& dictionary bytes)]) : EncoderNewResult
  (let
    [window : i64 options.window-bytes]
    (when
      (or (< window 256) (> window 32768) (!= (bit-and window (- window 1)) 0))
      (return
        (EncoderNewErr (deflate.EncodeError (deflate.InvalidEncodeOptions) 0 0))))
    (match (deflate.encoder-new-with-dictionary options limits dictionary)
      [(deflate.EncoderNewErr error) (EncoderNewErr error)]
      [(deflate.EncoderNewOk raw)
        (let
          [cinfo : i64 0]
          [size : i64 window]
          [flg : i64
            (if preset?
              32
              0)]
          (unless
            (and
              (deflate.encoder-charge! (&mut raw) 8)
              (deflate.encoder-charge!
                (&mut raw)
                (if preset?
                  (byte_buf.bytes-length dictionary)
                  0)))
            (return (EncoderNewErr (deflate.encode-error-copy (& raw.failure)))))
          (while (> size 256)
            (set! cinfo (+ cinfo 1))
            (set! size (shr size 1)))
          (let
            [cmf : i64 (+ (shl cinfo 4) 8)]
            [header : i64 (+ (shl cmf 8) flg)]
            (set! header (+ header (% (- 31 (% header 31)) 31)))
            (set! raw.input-cost 2)
            (if preset?
              (EncoderNewOk
                (Encoder
                  raw
                  0
                  (+ (shl header 32) (adler32.checksum dictionary))
                  6
                  (adler32.initial)))
              (EncoderNewOk (Encoder raw 0 header 2 (adler32.initial))))))])))

;: Construct a zlib encoder. Its advertised window is a power of two in 256..32768.
(define (encoder-new
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]) : EncoderNewResult
  (zlib-encoder-new options limits false (byte_buf.str-as-bytes "")))

;: Include FDICT and Adler-32 of the entire supplied dictionary.
(define (encoder-new-with-dictionary
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]
  [dictionary : (& dictionary bytes)]) : EncoderNewResult
  (zlib-encoder-new options limits true dictionary))

;: Cancel an unfinished member, including during header or trailer output.
(define (encoder-cancel! [state : (&mut state Encoder)]) : unit
  (when
    (and (< state.phase 3) (!= state.raw.phase 3))
    (deflate.encoder-fail! (&mut state.raw) (deflate.EncodeCancelled))))

;: Stream one zlib member. Counts and limits include framing and the entire
;: accepted payload contributes to the trailer. Finish is explicit as for raw.
(define (encoder-step!
  [state : (&mut state Encoder)]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [finish? : bool]) : deflate.EncodeStep
  (let
    [consumed : i64 0]
    [produced : i64 0]
    [capacity : i64 (byte_buf.bytes-mut-length output)]
    (while true
      (when
        (= state.raw.phase 3)
        (return
          (deflate.EncodeStep
            consumed
            produced
            (deflate.EncodeFailed
              (deflate.encode-error-copy (& state.raw.failure))))))
      (cond
        [(= state.phase 3)
          (return (deflate.EncodeStep consumed produced (deflate.EncodeDone)))]
        [(= state.phase 1)
          (let
            [step : deflate.EncodeStep
              (deflate.encoder-step!
                (&mut state.raw)
                input
                (byte_buf.bytes-mut-slice-view
                  output
                  produced
                  (- capacity produced))
                finish?)]
            (set! consumed step.consumed)
            (set! produced (+ produced step.produced))
            (set!
              state.checksum
              (adler32.update
                state.checksum
                (byte_buf.bytes-slice-view input 0 consumed)))
            (match step.status
              [(deflate.EncodeDone)
                (set! state.phase 2)
                (set! state.frame state.checksum)
                (set! state.left 4)]
              [(deflate.EncodeNeedInput)
                (return
                  (deflate.EncodeStep
                    consumed
                    produced
                    (deflate.EncodeNeedInput)))]
              [(deflate.EncodeNeedOutput)
                (return
                  (deflate.EncodeStep
                    consumed
                    produced
                    (deflate.EncodeNeedOutput)))]
              [(deflate.EncodeFailed error)
                (return
                  (deflate.EncodeStep
                    consumed
                    produced
                    (deflate.EncodeFailed error)))]))]
        [(= state.left 0) (set! state.phase (+ state.phase 1))]
        [(= state.raw.total-output state.raw.max-output)
          (deflate.encoder-fail! (&mut state.raw) (deflate.EncodeOutputLimit))]
        [(= produced capacity)
          (return
            (deflate.EncodeStep consumed produced (deflate.EncodeNeedOutput)))]
        [else
          (when
            (deflate.encoder-charge! (&mut state.raw) 1)
            (set! state.left (- state.left 1))
            (byte_buf.bytes-set!
              output
              produced
              (cast (shr state.frame (* 8 state.left)) : u8))
            (set! state.raw.total-output (+ state.raw.total-output 1))
            (set! produced (+ produced 1)))]))
    (deflate.EncodeStep consumed produced (deflate.EncodeDone))))

;: Drive the framed encoder to completion and collect its output within the caller’s limits.
(define (zlib-encode
  [input : (& input bytes)]
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]
  [preset? : bool]
  [dictionary : (& dictionary bytes)]) : deflate.EncodeResult
  (match (zlib-encoder-new options limits preset? dictionary)
    [(EncoderNewErr error) (deflate.EncodeErr error)]
    [(EncoderNewOk state)
      (let
        [out : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 0))]
        [consumed : i64 0]
        (while true
          (let
            [live : i64 out.len]
            [capacity : i64 (array-length out.slots)]
            (set! out.len capacity)
            (let
              [result : deflate.EncodeStep
                (encoder-step!
                  (&mut state)
                  (byte_buf.bytes-slice-view
                    input
                    consumed
                    (- (byte_buf.bytes-length input) consumed))
                  (byte_buf.bytes-mut-slice-view
                    (byte_buf.as-mut-bytes (&mut out))
                    live
                    (- capacity live))
                  true)]
              (set! consumed (+ consumed result.consumed))
              (set! out.len (+ live result.produced))
              (match result.status
                [(deflate.EncodeDone)
                  (return (deflate.EncodeOk (deflate.Encoded out consumed)))]
                [(deflate.EncodeFailed error)
                  (return (deflate.EncodeErr error))]
                [(deflate.EncodeNeedInput)
                  (return
                    (deflate.EncodeErr
                      (deflate.EncodeError
                        (deflate.InvalidEncodeOptions)
                        consumed
                        out.len)))]
                [(deflate.EncodeNeedOutput)
                  (unless
                    (deflate.deflate-grow-output! (&mut out) limits.max-output)
                    (return
                      (deflate.EncodeErr
                        (deflate.EncodeError
                          (deflate.EncodeOutputLimit)
                          consumed
                          out.len))))]))))
        (deflate.EncodeErr
          (deflate.EncodeError (deflate.InvalidEncodeOptions) consumed out.len)))]))

;: Encode one zlib member with empty initial history and an Adler-32 trailer.
(define (encode
  [input : (& input bytes)]
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]) : deflate.EncodeResult
  (zlib-encode input options limits false (byte_buf.str-as-bytes "")))

;: Encode one member with preset history and the Adler-32 identifier of the supplied dictionary.
(define (encode-with-dictionary
  [input : (& input bytes)]
  [options : (& options deflate.EncodeOptions)]
  [limits : (& limits deflate.EncodeLimits)]
  [dictionary : (& dictionary bytes)]) : deflate.EncodeResult
  (zlib-encode input options limits true dictionary))

;: Borrow a raw or zlib encoder for one adapter call. The caller owns its arena.
(defenum EncodeMember
  (:lifetimes state)
  (RawEncodeMember (&mut state deflate.Encoder))
  (ZlibEncodeMember (&mut state Encoder)))

;: A short-I/O checkpoint, completion of one member, or a typed failure.
(defenum EncodeAdapterStatus
  (EncodeAdvanced)
  (EncodeInputNeeded)
  (EncodeOutputNeeded)
  (EncodeMemberDone)
  (EncodeSourceEof)
  (EncodeReaderBlocked)
  (EncodeWriterBlocked)
  (EncodeCanceled)
  (EncodeInvalidStaging)
  (EncodeInvalidReadCount i64)
  (EncodeInvalidWriteCount i64)
  (EncodeReaderFailed i64)
  (EncodeWriterFailed i64)
  (EncodeCodecFailed deflate.EncodeError))

;: Per-call encoder counts and bytes moved by the one optional I/O attempt.
;: Push transfers compressed bytes to the writer, pull fetches source bytes.
(defstruct EncodeAdapterStep
  (consumed i64)
  (produced i64)
  (transferred i64)
  (status EncodeAdapterStatus))

;: Dispatch to the selected encoder and preserve its counts and error offsets.
(define (encode-member-step!
  [member : (EncodeMember state)]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [finish? : bool]) : EncodeAdapterStep
  (let
    [step
      (match member
        [(RawEncodeMember raw) (deflate.encoder-step! raw input output finish?)]
        [(ZlibEncodeMember framed) (encoder-step! framed input output finish?)])]
    (EncodeAdapterStep
      step.consumed
      step.produced
      0
      (match step.status
        [(deflate.EncodeNeedInput) EncodeInputNeeded]
        [(deflate.EncodeNeedOutput) EncodeOutputNeeded]
        [(deflate.EncodeDone) EncodeMemberDone]
        [(deflate.EncodeFailed error) (EncodeCodecFailed error)]))))

;: Push input into a short writer with one caller-owned output staging buffer.
;: Initialize pending to (DecodeRange 0 0). Retry the unconsumed input suffix
;: with the same finish flag. Drain pending bytes before stepping again.
;: Completion requires acceptance of the entire member by the writer.
;: A codec error leaves its produced prefix inspectable in staging.
(define (encode-push!
  [member : (EncodeMember state)]
  [input : (& input bytes)]
  [finish? : bool]
  [staging : (&mut staging bytes)]
  [pending : (&mut pending DecodeRange)]
  [destination : (&mut destination bytes)]
  [write-once : (-> (&mut destination bytes) (& chunk bytes) DecodeWrite)]
  [canceled : bool]) : EncodeAdapterStep
  (let
    [length (byte_buf.bytes-mut-length staging)]
    (when canceled (return (EncodeAdapterStep 0 0 0 EncodeCanceled)))
    (unless
      (and (> length 0) (decode-range-valid? pending length))
      (return (EncodeAdapterStep 0 0 0 EncodeInvalidStaging)))
    (when
      (< pending.start pending.end)
      (return
        (match (write-staged! staging pending destination write-once)
          [(StagedOutput count) (EncodeAdapterStep 0 0 count EncodeAdvanced)]
          [(StagedWriteBlocked) (EncodeAdapterStep 0 0 0 EncodeWriterBlocked)]
          [(StagedWriteFailed code)
            (EncodeAdapterStep 0 0 0 (EncodeWriterFailed code))]
          [(StagedWriteInvalid count)
            (EncodeAdapterStep 0 0 0 (EncodeInvalidWriteCount count))])))
    (let
      [step (encode-member-step! member input staging finish?)]
      (match (& step.status)
        [(EncodeCodecFailed _) step]
        [_
          (if (> step.produced 0)
            (begin
              (set! pending.start 0)
              (set! pending.end step.produced)
              (EncodeAdapterStep step.consumed step.produced 0 EncodeAdvanced))
            step)]))))

;: Pull compressed output from a short reader with one caller-owned input
;: staging buffer. Start with (DecodeInput (DecodeRange 0 0) false).
;: EOF is latched at the end of staged input and makes subsequent steps
;: finish the member. Take the produced prefix before the next call.
(define (encode-pull!
  [member : (EncodeMember state)]
  [staging : (&mut staging bytes)]
  [source : (&mut source DecodeInput)]
  [output : (&mut output bytes)]
  [reader-input : (& reader-input bytes)]
  [read-once : (-> (& reader-input bytes) (&mut chunk bytes) DecodeRead)]
  [canceled : bool]) : EncodeAdapterStep
  (let
    [length (byte_buf.bytes-mut-length staging)]
    (when canceled (return (EncodeAdapterStep 0 0 0 EncodeCanceled)))
    (unless
      (and (> length 0) (decode-range-valid? (& source.range) length))
      (return (EncodeAdapterStep 0 0 0 EncodeInvalidStaging)))
    (when
      (= (byte_buf.bytes-mut-length output) 0)
      (return (EncodeAdapterStep 0 0 0 EncodeOutputNeeded)))
    (let
      [step
        (encode-member-step!
          member
          (byte_buf.bytes-slice-view
            staging
            source.range.start
            (- source.range.end source.range.start))
          output
          source.eof)]
      (set! source.range.start (+ source.range.start step.consumed))
      (match (& step.status)
        [(EncodeInputNeeded)
          (match (read-staged! staging source reader-input read-once)
            [(StagedInput count)
              (EncodeAdapterStep
                step.consumed
                step.produced
                count
                EncodeAdvanced)]
            [(StagedEof)
              (EncodeAdapterStep step.consumed step.produced 0 EncodeSourceEof)]
            [(StagedReadBlocked)
              (EncodeAdapterStep
                step.consumed
                step.produced
                0
                EncodeReaderBlocked)]
            [(StagedReadFailed code)
              (EncodeAdapterStep
                step.consumed
                step.produced
                0
                (EncodeReaderFailed code))]
            [(StagedReadInvalid count)
              (EncodeAdapterStep
                step.consumed
                step.produced
                0
                (EncodeInvalidReadCount count))])]
        [_ step]))))