;# Bounded incremental raw DEFLATE encoding and decoding (RFC 1951).
;#
;# `decoder-new` validates caller limits before initializing fixed workspace
;# and allocating a bounded history ring. `step!` borrows input/output for the
;# call, reports exact consumed/produced counts, and never allocates. `decode`
;# is a bounded convenience loop over that engine. No zlib framing is implied.
;#
;# Usage: `(import stdlib.compress.deflate)`. Create bounded defaults with
;# `default-limits`, pass `(& limits)` to `decoder-new` or `decode`, and handle
;# the typed result. `DeflateDecoded.consumed` preserves a container suffix.
;# Containers such as zlib account framing and preset history with `decoder-prime!`.
;# Fixed alphabets use RFC constants; their 1054-unit preparation charge occurs
;# once per decoder. All byte/bit charges remain independent of chunk splitting.
;# `encoder-new` and `encoder-step!` produce stored, fixed or dynamic blocks.
;# Encoding uses deterministic block sizes, bounded search and explicit finish.
;# `encode` drives the same state as the step API. See `docs/deflate.md`.
(import stdlib.byte_buf)
(import stdlib.iterator)

;: Stable decoding and resource failure categories.
(defenum DeflateErrorKind
  (InvalidLimits)
  (InvalidState)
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

;: A failure at cumulative accepted-input and emitted-output byte counts.
(defstruct DeflateError
  (kind DeflateErrorKind)
  (input i64)
  (output i64))

;: Cumulative limits. Ratio zero permits only `startup-bytes` output.
(defstruct DeflateLimits
  (max-input i64)
  (max-output i64)
  (window-bytes i64)
  (max-work i64)
  (ratio i64)
  (startup-bytes i64))

;: Conservative defaults: 64 MiB input, 256 MiB output, full history.
;: Ratio 1024/startup 1024 deliberately reject legitimate streams near the
;: roughly 1032:1 DEFLATE maximum with RatioLimit and byte offsets. Trusted or
;: highly compressible data (including Git packs) needs an explicit higher ratio.
(define (default-limits) : DeflateLimits
  (DeflateLimits 67108864 268435456 32768 2147483647 1024 1024))

;: Whether all limit fields are representable nonnegative bounds.
(define (limits-valid? [limits : (& limits DeflateLimits)]) : bool
  (and
    (>= limits.max-input 0)
    (>= limits.max-output 0)
    (>= limits.window-bytes 0)
    (<= limits.window-bytes 32768)
    (>= limits.max-work 0)
    (>= limits.ratio 0)
    (>= limits.startup-bytes 0)))

;: Owning resumable state. Public fields are checked; do not mutate them.
;: Phases 0..16 are active, 17 is Done, and 18 is a sticky failure.
(defstruct Decoder
  (limits DeflateLimits)
  (phase i64)
  (final bool)
  (fixed bool)
  (fixed-charged bool)
  (bits i64)
  (bit-count i64)
  (field-value i64)
  (field-read i64)
  (symbol-code i64)
  (symbol-length i64)
  (symbol-first i64)
  (symbol-index i64)
  (literal-count i64)
  (distance-count i64)
  (code-count i64)
  (length-index i64)
  (repeat-value i64)
  (repeat-base i64)
  (repeat-extra i64)
  (pending-value i64)
  (pending-length i64)
  (pending-distance i64)
  (after-literal i64)
  (stored-left i64)
  (total-input i64)
  (total-output i64)
  (work i64)
  (history-position i64)
  (preset i64)
  (history byte_buf.ByteBuf)
  (lengths (Array i64 318))
  (offsets (Array i64 16))
  (tree-counts (Array i64 48))
  (tree-symbols (Array i64 339))
  (failure DeflateError))

;: Construction result, including invalid limits or insufficient initial work.
(defenum DeflateNewResult
  (DeflateNewOk Decoder)
  (DeflateNewErr DeflateError))

;: Reset result; a rejected reset leaves the decoder unchanged.
(defenum DeflateResetResult
  (DeflateResetOk)
  (DeflateResetErr DeflateError))

;: Outcome of an incremental call. A terminal outcome is repeated unchanged.
(defenum DeflateStatus
  (NeedInput)
  (NeedOutput)
  (Done)
  (Error DeflateError))

;: Per-call counts, including partial progress before an error.
(defstruct DeflateStep
  (consumed i64)
  (produced i64)
  (status DeflateStatus))

;: An owned result and the length of its compressed member, excluding suffixes.
(defstruct DeflateDecoded
  (bytes byte_buf.ByteBuf)
  (consumed i64))

;: One-shot decoding result.
(defenum DeflateDecodeResult
  (DeflateDecodeOk DeflateDecoded)
  (DeflateDecodeErr DeflateError))

;: Per-call positions. No chunk or raw pointer is stored here.
(defstruct DeflateCursor
  (input i64)
  (output i64))

;: The constructor's checks, made before any allocation: invalid limits, then
;: too little work for the initial charge.
(define (deflate-limits-check [limits : (& limits DeflateLimits)]) : DeflateResetResult
  (cond
    [(not (limits-valid? limits))
      (DeflateResetErr (DeflateError (InvalidLimits) 0 0))]
    [(< limits.max-work (+ 721 limits.window-bytes))
      (DeflateResetErr (DeflateError (WorkLimit) 0 0))]
    [else (DeflateResetOk)]))

;: Fresh workspace for `limits` around the existing history, whose capacity is
;: `limits.window-bytes`. Initial work is 721 integer workspace cells plus the
;: history byte capacity. Old history bytes stay but are unreachable: a
;: distance may reach only bytes this member has written or preset.
(define (deflate-start!
  [state : (&mut state Decoder)]
  [limits : (& limits DeflateLimits)]) : unit
  (set!
    state.limits
    (DeflateLimits
      limits.max-input
      limits.max-output
      limits.window-bytes
      limits.max-work
      limits.ratio
      limits.startup-bytes))
  (set! state.phase 0)
  (set! state.final false)
  (set! state.fixed false)
  (set! state.fixed-charged false)
  (set! state.bits 0)
  (set! state.bit-count 0)
  (set! state.field-value 0)
  (set! state.field-read 0)
  (set! state.symbol-code 0)
  (set! state.symbol-length 1)
  (set! state.symbol-first 0)
  (set! state.symbol-index 0)
  (set! state.literal-count 257)
  (set! state.distance-count 1)
  (set! state.code-count 4)
  (set! state.length-index 0)
  (set! state.repeat-value 0)
  (set! state.repeat-base 0)
  (set! state.repeat-extra 0)
  (set! state.pending-value 0)
  (set! state.pending-length 0)
  (set! state.pending-distance 0)
  (set! state.after-literal 11)
  (set! state.stored-left 0)
  (set! state.total-input 0)
  (set! state.total-output 0)
  (set! state.work (+ 721 limits.window-bytes))
  (set! state.history-position 0)
  (set! state.preset 0)
  (set! state.lengths (make-array i64 318))
  (set! state.offsets (make-array i64 16))
  (set! state.tree-counts (make-array i64 48))
  (set! state.tree-symbols (make-array i64 339))
  (set! state.failure (DeflateError (InvalidState) 0 0)))

;: Construct fixed workspace after validating limits and its initial work cost.
(define (decoder-new [limits : (& limits DeflateLimits)]) : DeflateNewResult
  (match (deflate-limits-check limits)
    [(DeflateResetErr error) (DeflateNewErr error)]
    [(DeflateResetOk)
      (let
        [state : Decoder (array-ref (make-array Decoder 1) 0)]
        (set!
          state.history
          (byte_buf.from-array (__tl_make-array u8 limits.window-bytes)))
        (deflate-start! (&mut state) limits)
        (DeflateNewOk state))]))

;: Prepare a decoder that reported `Done` for the next member under that
;: member's limits, as `decoder-new` would, but reusing the history allocation:
;: the window must equal the current one. A rejection changes nothing.
(define (decoder-reset!
  [state : (&mut state Decoder)]
  [limits : (& limits DeflateLimits)]) : DeflateResetResult
  (cond
    [(not (and (deflate-state-valid? state) (= state.phase 17)))
      (DeflateResetErr
        (DeflateError (InvalidState) state.total-input state.total-output))]
    [(and
        (limits-valid? limits)
        (!= limits.window-bytes state.limits.window-bytes))
      (DeflateResetErr (DeflateError (InvalidLimits) 0 0))]
    [else
      (let
        [checked : DeflateResetResult (deflate-limits-check limits)]
        (match checked
          [(DeflateResetOk) (deflate-start! state limits)]
          [(DeflateResetErr _) unit])
        checked)]))

;: Copy a failure without retaining any caller storage.
(define (deflate-error-copy [error : (& error DeflateError)]) : DeflateError
  (match error
    [(DeflateError kind input output) (DeflateError kind input output)]))

;: Enter the sticky failed phase.
(define (deflate-fail! [state : (&mut state Decoder)] [kind : DeflateErrorKind]) : unit
  (set! state.phase 18)
  (set! state.failure (DeflateError kind state.total-input state.total-output)))

;: Check public state shapes and bounded scalar ranges before an active call.
(define (deflate-state-valid? [state : (& state Decoder)]) : bool
  (and
    (limits-valid? (& state.limits))
    (>= state.phase 0)
    (<= state.phase 18)
    (or (not state.fixed) state.fixed-charged)
    (>= state.bits 0)
    (<= state.bits 255)
    (>= state.bit-count 0)
    (<= state.bit-count 8)
    (< state.bits (shl 1 state.bit-count))
    (>= state.field-read 0)
    (<= state.field-read 16)
    (>= state.field-value 0)
    (< state.field-value (shl 1 state.field-read))
    (>= state.symbol-length 1)
    (<= state.symbol-length 16)
    (>= state.symbol-code 0)
    (<= state.symbol-code 65535)
    (>= state.symbol-first 0)
    (<= state.symbol-first 65536)
    (>= state.symbol-index 0)
    (<= state.symbol-index 288)
    (>= state.literal-count 257)
    (<= state.literal-count 286)
    (>= state.distance-count 1)
    (<= state.distance-count 32)
    (>= state.code-count 4)
    (<= state.code-count 19)
    (>= state.length-index 0)
    (<= state.length-index 318)
    (>= state.repeat-value 0)
    (<= state.repeat-value 15)
    (>= state.repeat-base 0)
    (<= state.repeat-base 138)
    (>= state.repeat-extra 0)
    (<= state.repeat-extra 13)
    (>= state.pending-value 0)
    (<= state.pending-value 258)
    (>= state.pending-length 0)
    (<= state.pending-length 258)
    (>= state.pending-distance 0)
    (<= state.pending-distance 32768)
    (or (= state.after-literal 4) (= state.after-literal 11))
    (>= state.stored-left 0)
    (<= state.stored-left 65535)
    (>= state.total-input 0)
    (<= state.total-input state.limits.max-input)
    (>= state.total-output 0)
    (<= state.total-output state.limits.max-output)
    (>= state.work 0)
    (<= state.work state.limits.max-work)
    (= (byte_buf.capacity (& state.history)) state.limits.window-bytes)
    (>= state.history-position 0)
    (if (= state.limits.window-bytes 0)
      (= state.history-position 0)
      (< state.history-position state.limits.window-bytes))
    (>= state.preset 0)
    (<= state.preset state.limits.window-bytes)
    (= (array-length state.lengths) 318)
    (= (array-length state.offsets) 16)
    (= state.history.len state.limits.window-bytes)
    (or (!= state.phase 8) (<= state.length-index state.code-count))
    (or
      (and (!= state.phase 9) (!= state.phase 10))
      (<= state.length-index (+ state.literal-count state.distance-count)))
    (or (!= state.phase 15) (<= state.pending-value 255))
    (or
      (and
        (!= state.phase 12)
        (!= state.phase 13)
        (!= state.phase 14)
        (!= state.phase 16))
      (and (>= state.pending-length 3) (<= state.pending-length 258))
      (and (= state.phase 16) (> state.pending-length 0)))
    (or
      (!= state.phase 16)
      (and
        (> state.pending-distance 0)
        (<= (- state.pending-distance state.preset) state.total-output)
        (<= state.pending-distance state.limits.window-bytes)))))

;: Charge deterministic semantic work with subtraction-based overflow checks.
(define (deflate-charge! [state : (&mut state Decoder)] [units : i64]) : bool
  (cond
    [(or (< units 0) (< state.work 0) (> state.work state.limits.max-work))
      (deflate-fail! state (InvalidState))
      false]
    [(> units (- 9223372036854775807 state.work))
      (deflate-fail! state (Overflow))
      false]
    [(> units (- state.limits.max-work state.work))
      (deflate-fail! state (WorkLimit))
      false]
    [else
      (set! state.work (+ state.work units))
      true]))

;: Read one necessary bit, returning -1 for suspension or a sticky error.
(define (deflate-bit!
  [state : (&mut state Decoder)]
  [input : (& input bytes)]
  [cursor : (&mut cursor DeflateCursor)]) : i64
  (when
    (or
      (< cursor.input 0)
      (> cursor.input (byte_buf.bytes-length input))
      (< state.bit-count 0)
      (> state.bit-count 8)
      (< state.bits 0)
      (>= state.bits (shl 1 state.bit-count))
      (< state.total-input 0)
      (> state.total-input state.limits.max-input))
    (deflate-fail! state (InvalidState))
    (return -1))
  (when
    (= state.bit-count 0)
    (when (= cursor.input (byte_buf.bytes-length input)) (return -1))
    (when
      (= state.total-input 9223372036854775807)
      (deflate-fail! state (Overflow))
      (return -1))
    (when
      (= state.total-input state.limits.max-input)
      (deflate-fail! state (InputLimit))
      (return -1))
    (unless (deflate-charge! state 1) (return -1))
    (set! state.bits (cast (byte_buf.bytes-ref input cursor.input) : i64))
    (set! state.bit-count 8)
    (set! cursor.input (+ cursor.input 1))
    (set! state.total-input (+ state.total-input 1)))
  (unless (deflate-charge! state 1) (return -1))
  (let
    [bit : i64 (bit-and state.bits 1)]
    (set! state.bits (shr state.bits 1))
    (set! state.bit-count (- state.bit-count 1))
    bit))

;: Resume a little-endian scalar field of at most 16 bits.
(define (deflate-field!
  [state : (&mut state Decoder)]
  [input : (& input bytes)]
  [cursor : (&mut cursor DeflateCursor)]
  [width : i64]) : i64
  (when
    (or
      (< width 0)
      (> width 16)
      (< state.field-read 0)
      (> state.field-read width)
      (< state.field-value 0)
      (>= state.field-value (shl 1 state.field-read)))
    (deflate-fail! state (InvalidState))
    (return -1))
  (while (< state.field-read width)
    (let
      [bit : i64 (deflate-bit! state input cursor)]
      (when (< bit 0) (return -1))
      (set!
        state.field-value
        (bit-or state.field-value (shl bit state.field-read)))
      (set! state.field-read (+ state.field-read 1))))
  (let
    [value : i64 state.field-value]
    (set! state.field-read 0)
    (set! state.field-value 0)
    value))

;: Build a canonical table; each count segment stores its maximum length at
;: index zero. Mode 0 requires completeness, 1 allows a single
;: one-bit symbol, and 2 also permits the empty distance alphabet.
;: Every array and index is checked even for a direct call with forged data.
(define (deflate-build-tree!
  [counts : (&mut counts (Array i64 48))]
  [symbols : (&mut symbols (Array i64 339))]
  [lengths : (& lengths (Array i64 318))]
  [start : i64]
  [count : i64]
  [alphabet : i64]
  [mode : i64]
  [offsets : (&mut offsets (Array i64 16))]) : bool
  (when
    (or
      (< alphabet 0)
      (> alphabet 2)
      (< start 0)
      (> start 318)
      (< count 1)
      (> count (- 318 start))
      (< mode 0)
      (> mode 2))
    (return false))
  (let
    [count-start : i64 (* alphabet 16)]
    [maximum : i64 0]
    [symbol-start : i64
      (cond [(= alphabet 0) 0] [(= alphabet 1) 288] [else 320])]
    [capacity : i64 (cond [(= alphabet 0) 288] [(= alphabet 1) 32] [else 19])]
    (when (> count capacity) (return false))
    (for [index (iterator.range 0 16)]
      (set! (array-ref counts (+ count-start index)) 0)
      (set! (array-ref offsets index) 0))
    (for [index (iterator.range 0 count)]
      (let
        [length : i64 (array-ref lengths (+ start index))]
        (when (or (< length 0) (> length 15)) (return false))
        (when (> length maximum) (set! maximum length))
        (set!
          (array-ref counts (+ count-start length))
          (+ (array-ref counts (+ count-start length)) 1))))
    (let
      [nonzero : i64 (- count (array-ref counts count-start))]
      [left : i64 1]
      (for [length (iterator.range 1 16)]
        (set! left (- (* left 2) (array-ref counts (+ count-start length))))
        (when (< left 0) (return false)))
      (when
        (and
          (!= left 0)
          (not (and (= mode 2) (= nonzero 0)))
          (not
            (and
              (> mode 0)
              (= nonzero 1)
              (= (array-ref counts (+ count-start 1)) 1))))
        (return false))
      (for [length (iterator.range 1 15)]
        (set!
          (array-ref offsets (+ length 1))
          (+
            (array-ref offsets length)
            (array-ref counts (+ count-start length)))))
      (for [symbol (iterator.range 0 count)]
        (let
          [length : i64 (array-ref lengths (+ start symbol))]
          (when
            (> length 0)
            (let
              [index : i64 (array-ref offsets length)]
              (when (or (< index 0) (>= index capacity)) (return false))
              (set! (array-ref symbols (+ symbol-start index)) symbol)
              (set! (array-ref offsets length) (+ index 1))))))
      (set! (array-ref counts count-start) maximum)
      true)))

;: Reset the resumable canonical symbol cursor.
(define (deflate-symbol-reset! [state : (&mut state Decoder)]) : unit
  (set! state.symbol-code 0)
  (set! state.symbol-length 1)
  (set! state.symbol-first 0)
  (set! state.symbol-index 0))

;: Return one checked canonical symbol, or -1 on suspension/failure.
;: Select 0 for literal/length, 1 for distance, or 2 for code lengths.
(define (deflate-symbol!
  [state : (&mut state Decoder)]
  [input : (& input bytes)]
  [cursor : (&mut cursor DeflateCursor)]
  [alphabet : i64]) : i64
  (when
    (or (< alphabet 0) (> alphabet 2))
    (deflate-fail! state (InvalidState))
    (return -1))
  (let
    [fixed : bool (and state.fixed (< alphabet 2))]
    [maximum : i64
      (if fixed
        (if (= alphabet 0)
          9
          5)
        (array-ref state.tree-counts (* alphabet 16)))]
    (when
      (or (< maximum 0) (> maximum 15))
      (deflate-fail! state (InvalidState))
      (return -1))
    (when (= maximum 0) (deflate-fail! state (InvalidCode)) (return -1))
    (while (<= state.symbol-length maximum)
      (when
        (or
          (< state.symbol-length 1)
          (< state.symbol-code 0)
          (> state.symbol-code 32767)
          (< state.symbol-first 0)
          (> state.symbol-first 32768)
          (< state.symbol-index 0)
          (> state.symbol-index 288))
        (deflate-fail! state (InvalidState))
        (return -1))
      (let
        [bit : i64 (deflate-bit! state input cursor)]
        (when (< bit 0) (return -1))
        (set! state.symbol-code (bit-or (shl state.symbol-code 1) bit)))
      (let
        [length : i64 state.symbol-length]
        [count : i64
          (if fixed
            (if (= alphabet 1)
              (if (= length 5)
                32
                0)
              (cond
                [(= length 7) 24]
                [(= length 8) 152]
                [(= length 9) 112]
                [else 0]))
            (array-ref state.tree-counts (+ (* alphabet 16) length)))]
        [offset : i64 (- state.symbol-code state.symbol-first)]
        (when
          (or (< count 0) (> count 288))
          (deflate-fail! state (InvalidState))
          (return -1))
        (when
          (and (>= offset 0) (< offset count))
          (let
            [index : i64 (+ state.symbol-index offset)]
            [capacity : i64
              (cond [(= alphabet 0) 288] [(= alphabet 1) 32] [else 19])]
            [base : i64
              (cond [(= alphabet 0) 0] [(= alphabet 1) 288] [else 320])]
            [symbol : i64
              (if (and (>= index 0) (< index capacity))
                (if fixed
                  (if (= alphabet 1)
                    index
                    (cond
                      [(< index 24) (+ index 256)]
                      [(< index 168) (- index 24)]
                      [(< index 176) (+ index 112)]
                      [else (- index 32)]))
                  (array-ref state.tree-symbols (+ base index)))
                -1)]
            (when
              (or (< symbol 0) (>= symbol capacity))
              (deflate-fail! state (InvalidState))
              (return -1))
            (deflate-symbol-reset! state)
            (return symbol)))
        (set! state.symbol-index (+ state.symbol-index count))
        (set! state.symbol-first (* (+ state.symbol-first count) 2))
        (set! state.symbol-length (+ state.symbol-length 1))))
    (deflate-fail! state (InvalidCode))
    -1))

;: Check a cumulative output count against the ratio without multiplication.
(define (deflate-ratio-allows?
  [limits : (& limits DeflateLimits)]
  [input : i64]
  [output : i64]) : bool
  (and
    (limits-valid? limits)
    (>= input 0)
    (>= output 0)
    (or
      (<= output limits.startup-bytes)
      (and
        (> limits.ratio 0)
        (<= (+ 1 (/ (- (- output limits.startup-bytes) 1) limits.ratio)) input)))))

;: Emit one byte after checking all bounds. False means output suspension or
;: a sticky failure; neither case emits or charges the byte.
(define (deflate-emit!
  [state : (&mut state Decoder)]
  [output : (&mut output bytes)]
  [cursor : (&mut cursor DeflateCursor)]
  [value : i64]) : bool
  (when
    (or
      (< value 0)
      (> value 255)
      (< cursor.output 0)
      (> cursor.output (byte_buf.bytes-mut-length output))
      (< state.total-output 0)
      (> state.total-output state.limits.max-output)
      (< state.limits.window-bytes 0)
      (> state.limits.window-bytes 32768)
      (!= (byte_buf.capacity (& state.history)) state.limits.window-bytes)
      (!= state.history.len state.limits.window-bytes)
      (< state.history-position 0)
      (if (= state.limits.window-bytes 0)
        (!= state.history-position 0)
        (>= state.history-position state.limits.window-bytes)))
    (deflate-fail! state (InvalidState))
    (return false))
  (when
    (= state.total-output 9223372036854775807)
    (deflate-fail! state (Overflow))
    (return false))
  (when
    (= state.total-output state.limits.max-output)
    (deflate-fail! state (OutputLimit))
    (return false))
  (unless
    (deflate-ratio-allows?
      (& state.limits)
      state.total-input
      (+ state.total-output 1))
    (deflate-fail! state (RatioLimit))
    (return false))
  (when
    (or (< state.work 0) (>= state.work state.limits.max-work))
    (deflate-fail! state (WorkLimit))
    (return false))
  (when (= cursor.output (byte_buf.bytes-mut-length output)) (return false))
  (unless (deflate-charge! state 1) (return false))
  (deflate-write-byte! state output cursor value)
  true)

;: Return a per-call sticky failure, or a pending-output result.
(define (deflate-output-stop
  [state : (& state Decoder)]
  [cursor : (& cursor DeflateCursor)]) : DeflateStep
  (DeflateStep
    cursor.input
    cursor.output
    (if (= state.phase 18)
      (Error (deflate-error-copy (& state.failure)))
      (NeedOutput))))

;: Suspend for input, interpreting explicit EOF only when another byte is needed.
(define (deflate-input-stop!
  [state : (&mut state Decoder)]
  [cursor : (& cursor DeflateCursor)]
  [eof : bool]) : DeflateStep
  (when (and (!= state.phase 18) eof) (deflate-fail! state (Truncated)))
  (DeflateStep
    cursor.input
    cursor.output
    (if (= state.phase 18)
      (Error (deflate-error-copy (& state.failure)))
      (NeedInput))))

;: Advance to the next block or discard only final-byte padding on completion.
(define (deflate-finish-block! [state : (&mut state Decoder)]) : unit
  (if state.final
    (begin
      (set! state.phase 17)
      (set! state.bits 0)
      (set! state.bit-count 0))
    (set! state.phase 0)))

;: The mandated dynamic code-length alphabet permutation.
(define (deflate-code-order [index : i64]) : i64
  (cond
    [(= index 0) 16]
    [(= index 1) 17]
    [(= index 2) 18]
    [(= index 3) 0]
    [(= index 4) 8]
    [(= index 5) 7]
    [(= index 6) 9]
    [(= index 7) 6]
    [(= index 8) 10]
    [(= index 9) 5]
    [(= index 10) 11]
    [(= index 11) 4]
    [(= index 12) 12]
    [(= index 13) 3]
    [(= index 14) 13]
    [(= index 15) 2]
    [(= index 16) 14]
    [(= index 17) 1]
    [else 15]))

;: Select immutable RFC fixed alphabets. Their constant representation needs
;: no workspace rebuild, including after a dynamic block. Charge at most once.
(define (deflate-fixed! [state : (&mut state Decoder)]) : bool
  (unless
    (deflate-state-valid? state)
    (deflate-fail! state (InvalidState))
    (return false))
  (unless
    state.fixed-charged
    (unless (deflate-charge! state 1054) (return false))
    (set! state.fixed-charged true))
  (set! state.fixed true)
  true)

;: Build the dynamic code-length alphabet after its last field.
(define (deflate-build-code! [state : (&mut state Decoder)]) : bool
  (unless
    (deflate-state-valid? state)
    (deflate-fail! state (InvalidState))
    (return false))
  (unless (deflate-charge! state 85) (return false))
  (unless
    (deflate-build-tree!
      (&mut state.tree-counts)
      (&mut state.tree-symbols)
      (& state.lengths)
      0
      19
      2
      0
      (&mut state.offsets))
    (deflate-fail! state (MalformedTree))
    (return false))
  (deflate-symbol-reset! state)
  (set! state.length-index 0)
  (set! state.phase 9)
  true)

;: Build dynamic literal and distance tables after the combined length sequence.
(define (deflate-build-alphabets! [state : (&mut state Decoder)]) : bool
  (unless
    (deflate-state-valid? state)
    (deflate-fail! state (InvalidState))
    (return false))
  (when
    (= (array-ref state.lengths 256) 0)
    (deflate-fail! state (MalformedTree))
    (return false))
  (unless
    (deflate-charge!
      state
      (+ 94 (* 2 (+ state.literal-count state.distance-count))))
    (return false))
  (unless
    (and
      (deflate-build-tree!
        (&mut state.tree-counts)
        (&mut state.tree-symbols)
        (& state.lengths)
        0
        state.literal-count
        0
        1
        (&mut state.offsets))
      (deflate-build-tree!
        (&mut state.tree-counts)
        (&mut state.tree-symbols)
        (& state.lengths)
        state.literal-count
        state.distance-count
        1
        2
        (&mut state.offsets)))
    (deflate-fail! state (MalformedTree))
    (return false))
  (deflate-symbol-reset! state)
  (set! state.phase 11)
  true)

;: Set the base and extra-bit width for a checked length symbol.
(define (deflate-length! [state : (&mut state Decoder)] [symbol : i64]) : unit
  (cond
    [(or (< symbol 257) (> symbol 287)) (deflate-fail! state (InvalidState))]
    [(> symbol 285) (deflate-fail! state (ReservedEncoding))]
    [(= symbol 285)
      (set! state.pending-length 258)
      (set! state.repeat-extra 0)
      (set! state.phase 12)]
    [(< symbol 265)
      (set! state.pending-length (- symbol 254))
      (set! state.repeat-extra 0)
      (set! state.phase 12)]
    [else
      (let
        [extra : i64 (+ 1 (/ (- symbol 265) 4))]
        [base : i64 (+ 3 (shl (+ 4 (% (- symbol 265) 4)) extra))]
        (set! state.pending-length base)
        (set! state.repeat-extra extra)
        (set! state.phase 12))]))

;: Set the base and extra-bit width for a checked distance symbol.
(define (deflate-distance! [state : (&mut state Decoder)] [symbol : i64]) : unit
  (cond
    [(or (< symbol 0) (> symbol 31)) (deflate-fail! state (InvalidState))]
    [(> symbol 29) (deflate-fail! state (ReservedEncoding))]
    [(< symbol 4)
      (set! state.pending-distance (+ symbol 1))
      (set! state.repeat-extra 0)
      (set! state.phase 14)]
    [else
      (let
        [extra : i64 (- (/ symbol 2) 1)]
        [base : i64 (+ 1 (shl (+ 2 (% symbol 2)) extra))]
        (set! state.pending-distance base)
        (set! state.repeat-extra extra)
        (set! state.phase 14))]))

;: Prepare a fresh decoder for a containing format before its first step.
;: `prefix` container bytes already accepted, such as a zlib header, count
;: toward max-input, ratio credit and work. The last window-bytes of
;: `dictionary` become history that references may reach (RFC 1950 preset
;: dictionaries). Charges one unit per prefix and dictionary byte, all or
;: nothing. Returns false without change unless fresh, or false with a sticky
;: limit failure that leaves the counters unchanged and reports the prefix
;: bytes within max-input as its input position.
(define (decoder-prime!
  [state : (&mut state Decoder)]
  [prefix : i64]
  [dictionary : (& dictionary bytes)]) : bool
  (unless
    (and
      (deflate-state-valid? state)
      (= state.phase 0)
      (= state.total-input 0)
      (= state.total-output 0)
      (= state.bit-count 0)
      (= state.field-read 0)
      (= state.preset 0)
      (= state.history-position 0)
      (>= prefix 0))
    (return false))
  (when
    (> prefix state.limits.max-input)
    (deflate-fail! state (InputLimit))
    (set! state.failure.input state.limits.max-input)
    (return false))
  (let
    [length : i64 (byte_buf.bytes-length dictionary)]
    [kept : i64
      (if (< length state.limits.window-bytes)
        length
        state.limits.window-bytes)]
    (when
      (> length (- 9223372036854775807 prefix))
      (deflate-fail! state (Overflow))
      (set! state.failure.input prefix)
      (return false))
    (unless
      (deflate-charge! state (+ prefix length))
      (set! state.failure.input prefix)
      (return false))
    (set! state.total-input prefix)
    (for [index (iterator.range 0 kept)]
      (set!
        (array-ref state.history.slots index)
        (byte_buf.bytes-ref dictionary (+ (- length kept) index))))
    (set! state.preset kept)
    (set!
      state.history-position
      (if (= kept state.limits.window-bytes)
        0
        kept))
    true))

;: Saturate ratio credit at max-output without overflowing either operation.
;: Called only after validating limits and nonnegative input.
(define (deflate-output-ceiling
  [limits : (& limits DeflateLimits)]
  [input : i64]) : i64
  (when
    (or
      (< limits.max-output 0)
      (< limits.startup-bytes 0)
      (< limits.ratio 0)
      (< input 0))
    (return 0))
  (when (>= limits.startup-bytes limits.max-output) (return limits.max-output))
  (let
    [remaining : i64 (- limits.max-output limits.startup-bytes)]
    (if (and (> limits.ratio 0) (> input (/ remaining limits.ratio)))
      limits.max-output
      (+ limits.startup-bytes (* limits.ratio input)))))

;: Write checked storage and advance byte positions. The caller accounts work
;: and establishes output credit before invoking this storage-only operation.
(define (deflate-write-byte!
  [state : (&mut state Decoder)]
  [output : (&mut output bytes)]
  [cursor : (&mut cursor DeflateCursor)]
  [value : i64]) : unit
  (byte_buf.bytes-set! output cursor.output (cast value : u8))
  (set! cursor.output (+ cursor.output 1))
  (set! state.total-output (+ state.total-output 1))
  (when
    (> state.limits.window-bytes 0)
    (set!
      (array-ref state.history.slots state.history-position)
      (cast value : u8))
    (set! state.history-position (+ state.history-position 1))
    (when
      (= state.history-position state.limits.window-bytes)
      (set! state.history-position 0))))

;: Bound a match run by remaining output, ratio credit, work and chunk space.
(define (deflate-run-size
  [state : (& state Decoder)]
  [output : (& output bytes)]
  [cursor : (& cursor DeflateCursor)]
  [ceiling : i64]) : i64
  (let
    [count : i64 state.pending-length]
    [space : i64 (- (byte_buf.bytes-length output) cursor.output)]
    [credit : i64 (- ceiling state.total-output)]
    [work : i64 (- state.limits.max-work state.work)]
    (when (< space count) (set! count space))
    (when (< credit count) (set! count credit))
    (when (< work count) (set! count work))
    count))

;: Copy forward through the ring, so distance-one overlap and wrap use bytes
;: just written. Count and scalar state are bounded by the step caller.
(define (deflate-match-run!
  [state : (&mut state Decoder)]
  [output : (&mut output bytes)]
  [cursor : (&mut cursor DeflateCursor)]
  [count : i64]) : unit
  (let
    [source : i64 (- state.history-position state.pending-distance)]
    [destination : i64 state.history-position]
    [position : i64 cursor.output]
    (set! state.work (+ state.work count))
    (when (< source 0) (set! source (+ source state.limits.window-bytes)))
    (for [index (iterator.range 0 count)]
      (let
        [value : u8 (array-ref state.history.slots source)]
        (byte_buf.bytes-set! output (+ position index) value)
        (set! (array-ref state.history.slots destination) value))
      (set! source (+ source 1))
      (set! destination (+ destination 1))
      (when (= source state.limits.window-bytes) (set! source 0))
      (when (= destination state.limits.window-bytes) (set! destination 0)))
    (set! state.history-position destination)
    (set! cursor.output (+ position count))
    (set! state.total-output (+ state.total-output count))))

;: Whole stored bytes pay the original 1 input + 8 bit + 1 output units.
;: Leave every boundary byte to the scalar path, including a partial field.
(define (deflate-stored-run!
  [state : (&mut state Decoder)]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [cursor : (&mut cursor DeflateCursor)]) : i64
  (when (or (!= state.bit-count 0) (!= state.field-read 0)) (return 0))
  (let
    [count : i64 state.stored-left]
    [available : i64 (- (byte_buf.bytes-length input) cursor.input)]
    [space : i64 (- (byte_buf.bytes-mut-length output) cursor.output)]
    [input-credit : i64 (- state.limits.max-input state.total-input)]
    [output-credit : i64 (- state.limits.max-output state.total-output)]
    [work-credit : i64 (/ (- state.limits.max-work state.work) 10)]
    (when (< available count) (set! count available))
    (when (< space count) (set! count space))
    (when (< input-credit count) (set! count input-credit))
    (when (< output-credit count) (set! count output-credit))
    (when (< work-credit count) (set! count work-credit))
    (when (<= count 0) (return 0))
    (if (= state.limits.ratio 0)
      (let
        [credit : i64 (- state.limits.startup-bytes state.total-output)]
        (when (< credit count) (set! count credit)))
      ;; For ratio >= 1, credit never decreases while stored bytes are copied.
      (when
        (>=
          state.total-output
          (deflate-output-ceiling (& state.limits) (+ state.total-input 1)))
        (return 0)))
    (when (<= count 0) (return 0))
    (set! state.work (+ state.work (* count 10)))
    (for [index (iterator.range 0 count)]
      (deflate-write-byte!
        state
        output
        cursor
        (cast (byte_buf.bytes-ref input (+ cursor.input index)) : i64)))
    (set! cursor.input (+ cursor.input count))
    (set! state.total-input (+ state.total-input count))
    (set! state.stored-left (- state.stored-left count))
    count))

;: Decode as far as caller chunks permit, without retaining a chunk borrow.
;: EOF applies to this chunk's end; retries supply its unconsumed suffix.
;: Final padding bits are ignored, and no following byte is read. Empty output
;: may finish an empty member. Limit failures precede output suspension.
(define (step!
  [state : (&mut state Decoder)]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [eof : bool]) : DeflateStep
  (let
    [cursor : DeflateCursor (DeflateCursor 0 0)]
    [budget-input : i64 -1]
    [budget-output : i64 0]
    ;; Failed states expose only the saved error. Active workspace validation
    ;; must not replace it, even when forged state caused the first failure.
    (when (= state.phase 18) (return (deflate-output-stop state (& cursor))))
    (unless
      (deflate-state-valid? state)
      (deflate-fail! state (InvalidState))
      (return (deflate-output-stop state (& cursor))))
    (while (< state.phase 17)
      ;; Cache the saturated ratio threshold only in this call. Input can grow
      ;; while parsing metadata or symbols, so refresh before pending output.
      (when
        (and (>= state.phase 15) (!= budget-input state.total-input))
        (set! budget-input state.total-input)
        (set!
          budget-output
          (deflate-output-ceiling (& state.limits) budget-input)))
      (cond
        [(= state.phase 0)
          (let
            [value : i64 (deflate-field! state input (&mut cursor) 1)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (set! state.final (!= value 0))
            (set! state.phase 1))]
        [(= state.phase 1)
          (let
            [value : i64 (deflate-field! state input (&mut cursor) 2)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (cond
              [(= value 0)
                (set! state.bits 0)
                (set! state.bit-count 0)
                (set! state.phase 2)]
              [(= value 1)
                (when
                  (deflate-fixed! state)
                  (deflate-symbol-reset! state)
                  (set! state.phase 11))]
              [(= value 2)
                (set! state.fixed false)
                (unless
                  (deflate-charge! state 19)
                  (return (deflate-output-stop state (& cursor))))
                (for [index (iterator.range 0 19)]
                  (set! (array-ref state.lengths index) 0))
                (set! state.length-index 0)
                (set! state.phase 5)]
              [else (deflate-fail! state (ReservedEncoding))]))]
        [(= state.phase 2)
          (let
            [value : i64 (deflate-field! state input (&mut cursor) 16)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (set! state.stored-left value)
            (set! state.phase 3))]
        [(= state.phase 3)
          (let
            [value : i64 (deflate-field! state input (&mut cursor) 16)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (if (= value (- 65535 state.stored-left))
              (set! state.phase 4)
              (deflate-fail! state (MalformedBlock))))]
        [(= state.phase 4)
          (if (= state.stored-left 0)
            (deflate-finish-block! state)
            (let
              [copied : i64
                (deflate-stored-run! state input output (&mut cursor))]
              (when (> copied 0) (continue))
              ;; A boundary may fall inside the eight bit charges for the next
              ;; stored byte. Resume the original path to preserve its offsets.
              (let
                [value : i64 (deflate-field! state input (&mut cursor) 8)]
                (when
                  (< value 0)
                  (return (deflate-input-stop! state (& cursor) eof)))
                (set! state.stored-left (- state.stored-left 1))
                (set! state.pending-value value)
                (set! state.after-literal 4)
                (set! state.phase 15))))]
        [(= state.phase 5)
          (let
            [value : i64 (deflate-field! state input (&mut cursor) 5)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (if (> value 29)
              (deflate-fail! state (ReservedEncoding))
              (begin
                (set! state.literal-count (+ 257 value))
                (set! state.phase 6))))]
        [(= state.phase 6)
          (let
            [value : i64 (deflate-field! state input (&mut cursor) 5)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (set! state.distance-count (+ 1 value))
            (set! state.phase 7))]
        [(= state.phase 7)
          (let
            [value : i64 (deflate-field! state input (&mut cursor) 4)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (set! state.code-count (+ 4 value))
            (set! state.phase 8))]
        [(= state.phase 8)
          (if (= state.length-index state.code-count)
            (begin
              (deflate-build-code! state)
              unit)
            (let
              [value : i64 (deflate-field! state input (&mut cursor) 3)]
              (when
                (< value 0)
                (return (deflate-input-stop! state (& cursor) eof)))
              (when
                (> state.length-index state.code-count)
                (deflate-fail! state (InvalidState))
                (return (deflate-output-stop state (& cursor))))
              (set!
                (array-ref
                  state.lengths
                  (deflate-code-order state.length-index))
                value)
              (set! state.length-index (+ state.length-index 1))
              unit))]
        [(= state.phase 9)
          (if (=
            state.length-index
            (+ state.literal-count state.distance-count))
            (begin
              (deflate-build-alphabets! state)
              unit)
            (let
              [symbol : i64 (deflate-symbol! state input (&mut cursor) 2)]
              (when
                (< symbol 0)
                (return (deflate-input-stop! state (& cursor) eof)))
              (when
                (>=
                  state.length-index
                  (+ state.literal-count state.distance-count))
                (deflate-fail! state (InvalidState))
                (return (deflate-output-stop state (& cursor))))
              (if (< symbol 16)
                (begin
                  (unless
                    (deflate-charge! state 1)
                    (return (deflate-output-stop state (& cursor))))
                  (set! (array-ref state.lengths state.length-index) symbol)
                  (set! state.length-index (+ state.length-index 1)))
                (begin
                  (when
                    (and (= symbol 16) (= state.length-index 0))
                    (deflate-fail! state (MalformedTree))
                    (return (deflate-output-stop state (& cursor))))
                  (set!
                    state.repeat-value
                    (if (= symbol 16)
                      (array-ref state.lengths (- state.length-index 1))
                      0))
                  (set!
                    state.repeat-base
                    (if (= symbol 18)
                      11
                      3))
                  (set!
                    state.repeat-extra
                    (cond [(= symbol 16) 2] [(= symbol 17) 3] [else 7]))
                  (set! state.phase 10)))
              unit))]
        [(= state.phase 10)
          (let
            [value : i64
              (deflate-field! state input (&mut cursor) state.repeat-extra)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (let
              [count : i64 (+ state.repeat-base value)]
              [remaining : i64
                (-
                  (+ state.literal-count state.distance-count)
                  state.length-index)]
              (when
                (or (< remaining 0) (> count remaining))
                (deflate-fail! state (MalformedTree))
                (return (deflate-output-stop state (& cursor))))
              (unless
                (deflate-charge! state count)
                (return (deflate-output-stop state (& cursor))))
              (for [index (iterator.range 0 count)]
                (set!
                  (array-ref state.lengths state.length-index)
                  state.repeat-value)
                (set! state.length-index (+ state.length-index 1)))
              (set! state.phase 9)))]
        [(= state.phase 11)
          (let
            [symbol : i64 (deflate-symbol! state input (&mut cursor) 0)]
            (when
              (< symbol 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (cond
              [(< symbol 256)
                (set! state.pending-value symbol)
                (set! state.after-literal 11)
                (set! state.phase 15)]
              [(= symbol 256) (deflate-finish-block! state)]
              [else (deflate-length! state symbol)]))]
        [(= state.phase 12)
          (let
            [value : i64
              (deflate-field! state input (&mut cursor) state.repeat-extra)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (set! state.pending-length (+ state.pending-length value))
            (set! state.phase 13))]
        [(= state.phase 13)
          (let
            [symbol : i64 (deflate-symbol! state input (&mut cursor) 1)]
            (when
              (< symbol 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (deflate-distance! state symbol))]
        [(= state.phase 14)
          (let
            [value : i64
              (deflate-field! state input (&mut cursor) state.repeat-extra)]
            (when
              (< value 0)
              (return (deflate-input-stop! state (& cursor) eof)))
            (set! state.pending-distance (+ state.pending-distance value))
            (cond
              [(or
                  (< state.pending-distance 1)
                  (> (- state.pending-distance state.preset) state.total-output))
                (deflate-fail! state (InvalidDistance))]
              [(> state.pending-distance state.limits.window-bytes)
                (deflate-fail! state (WindowLimit))]
              [else (set! state.phase 16)]))]
        [(= state.phase 15)
          (if (and
            (< state.total-output budget-output)
            (< state.work state.limits.max-work)
            (< cursor.output (byte_buf.bytes-mut-length output)))
            (begin
              (set! state.work (+ state.work 1))
              (deflate-write-byte!
                state
                output
                (&mut cursor)
                state.pending-value))
            (unless
              (deflate-emit! state output (&mut cursor) state.pending-value)
              (return (deflate-output-stop state (& cursor)))))
          (set! state.phase state.after-literal)]
        [else
          (when
            (or
              (< state.pending-length 1)
              (> state.pending-length 258)
              (< state.pending-distance 1)
              (> (- state.pending-distance state.preset) state.total-output)
              (> state.pending-distance state.limits.window-bytes))
            (deflate-fail! state (InvalidState))
            (return (deflate-output-stop state (& cursor))))
          (let
            [count : i64
              (deflate-run-size state output (& cursor) budget-output)]
            (when
              (> count 0)
              (deflate-match-run! state output (&mut cursor) count)
              (set! state.pending-length (- state.pending-length count))
              (when (= state.pending-length 0) (set! state.phase 11))
              (continue)))
          (let
            [index : i64 (- state.history-position state.pending-distance)]
            (when (< index 0) (set! index (+ index state.limits.window-bytes)))
            (unless
              (deflate-emit!
                state
                output
                (&mut cursor)
                (cast (array-ref state.history.slots index) : i64))
              (return (deflate-output-stop state (& cursor))))
            (set! state.pending-length (- state.pending-length 1))
            (when (= state.pending-length 0) (set! state.phase 11)))]))
    (DeflateStep
      cursor.input
      cursor.output
      (if (= state.phase 17)
        (Done)
        (Error (deflate-error-copy (& state.failure)))))))

;: Grow a wrapper's output within its validated limit, checking before allocation.
;: Returns false for malformed storage or an exhausted capacity limit.
(define (deflate-grow-output! [buf : (&mut buf byte_buf.ByteBuf)] [limit : i64]) : bool
  (let
    [capacity : i64 (array-length buf.slots)]
    (when
      (or (< limit 0) (< buf.len 0) (> buf.len capacity) (>= capacity limit))
      (return false))
    (let
      [increment : i64
        (if (= capacity 0)
          (if (< limit 256)
            limit
            256)
          (if (< capacity (- limit capacity))
            capacity
            (- limit capacity)))]
      [next : i64 (+ capacity increment)]
      [slots : (__tl_dyn-array u8) (__tl_make-array u8 next)]
      (for [index (iterator.range 0 buf.len)]
        (set! (array-ref slots index) (array-ref buf.slots index)))
      (set! buf.slots slots)
      true)))

;: Decode one raw member using the same bounded engine as `step!`.
;: Returns its exact compressed byte length, leaving trailing input untouched.
;: Output capacity never exceeds max-output. Including a capped final growth,
;: all retained output backing arrays total less than three times max-output.
(define (decode [input : (& input bytes)] [limits : (& limits DeflateLimits)]) : DeflateDecodeResult
  (match (decoder-new limits)
    [(DeflateNewErr error) (DeflateDecodeErr error)]
    [(DeflateNewOk state)
      (let
        [out : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 0))]
        [consumed : i64 0]
        [limit : i64 state.limits.max-output]
        (while true
          (let
            [live : i64 out.len]
            [capacity : i64 (array-length out.slots)]
            (set! out.len capacity)
            (let
              [result : DeflateStep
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
                  (return (DeflateDecodeOk (DeflateDecoded out consumed)))]
                [(Error error) (return (DeflateDecodeErr error))]
                [(NeedInput)
                  (return
                    (DeflateDecodeErr
                      (DeflateError (Truncated) consumed out.len)))]
                [(NeedOutput)
                  (unless
                    (deflate-grow-output! (&mut out) limit)
                    (return
                      (DeflateDecodeErr
                        (DeflateError (OutputLimit) consumed out.len))))]))))
        (DeflateDecodeErr (DeflateError (InvalidState) consumed out.len)))]))

;: The requested block format, used for every block including an empty final block.
(defenum EncodeMode
  (Stored)
  (Fixed)
  (Dynamic))

;: Block size is 1..32768. Raw history is 0..32768 bytes; zero disables matches.
(defstruct EncodeOptions
  (mode EncodeMode)
  (block-bytes i64)
  (window-bytes i64))

;: Cumulative stream budgets and an encoder workspace budget in bytes.
(defstruct EncodeLimits
  (max-input i64)
  (max-output i64)
  (max-work i64)
  (max-memory i64))

;: Encoder errors carry cumulative accepted-input and emitted-output offsets.
(defenum EncodeErrorKind
  (InvalidEncodeOptions)
  (EncodeInputLimit)
  (EncodeOutputLimit)
  (EncodeWorkLimit)
  (EncodeMemoryLimit)
  (EncodeCancelled))

;: The failure kind and cumulative byte counts at the point where encoding stopped.
(defstruct EncodeError
  (kind EncodeErrorKind)
  (input i64)
  (output i64))

;: A step requests input or output space, completes the stream, or reports a sticky error.
(defenum EncodeStatus
  (EncodeNeedInput)
  (EncodeNeedOutput)
  (EncodeDone)
  (EncodeFailed EncodeError))

;: Per-call input consumed and output produced, including progress before a stop.
(defstruct EncodeStep
  (consumed i64)
  (produced i64)
  (status EncodeStatus))

;: Owned compressed bytes and the number of source bytes consumed.
(defstruct Encoded
  (bytes byte_buf.ByteBuf)
  (consumed i64))

;: The completed one-shot encoding or the error that stopped it.
(defenum EncodeResult
  (EncodeOk Encoded)
  (EncodeErr EncodeError))

;: A fixed, bounded default suitable for callers that prefer low block overhead.
(define (default-encode-options) : EncodeOptions
  (EncodeOptions (Fixed) 32768 32768))

;: Return the default cumulative input, output, work and workspace budgets.
(define (default-encode-limits) : EncodeLimits
  (EncodeLimits 67108864 134221824 17179869184 1048576))

;: Frequency, then bit width, for each symbol. Codes are stored bit reversed.
(defstruct EncodeTree
  (symbols i64)
  (weights (Array i64 288))
  (widths (Array i64 288))
  (codes (Array i64 288)))

;: Owning state. Only the encoder API may mutate these fields.
;: Phases 0 through 3 are active, draining final bytes, done and failed.
(defstruct Encoder
  (mode i64)
  (block-bytes i64)
  (window-bytes i64)
  (max-input i64)
  (max-output i64)
  (max-work i64)
  (input-cost i64)
  (total-input i64)
  (total-output i64)
  (work i64)
  (phase i64)
  (failure EncodeError)
  (history i64)
  (block i64)
  (pending-read i64)
  (pending-end i64)
  (bits i64)
  (bit-count i64)
  (data (__tl_dyn-array u8))
  (pending (__tl_dyn-array u8))
  (heads (__tl_dyn-array u16))
  (previous (__tl_dyn-array u16))
  (tokens (__tl_dyn-array u32)))

;: Either a raw encoder ready for input or its initialization error.
(defenum EncoderNewResult
  (EncoderNewOk Encoder)
  (EncoderNewErr EncodeError))

;: Select the smaller of two signed encoder bounds.
(define (encode-min [left : i64] [right : i64]) : i64
  (if (< left right)
    left
    right))

;: Map the requested mode to its RFC 1951 block type.
(define (encode-mode-number [mode : (& mode EncodeMode)]) : i64
  (match mode
    [(Stored) 0]
    [(Fixed) 1]
    [(Dynamic) 2]))

;: Construct with a preset history suffix. Dictionary bytes are not stream input.
(define (encoder-new-with-dictionary
  [options : (& options EncodeOptions)]
  [limits : (& limits EncodeLimits)]
  [dictionary : (& dictionary bytes)]) : EncoderNewResult
  (let
    [mode : i64 (encode-mode-number (& options.mode))]
    [block : i64 options.block-bytes]
    [window : i64 options.window-bytes]
    (when
      (or
        (< block 1)
        (> block 32768)
        (< window 0)
        (> window 32768)
        (< limits.max-input 0)
        (< limits.max-output 0)
        (< limits.max-work 0)
        (< limits.max-memory 0))
      (return (EncoderNewErr (EncodeError (InvalidEncodeOptions) 0 0))))
    (let
      [search : bool (and (!= mode 0) (> window 0))]
      [data-size : i64
        (+
          block
          (if search
            window
            0))]
      ; A dynamic match needs at most 48 bits for at least 3 input bytes.
      ; The extra 1024 bytes cover the block tables, EOB, carry and padding.
      [pending-size : i64
        (if (= mode 0)
          (+ block 5)
          (+ (* 2 block) 1024))]
      [head-size : i64
        (if search
          8192
          0)]
      [previous-size : i64
        (if search
          data-size
          0)]
      [token-size : i64
        (if (= mode 2)
          block
          0)]
      [dict-size : i64 (byte_buf.bytes-length dictionary)]
      [history : i64
        (if search
          (encode-min window dict-size)
          0)]
      [slots : i64
        (+ data-size pending-size head-size previous-size token-size)]
      [initial-work : i64 (+ slots history)]
      [memory : i64
        (+
          (if (= mode 2)
            49152
            4096)
          data-size
          pending-size
          (* 2 (+ head-size previous-size))
          (* 4 token-size))]
      (cond
        [(> memory limits.max-memory)
          (EncoderNewErr (EncodeError (EncodeMemoryLimit) 0 0))]
        [(> initial-work limits.max-work)
          (EncoderNewErr (EncodeError (EncodeWorkLimit) 0 0))]
        [else
          (let
            [data : (__tl_dyn-array u8) (__tl_make-array u8 data-size)]
            (for [index (iterator.range 0 history)]
              (set!
                (array-ref data index)
                (byte_buf.bytes-ref dictionary (+ (- dict-size history) index))))
            (EncoderNewOk
              (Encoder
                mode
                block
                (if search
                  window
                  0)
                limits.max-input
                limits.max-output
                limits.max-work
                1
                0
                0
                initial-work
                0
                (EncodeError (InvalidEncodeOptions) 0 0)
                history
                0
                0
                0
                0
                0
                data
                (__tl_make-array u8 pending-size)
                (__tl_make-array u16 head-size)
                (__tl_make-array u16 previous-size)
                (__tl_make-array u32 token-size))))]))))

;: Construct a raw encoder with empty history.
(define (encoder-new
  [options : (& options EncodeOptions)]
  [limits : (& limits EncodeLimits)]) : EncoderNewResult
  (encoder-new-with-dictionary options limits (byte_buf.str-as-bytes "")))

;: Copy a saved terminal failure, including its original stream offsets.
(define (encode-error-copy [failure : (& failure EncodeError)]) : EncodeError
  (match failure
    [(EncodeError kind input output) (EncodeError kind input output)]))

;: Enter the failed phase and save the current stream offsets.
(define (encoder-fail! [state : (&mut state Encoder)] [kind : EncodeErrorKind]) : unit
  (set! state.phase 3)
  (set! state.failure (EncodeError kind state.total-input state.total-output)))

;: Cancellation discards pending output and is sticky. Done and errors are terminal.
(define (encoder-cancel! [state : (&mut state Encoder)]) : unit
  (when (< state.phase 2) (encoder-fail! state (EncodeCancelled))))

;: Charge work before performing it. Fail the stream if the remaining budget is too small.
(define (encoder-charge! [state : (&mut state Encoder)] [units : i64]) : bool
  (when
    (> units (- state.max-work state.work))
    (encoder-fail! state (EncodeWorkLimit))
    (return false))
  (set! state.work (+ state.work units))
  true)

;: Append the low byte of a value to the pending block output.
(define (encode-byte! [state : (&mut state Encoder)] [value : i64]) : unit
  (set! (array-ref state.pending state.pending-end) (cast value : u8))
  (set! state.pending-end (+ state.pending-end 1)))

;: Append low-order bits first, moving complete bytes to pending output.
(define (encode-bits!
  [state : (&mut state Encoder)]
  [value : i64]
  [width : i64]) : unit
  (set! state.bits (bit-or state.bits (shl value state.bit-count)))
  (set! state.bit-count (+ state.bit-count width))
  (while (>= state.bit-count 8)
    (encode-byte! state state.bits)
    (set! state.bits (shr state.bits 8))
    (set! state.bit-count (- state.bit-count 8))))

;: Pad a partial byte with zero bits and finish it in the pending output.
(define (encode-align! [state : (&mut state Encoder)]) : unit
  (when
    (> state.bit-count 0)
    (encode-byte! state state.bits)
    (set! state.bits 0)
    (set! state.bit-count 0)))

;: Reverse the specified low-order bits for transmission of a canonical Huffman code.
(define (encode-reverse [code : i64] [width : i64]) : i64
  (let
    [pairs : i64
      (bit-or (shl (bit-and code 21845) 1) (bit-and (shr code 1) 21845))]
    [nibbles : i64
      (bit-or (shl (bit-and pairs 13107) 2) (bit-and (shr pairs 2) 13107))]
    [bytes : i64
      (bit-or (shl (bit-and nibbles 3855) 4) (bit-and (shr nibbles 4) 3855))]
    (shr (bit-or (shl (bit-and bytes 255) 8) (shr bytes 8)) (- 16 width))))

;: Emit one literal/length symbol using the fixed Huffman alphabet.
(define (encode-fixed-literal! [state : (&mut state Encoder)] [symbol : i64]) : unit
  (cond
    [(< symbol 144) (encode-bits! state (encode-reverse (+ 48 symbol) 8) 8)]
    [(< symbol 256) (encode-bits! state (encode-reverse (+ 256 symbol) 9) 9)]
    [(< symbol 280) (encode-bits! state (encode-reverse (- symbol 256) 7) 7)]
    [else (encode-bits! state (encode-reverse (- symbol 88) 8) 8)]))

;: Map three consecutive input bytes to their match-chain bucket.
(define (encode-hash [state : (& state Encoder)] [position : i64]) : i64
  (bit-and
    8191
    (+
      (*
        251
        (+
          (* 251 (cast (array-ref state.data position) : i64))
          (cast (array-ref state.data (+ position 1)) : i64)))
      (cast (array-ref state.data (+ position 2)) : i64))))

;: Positions are stored plus one so that zero marks the end of a chain.
(define (encode-insert! [state : (&mut state Encoder)] [position : i64]) : unit
  (let
    [hash : i64 (encode-hash state position)]
    (set! (array-ref state.previous position) (array-ref state.heads hash))
    (set! (array-ref state.heads hash) (cast (+ position 1) : u16))))

;: A token is a literal, or a length in the low 9 bits and a positive distance above it.
(define (encode-match!
  [state : (&mut state Encoder)]
  [position : i64]
  [end : i64]) : i64
  (let
    [maximum : i64 (encode-min 258 (- end position))]
    [best : i64 2]
    [distance : i64 0]
    [tries : i64 0]
    [candidate : i64
      (- (cast (array-ref state.heads (encode-hash state position)) : i64) 1)]
    (while (and
      (< tries 16)
      (>= candidate 0)
      (<= (- position candidate) state.window-bytes)
      (< best maximum))
      (unless (encoder-charge! state 1) (return 0))
      (when
        (=
          (array-ref state.data (+ candidate best))
          (array-ref state.data (+ position best)))
        (let
          [matched : i64 0]
          (while (< matched maximum)
            (unless (encoder-charge! state 1) (return 0))
            (when
              (!=
                (array-ref state.data (+ candidate matched))
                (array-ref state.data (+ position matched)))
              (break))
            (set! matched (+ matched 1)))
          (when
            (> matched best)
            (set! best matched)
            (set! distance (- position candidate)))))
      (set! tries (+ tries 1))
      (set! candidate (- (cast (array-ref state.previous candidate) : i64) 1)))
    (if (> distance 0)
      (bit-or (shl distance 9) best)
      (cast (array-ref state.data position) : i64))))

;: Parse the buffered block into literals and matches and return the token count.
(define (encode-tokenize! [state : (&mut state Encoder)]) : i64
  (let
    [end : i64 (+ state.history state.block)]
    [hash-end : i64 (- end 2)]
    [position : i64 state.history]
    [count : i64 0]
    (when
      (and (> state.window-bytes 0) (> state.block 0))
      (for [hash (iterator.range 0 8192)]
        (set! (array-ref state.heads hash) (cast 0 : u16)))
      (for [index (iterator.range 0 (encode-min position hash-end))]
        (encode-insert! state index)))
    (while (< position end)
      (let
        [token : i64
          (if (and (> state.window-bytes 0) (< position hash-end))
            (encode-match! state position end)
            (cast (array-ref state.data position) : i64))]
        (when (= state.phase 3) (return 0))
        (if (= state.mode 1)
          (encode-fixed-token! state token)
          (begin
            (set! (array-ref state.tokens count) (cast token : u32))
            (set! count (+ count 1))))
        (let
          [next : i64
            (+
              position
              (if (< token 512)
                1
                (bit-and token 511)))]
          (when
            (> state.window-bytes 0)
            (for [index (iterator.range position (encode-min next hash-end))]
              (encode-insert! state index)))
          (set! position next))))
    count))

;: Map a legal match length to its literal/length alphabet symbol.
(define (encode-length-symbol [length : i64]) : i64
  (cond
    [(= length 258) 285]
    [(< length 11) (+ 254 length)]
    [else
      (let
        [group : i64 1]
        (while (>= (- length 3) (shl 8 group))
          (set! group (+ group 1)))
        (+ 265 (* 4 (- group 1)) (- (shr (- length 3) group) 4)))]))

;: Map a legal backward distance to its distance alphabet symbol.
(define (encode-distance-symbol [distance : i64]) : i64
  (if (<= distance 4)
    (- distance 1)
    (let
      [group : i64 1]
      (while (>= (- distance 1) (shl 4 group))
        (set! group (+ group 1)))
      (+ (* 2 (+ group 1)) (- (shr (- distance 1) group) 2)))))

;: Write a symbol using its stored reversed code and bit width.
(define (encode-tree-symbol!
  [state : (&mut state Encoder)]
  [tree : (& tree EncodeTree)]
  [symbol : i64]) : unit
  (encode-bits!
    state
    (array-ref tree.codes symbol)
    (array-ref tree.widths symbol)))

;: Emit the extra bits for a match length after its symbol.
(define (encode-length-extra!
  [state : (&mut state Encoder)]
  [length : i64]
  [symbol : i64]) : unit
  (when
    (and (>= symbol 265) (< symbol 285))
    (let
      [width : i64 (+ 1 (/ (- symbol 265) 4))]
      (encode-bits! state (bit-and (- length 3) (- (shl 1 width) 1)) width))))

;: Emit the extra bits for a backward distance after its symbol.
(define (encode-distance-extra!
  [state : (&mut state Encoder)]
  [distance : i64]
  [symbol : i64]) : unit
  (when
    (>= symbol 4)
    (let
      [width : i64 (- (/ symbol 2) 1)]
      (encode-bits! state (bit-and (- distance 1) (- (shl 1 width) 1)) width))))

;: Emit a literal or length/distance pair using the fixed alphabets.
(define (encode-fixed-token! [state : (&mut state Encoder)] [token : i64]) : unit
  (if (< token 512)
    (encode-fixed-literal! state token)
    (let
      [length : i64 (bit-and token 511)]
      [distance : i64 (shr token 9)]
      [literal-symbol : i64 (encode-length-symbol length)]
      [distance-symbol : i64 (encode-distance-symbol distance)]
      (encode-fixed-literal! state literal-symbol)
      (encode-length-extra! state length literal-symbol)
      (encode-bits! state (encode-reverse distance-symbol 5) 5)
      (encode-distance-extra! state distance distance-symbol))))

;: Emit a literal or length/distance pair using the block’s dynamic alphabets.
(define (encode-token!
  [state : (&mut state Encoder)]
  [token : i64]
  [literals : (& literals EncodeTree)]
  [distances : (& distances EncodeTree)]) : unit
  (if (< token 512)
    (encode-tree-symbol! state literals token)
    (let
      [length : i64 (bit-and token 511)]
      [distance : i64 (shr token 9)]
      [literal-symbol : i64 (encode-length-symbol length)]
      [distance-symbol : i64 (encode-distance-symbol distance)]
      (encode-tree-symbol! state literals literal-symbol)
      (encode-length-extra! state length literal-symbol)
      (encode-tree-symbol! state distances distance-symbol)
      (encode-distance-extra! state distance distance-symbol))))

;: Create an empty frequency and code table for the requested alphabet size.
(define (encode-tree-new [symbols : i64]) : EncodeTree
  (EncodeTree
    symbols
    (make-array i64 288)
    (make-array i64 288)
    (make-array i64 288)))

;: Count one more occurrence of a symbol in the block histogram.
(define (encode-frequency! [tree : (&mut tree EncodeTree)] [symbol : i64]) : unit
  (set! (array-ref tree.weights symbol) (+ (array-ref tree.weights symbol) 1)))

;: Pack frequency and node ordinal in the heap key. Smaller ordinals win ties.
(define (encode-heap-push!
  [heap : (&mut heap (Array i64 288))]
  [size : i64]
  [key : i64]) : unit
  (let
    [index : i64 size]
    (while (> index 0)
      (let
        [parent : i64 (/ (- index 1) 2)]
        (when (<= (array-ref heap parent) key) (break))
        (set! (array-ref heap index) (array-ref heap parent))
        (set! index parent)))
    (set! (array-ref heap index) key)))

;: Remove the smallest packed frequency and node key from the Huffman heap.
(define (encode-heap-pop!
  [heap : (&mut heap (Array i64 288))]
  [remaining : i64]) : i64
  (let
    [root : i64 (array-ref heap 0)]
    [key : i64 (array-ref heap remaining)]
    [index : i64 0]
    [child : i64 1]
    (while (< child remaining)
      (when
        (and
          (< (+ child 1) remaining)
          (< (array-ref heap (+ child 1)) (array-ref heap child)))
        (set! child (+ child 1)))
      (when (<= key (array-ref heap child)) (break))
      (set! (array-ref heap index) (array-ref heap child))
      (set! index child)
      (set! child (+ (* index 2) 1)))
    (set! (array-ref heap index) key)
    root))

;: Build one tree. Every merge creates a greater node ordinal than its children.
(define (encode-tree-depths! [tree : (&mut tree EncodeTree)] [scale : i64]) : i64
  (let
    [heap : (Array i64 288) (make-array i64 288)]
    [parents : (Array i64 576) (make-array i64 576)]
    [size : i64 0]
    [node : i64 tree.symbols]
    [maximum : i64 1]
    (for [symbol (iterator.range 0 tree.symbols)]
      (let
        [frequency : i64 (array-ref tree.weights symbol)]
        (when
          (> frequency 0)
          (encode-heap-push!
            (&mut heap)
            size
            (bit-or (shl (/ (+ frequency (- scale 1)) scale) 10) symbol))
          (set! size (+ size 1)))))
    (when
      (= size 1)
      (set! (array-ref tree.widths (bit-and (array-ref heap 0) 1023)) 1)
      (return 1))
    (while (> size 1)
      (let
        [left : i64 (encode-heap-pop! (&mut heap) (- size 1))]
        [right : i64 (encode-heap-pop! (&mut heap) (- size 2))]
        [weight : i64 (+ (shr left 10) (shr right 10))]
        (set! (array-ref parents (bit-and left 1023)) node)
        (set! (array-ref parents (bit-and right 1023)) node)
        (encode-heap-push! (&mut heap) (- size 2) (bit-or (shl weight 10) node))
        (set! size (- size 1))
        (set! node (+ node 1))))
    ; Reuse the parent entries as depths after their parents have been visited.
    (set! (array-ref parents (- node 1)) 0)
    (while (> node 1)
      (set! node (- node 1))
      (let
        [index : i64 (- node 1)]
        (when
          (or (>= index tree.symbols) (> (array-ref tree.weights index) 0))
          (let
            [depth : i64 (+ 1 (array-ref parents (array-ref parents index)))]
            (set! (array-ref parents index) depth)
            (when
              (< index tree.symbols)
              (set! (array-ref tree.widths index) depth)
              (when (> depth maximum) (set! maximum depth)))))))
    maximum))

;: Build length-limited canonical codes, charging work for each attempt.
(define (encode-tree-build!
  [state : (&mut state Encoder)]
  [tree : (&mut tree EncodeTree)]
  [limit : i64]) : bool
  (let
    [scale : i64 1]
    [counts : (Array i64 16) (make-array i64 16)]
    [next : (Array i64 16) (make-array i64 16)]
    (while true
      (unless
        (encoder-charge! state (+ 1024 (* 64 tree.symbols)))
        (return false))
      (when (<= (encode-tree-depths! tree scale) limit) (break))
      ; Rounded-up halving eventually makes every nonzero frequency equal.
      (set! scale (* 2 scale)))
    (for [symbol (iterator.range 0 tree.symbols)]
      (let
        [width : i64 (array-ref tree.widths symbol)]
        (when
          (> width 0)
          (set! (array-ref counts width) (+ 1 (array-ref counts width))))))
    (for [width (iterator.range 1 (+ limit 1))]
      (set!
        (array-ref next width)
        (shl (+ (array-ref next (- width 1)) (array-ref counts (- width 1))) 1)))
    (for [symbol (iterator.range 0 tree.symbols)]
      (let
        [width : i64 (array-ref tree.widths symbol)]
        (when
          (> width 0)
          (let
            [code : i64 (array-ref next width)]
            (set! (array-ref tree.codes symbol) (encode-reverse code width))
            (set! (array-ref next width) (+ code 1))))))
    true))

;: Read a code width by index across the literal/length and distance alphabets.
(define (encode-width-at
  [literals : (& literals EncodeTree)]
  [distances : (& distances EncodeTree)]
  [index : i64]) : i64
  (if (< index literals.symbols)
    (array-ref literals.widths index)
    (array-ref distances.widths (- index literals.symbols))))

;: Append a packed code-length symbol and extra bits and update its frequency.
(define (encode-width-run!
  [runs : (&mut runs (Array i64 316))]
  [index : i64]
  [tree : (&mut tree EncodeTree)]
  [symbol : i64]
  [extra : i64]) : i64
  (set! (array-ref runs index) (bit-or symbol (shl extra 5)))
  (encode-frequency! tree symbol)
  (+ index 1))

;: Run-length encode both sets of code widths and return the number of entries.
(define (encode-widths!
  [literals : (& literals EncodeTree)]
  [distances : (& distances EncodeTree)]
  [codes : (&mut codes EncodeTree)]
  [runs : (&mut runs (Array i64 316))]) : i64
  (let
    [end : i64 (+ literals.symbols distances.symbols)]
    [index : i64 0]
    [count : i64 0]
    (while (< index end)
      (let
        [width : i64 (encode-width-at literals distances index)]
        [run : i64 1]
        (while (and
          (< (+ index run) end)
          (= (encode-width-at literals distances (+ index run)) width))
          (set! run (+ run 1)))
        (set! index (+ index run))
        (if (= width 0)
          (while (>= run 3)
            (let
              [n : i64 (encode-min 138 run)]
              (set!
                count
                (if (>= n 11)
                  (encode-width-run! runs count codes 18 (- n 11))
                  (encode-width-run! runs count codes 17 (- n 3))))
              (set! run (- run n))))
          (begin
            (set! count (encode-width-run! runs count codes width 0))
            (set! run (- run 1))
            (while (>= run 3)
              (let
                [n : i64 (encode-min 6 run)]
                (set! count (encode-width-run! runs count codes 16 (- n 3)))
                (set! run (- run n))))))
        (while (> run 0)
          (set! count (encode-width-run! runs count codes width 0))
          (set! run (- run 1)))))
    count))

;: Emit the dynamic Huffman header and tokens for one block within the work budget.
(define (encode-dynamic! [state : (&mut state Encoder)] [count : i64]) : bool
  (let
    [literals : EncodeTree (encode-tree-new 257)]
    [distances : EncodeTree (encode-tree-new 1)]
    [codes : EncodeTree (encode-tree-new 19)]
    [runs : (Array i64 316) (make-array i64 316)]
    (encode-frequency! (&mut literals) 256)
    (for [index (iterator.range 0 count)]
      (let
        [token : i64 (cast (array-ref state.tokens index) : i64)]
        [distance : i64 (shr token 9)]
        (if (= distance 0)
          (encode-frequency! (&mut literals) token)
          (let
            [symbol : i64 (encode-length-symbol (bit-and token 511))]
            [code : i64 (encode-distance-symbol distance)]
            (encode-frequency! (&mut literals) symbol)
            (encode-frequency! (&mut distances) code)
            (when
              (>= symbol literals.symbols)
              (set! literals.symbols (+ symbol 1)))
            (when
              (>= code distances.symbols)
              (set! distances.symbols (+ code 1)))))))
    (when
      (and (= distances.symbols 1) (= (array-ref distances.weights 0) 0))
      (encode-frequency! (&mut distances) 0))
    (unless
      (and
        (encode-tree-build! state (&mut literals) 15)
        (encode-tree-build! state (&mut distances) 15))
      (return false))
    (let
      [run-count : i64
        (encode-widths! (& literals) (& distances) (&mut codes) (&mut runs))]
      [used : i64 0]
      (for [symbol (iterator.range 0 19)]
        (when (> (array-ref codes.weights symbol) 0) (set! used (+ used 1))))
      (when
        (= used 1)
        (encode-frequency!
          (&mut codes)
          (if (= (array-ref codes.weights 0) 0)
            0
            1)))
      (unless (encode-tree-build! state (&mut codes) 7) (return false))
      (let
        [code-count : i64 19]
        (while (and
          (> code-count 4)
          (= (array-ref codes.widths (deflate-code-order (- code-count 1))) 0))
          (set! code-count (- code-count 1)))
        (encode-bits! state (- literals.symbols 257) 5)
        (encode-bits! state (- distances.symbols 1) 5)
        (encode-bits! state (- code-count 4) 4)
        (for [index (iterator.range 0 code-count)]
          (encode-bits!
            state
            (array-ref codes.widths (deflate-code-order index))
            3)))
      (for [index (iterator.range 0 run-count)]
        (let
          [run : i64 (array-ref runs index)]
          [symbol : i64 (bit-and run 31)]
          (encode-tree-symbol! state (& codes) symbol)
          (when
            (>= symbol 16)
            (encode-bits!
              state
              (shr run 5)
              (cond [(= symbol 16) 2] [(= symbol 17) 3] [else 7]))))))
    (for [index (iterator.range 0 count)]
      (encode-token!
        state
        (cast (array-ref state.tokens index) : i64)
        (& literals)
        (& distances)))
    (encode-tree-symbol! state (& literals) 256)
    true))

;: Encode the current block with the requested block type and final flag.
(define (encode-block! [state : (&mut state Encoder)] [final : bool]) : unit
  (let
    [search : i64
      (if (and (> state.window-bytes 0) (> state.block 0))
        (+ 8192 (* 4 (+ state.history state.block)))
        0)]
    [base : i64
      (if (= state.mode 0)
        (+ 8 state.block)
        (+
          32
          (*
            (if (= state.mode 1)
              24
              48)
            state.block)))]
    (unless (encoder-charge! state (+ search base)) (return unit))
    (set! state.pending-read 0)
    (set! state.pending-end 0)
    (encode-bits!
      state
      (bit-or
        (shl state.mode 1)
        (if final
          1
          0))
      3)
    (if (= state.mode 0)
      (begin
        (encode-align! state)
        (encode-bits! state state.block 16)
        (encode-bits! state (- 65535 state.block) 16)
        (for [index (iterator.range 0 state.block)]
          (encode-byte! state (cast (array-ref state.data index) : i64))))
      (let
        [count : i64 (encode-tokenize! state)]
        (when (= state.phase 3) (return unit))
        (if (= state.mode 1)
          (encode-fixed-literal! state 256)
          (unless (encode-dynamic! state count) (return unit)))))
    (if final
      (begin
        (encode-align! state)
        (set! state.phase 1))
      (let
        [end : i64 (+ state.history state.block)]
        [history : i64 (encode-min end state.window-bytes)]
        [start : i64 (- end history)]
        (for [index (iterator.range 0 history)]
          (set!
            (array-ref state.data index)
            (array-ref state.data (+ start index))))
        (set! state.history history)
        (set! state.block 0)))))

;: Consume as much as possible and emit into the caller's output. `finish?`
;: signals the end of the supplied chunk; resubmit its unconsumed suffix with
;: the same flag. Full blocks are always nonfinal, even in a finishing call.
(define (encoder-step!
  [state : (&mut state Encoder)]
  [input : (& input bytes)]
  [output : (&mut output bytes)]
  [finish? : bool]) : EncodeStep
  (let
    [consumed : i64 0]
    [produced : i64 0]
    [input-size : i64 (byte_buf.bytes-length input)]
    [output-size : i64 (byte_buf.bytes-mut-length output)]
    (while true
      (cond
        [(= state.phase 3)
          (return
            (EncodeStep
              consumed
              produced
              (EncodeFailed (encode-error-copy (& state.failure)))))]
        [(< state.pending-read state.pending-end)
          (cond
            [(= state.total-output state.max-output)
              (encoder-fail! state (EncodeOutputLimit))]
            [(= produced output-size)
              (return (EncodeStep consumed produced (EncodeNeedOutput)))]
            [(encoder-charge! state 1)
              (byte_buf.bytes-set!
                output
                produced
                (array-ref state.pending state.pending-read))
              (set! state.pending-read (+ state.pending-read 1))
              (set! produced (+ produced 1))
              (set! state.total-output (+ state.total-output 1))]
            [else unit])]
        [(>= state.phase 1)
          (set! state.phase 2)
          (return (EncodeStep consumed produced (EncodeDone)))]
        [(= state.block state.block-bytes) (encode-block! state false)]
        [(< consumed input-size)
          (if (= state.total-input state.max-input)
            (encoder-fail! state (EncodeInputLimit))
            (when
              (encoder-charge! state state.input-cost)
              (set!
                (array-ref state.data (+ state.history state.block))
                (byte_buf.bytes-ref input consumed))
              (set! state.block (+ state.block 1))
              (set! consumed (+ consumed 1))
              (set! state.total-input (+ state.total-input 1))))]
        [finish? (encode-block! state true)]
        [else (return (EncodeStep consumed produced (EncodeNeedInput)))]))
    (EncodeStep consumed produced (EncodeDone))))

;: One-shot raw encoding, with the same options and budgets as streaming.
(define (encode-with-dictionary
  [input : (& input bytes)]
  [options : (& options EncodeOptions)]
  [limits : (& limits EncodeLimits)]
  [dictionary : (& dictionary bytes)]) : EncodeResult
  (match (encoder-new-with-dictionary options limits dictionary)
    [(EncoderNewErr error) (EncodeErr error)]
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
              [result : EncodeStep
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
                [(EncodeDone) (return (EncodeOk (Encoded out consumed)))]
                [(EncodeFailed error) (return (EncodeErr error))]
                [(EncodeNeedInput)
                  (return
                    (EncodeErr
                      (EncodeError (InvalidEncodeOptions) consumed out.len)))]
                [(EncodeNeedOutput)
                  (unless
                    (deflate-grow-output! (&mut out) limits.max-output)
                    (return
                      (EncodeErr
                        (EncodeError (EncodeOutputLimit) consumed out.len))))]))))
        (EncodeErr (EncodeError (InvalidEncodeOptions) consumed out.len)))]))

;: Encode a complete raw DEFLATE stream with empty initial history.
(define (encode
  [input : (& input bytes)]
  [options : (& options EncodeOptions)]
  [limits : (& limits EncodeLimits)]) : EncodeResult
  (encode-with-dictionary input options limits (byte_buf.str-as-bytes "")))