;; Incremental Git pack staging. Offsets are relative to the P in PACK.
(import git_object_core as git)
(import git_delta_core as delta)
(import stdlib.byte_buf as bytes)
(import stdlib.byte_buf_core as builder)
(import stdlib.compress.deflate)
(import stdlib.compress.zlib)
(import stdlib.crypto_sha1_git as sha1)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.iterator)
(import stdlib.string)

(defstruct GitPackLimits
  (max-pack-bytes i64)
  (max-entries i64)
  (max-index-bytes i64)
  (max-inflated-bytes i64)
  (max-object-bytes-total i64)
  (max-inflate-work i64)
  (inflate deflate.DeflateLimits)
  (delta delta.GitDeltaLimits))

(defenum GitPackError
  (InvalidLimits)
  (InvalidHeader)
  (InvalidEntry)
  (InvalidBase)
  (IncompleteDeltaGraph)
  (PackLimit)
  (EntryLimit)
  (IndexLimit)
  (InflatedLimit)
  (ObjectLimit)
  (DeltaLimit)
  (Inflater zlib.ZlibError)
  (Delta String)
  (Truncated)
  (ExtraBytes)
  (TrailerMismatch)
  (ObjectIdentity)
  (ConflictingObject)
  (Cancelled))

(define (error-copy [error : (& error GitPackError)]) : GitPackError
  (match error
    [(InvalidLimits) (InvalidLimits)]
    [(InvalidHeader) (InvalidHeader)]
    [(InvalidEntry) (InvalidEntry)]
    [(InvalidBase) (InvalidBase)]
    [(IncompleteDeltaGraph) (IncompleteDeltaGraph)]
    [(PackLimit) (PackLimit)]
    [(EntryLimit) (EntryLimit)]
    [(IndexLimit) (IndexLimit)]
    [(InflatedLimit) (InflatedLimit)]
    [(ObjectLimit) (ObjectLimit)]
    [(DeltaLimit) (DeltaLimit)]
    [(Inflater detail) (Inflater (zlib.zlib-error-copy detail))]
    [(Delta message) (Delta (string.copy message))]
    [(Truncated) (Truncated)]
    [(ExtraBytes) (ExtraBytes)]
    [(TrailerMismatch) (TrailerMismatch)]
    [(ObjectIdentity) (ObjectIdentity)]
    [(ConflictingObject) (ConflictingObject)]
    [(Cancelled) (Cancelled)]))

(defstruct PackHash
  (format git.GitObjectFormat)
  (sha1 sha1.GitSha1State)
  (sha256 sha256.Sha256State))

(define (hash-new [format : git.GitObjectFormat]) : PackHash
  (PackHash format (sha1.new) (sha256.new)))

(define (hash-update! [state : (&mut PackHash)] [input : (& input bytes)]) : bool
  (match (& state.format)
    [(Sha1)
      (match (sha1.update! (&mut state.sha1) input)
        [(GitSha1UpdateOk) true]
        [_ false])]
    [(Sha256)
      (match (sha256.update! (&mut state.sha256) input)
        [(Sha256UpdateOk) true]
        [_ false])]))

(define (hash-finish!
  [state : (&mut PackHash)]
  [out : (&mut out bytes.ByteBuf)]) : bool
  (let
    [output : (&mut out bytes) (bytes.as-mut-bytes out)]
    (match (& state.format)
      [(Sha1)
        (match (sha1.finalize! (&mut state.sha1))
          [(GitSha1FinalizeOk result)
            (for [i (iterator.range 0 20)]
              (bytes.bytes-set! output i (sha1.digest-byte (& result) i)))
            true]
          [_ false])]
      [(Sha256)
        (match (sha256.finalize! (&mut state.sha256))
          [(Sha256FinalizeOk result)
            (for [i (iterator.range 0 32)]
              (bytes.bytes-set! output i (sha256.digest-byte (& result) i)))
            true]
          [_ false])])))

(define (format-copy [format : (& git.GitObjectFormat)]) : git.GitObjectFormat
  (match format
    [(Sha1) (Sha1)]
    [(Sha256) (Sha256)]))

(define (object-digest [format : git.GitObjectFormat] [input : String]) : String
  (let
    [state : PackHash (hash-new format)]
    [width (git.git-object-id-bytes format)]
    [out : bytes.ByteBuf (bytes.from-array (__tl_make-array u8 width))]
    (if (and
      (hash-update! (&mut state) (bytes.str-as-bytes (& input)))
      (hash-finish! (&mut state) (&mut out)))
      (bytes.bytes-to-string (bytes.as-bytes (& out)))
      "")))

(defstruct PackEntry
  (offset i64)
  (code i64)
  (base-offset i64)
  (base-id String)
  (body String)
  (depth i64)
  (object git.GitObjectRecord))

(defstruct GitPackStore
  (format git.GitObjectFormat (:opaque))
  (entries (__tl_dyn-array PackEntry) (:opaque))
  (ids (__tl_dyn-array i64) (:opaque)))

(defenum GitPackLookup
  (:lifetimes store)
  (Found (& store git.GitObjectRecord))
  (Missing))

(defenum PackPhase
  (Header)
  (Entry)
  (Size)
  (Ofs)
  (Ref)
  (Body)
  (Trailer)
  (Ready)
  (Failed))

(defstruct PackReaderState
  (:opaque)
  (format git.GitObjectFormat)
  (limits GitPackLimits)
  (phase PackPhase)
  (hash PackHash)
  (field bytes.ByteBuf)
  (field-size i64)
  (raw i64)
  (entries (__tl_dyn-array PackEntry))
  (count i64)
  (offset i64)
  (code i64)
  (size i64)
  (shift i64)
  (base-offset i64)
  (base-id String)
  (inflated i64)
  (inflate-work i64)
  (member-setup i64)
  (member zlib.Decoder)
  (body builder.ByteBufBuilder)
  (output bytes.ByteBuf)
  (failure GitPackError))

(defstruct GitPackReader
  (state PackReaderState (:opaque)))

(defenum GitPackNew
  (:must-use)
  (Ok GitPackReader)
  (Err GitPackError))

(defenum GitPackProgress
  (:must-use)
  (NeedInput)
  (PackEnd)
  (Error GitPackError))

(defstruct GitPackStep
  (consumed i64)
  (progress GitPackProgress))

(defenum GitPackResult
  (:must-use)
  (Ok GitPackStore)
  (Err GitPackError))

;; Sized for a depth-one fetch of a large repository: more objects than the
;; 100,000 entries the checkout planner accepts, each up to GitHub's own 100 MiB
;; file limit. The store is held in memory, so the two 512 MiB totals are what
;; bounds it. The inflate and delta ratios admit every stream the formats can
;; encode with Git's 64 KiB copies, since those totals already bound expansion.
(define (default-limits) : GitPackLimits
  (GitPackLimits
    268435456
    131072
    134217728
    536870912
    536870912
    4294967296
    (deflate.DeflateLimits 104857600 104857600 32768 1073741824 1040 1024)
    (delta.GitDeltaLimits
      104857600
      104857600
      64
      33554432
      536870912
      8388608
      65536
      2147483648)))

(define (new [format : git.GitObjectFormat] [limits : GitPackLimits]) : GitPackNew
  (unless
    (and
      (>= limits.max-pack-bytes (+ 12 (git.git-object-id-bytes format)))
      (>= limits.max-entries 0)
      (>= limits.max-index-bytes 0)
      (>= limits.max-inflated-bytes 0)
      (>= limits.max-object-bytes-total 0)
      (>= limits.max-inflate-work 0)
      (<= (cast limits.max-pack-bytes : u64) (sha1.max-byte-length))
      (deflate.limits-valid? (& limits.inflate))
      (delta.git-delta-limits-valid? (& limits.delta)))
    (return (Err (InvalidLimits))))
  (Ok
    (GitPackReader
      (PackReaderState
        format
        limits
        (Header)
        (hash-new format)
        (bytes.from-array (__tl_make-array u8 32))
        0
        0
        (__tl_make-array PackEntry 0)
        0
        0
        0
        0
        0
        -1
        ""
        0
        0
        0
        (array-ref (make-array zlib.Decoder 1) 0)
        (builder.byte-buf-builder-with-capacity 1)
        (bytes.from-array (__tl_make-array u8 4096))
        (InvalidHeader)))))

(define (fail! [reader : (&mut reader PackReaderState)] [error : GitPackError]) : unit
  (set! reader.failure error)
  (set! reader.phase (Failed))
  (set! reader.entries (__tl_make-array PackEntry 0)))

(define (pack-be32 [field : (& bytes.ByteBuf)] [start : i64]) : i64
  (let
    [value : i64 0]
    (for [i (iterator.range start (+ start 4))]
      (set! value (+ (shl value 8) (cast (bytes.ref field i) : i64))))
    value))

(define (append-field! [reader : (&mut reader PackReaderState)] [octet : u8]) : unit
  (bytes.bytes-set!
    (bytes.as-mut-bytes (&mut reader.field))
    reader.field-size
    octet)
  (+= reader.field-size 1))

(define (finish-header! [reader : (&mut reader PackReaderState)]) : unit
  (let
    [magic (pack-be32 (& reader.field) 0)]
    [version (pack-be32 (& reader.field) 4)]
    [count (pack-be32 (& reader.field) 8)]
    [width (git.git-object-id-bytes (format-copy (& reader.format)))]
    [payload (- (- reader.limits.max-pack-bytes 12) width)]
    ;; Store and REF slots, an entry and dependency node, one queue slot,
    ;; and four ID widths (REF base, binary ID, and hexadecimal ID).
    [index-bytes-per-entry
      (+
        (comptime
          (+
            (size-of (type PackEntry))
            (size-of (type Dependency))
            (* 2 (size-of (type RefBucket)))))
        (+ 24 (* width 4)))]
    (cond
      [(or (!= magic 1346454347) (and (!= version 2) (!= version 3)))
        (fail! reader (InvalidHeader))]
      [(or (> count reader.limits.max-entries) (> count (/ payload 9)))
        (fail! reader (EntryLimit))]
      [(> count (/ reader.limits.max-index-bytes index-bytes-per-entry))
        (fail! reader (IndexLimit))]
      [else
        (set! reader.entries (__tl_make-array PackEntry count))
        (set! reader.field-size 0)
        (set!
          reader.phase
          (if (= count 0)
            (Trailer)
            (Entry)))])))

(define (start-body! [reader : (&mut reader PackReaderState)]) : unit
  (let
    [policy : (& reader deflate.DeflateLimits) (& reader.limits.inflate)]
    [work-left (- reader.limits.max-inflate-work reader.inflate-work)]
    [max-member-input
      (-
        (- reader.limits.max-pack-bytes reader.raw)
        (git.git-object-id-bytes (format-copy (& reader.format))))]
    (when
      (or
        (> reader.size policy.max-output)
        (>
          reader.size
          (if (< reader.code 6)
            reader.limits.delta.max-object-bytes
            reader.limits.delta.max-delta-bytes)))
      (fail! reader (ObjectLimit))
      (return unit))
    (when
      (> reader.size (- reader.limits.max-inflated-bytes reader.inflated))
      (fail! reader (InflatedLimit))
      (return unit))
    (when (< max-member-input 8) (fail! reader (PackLimit)) (return unit))
    ;; The codec charges 721 workspace cells plus the history capacity when a
    ;; decoder starts or resets. That setup is bounded per entry by
    ;; max-entries, so the aggregate budget covers only data-dependent work.
    (let
      [setup (+ 721 policy.window-bytes)]
      [work
        (if (< work-left (- policy.max-work setup))
          (+ setup work-left)
          policy.max-work)]
      [limits : deflate.DeflateLimits
        (deflate.DeflateLimits
          (if (< max-member-input policy.max-input)
            max-member-input
            policy.max-input)
          reader.size
          policy.window-bytes
          work
          policy.ratio
          policy.startup-bytes)]
      ;; Every member after the first completed with Done, so the codec
      ;; resets that decoder and keeps its history allocation.
      (if (= reader.count 0)
        (match (zlib.decoder-new (& limits) (& (zlib.ForbidDictionary)))
          [(ZlibNewOk decoder) (set! reader.member decoder)]
          [(ZlibNewErr error) (return (fail! reader (Inflater error)))])
        (match (zlib.decoder-reset!
          (&mut reader.member)
          (& limits)
          (& (zlib.ForbidDictionary)))
          [(ZlibResetOk) unit]
          [(ZlibResetErr error) (return (fail! reader (Inflater error)))]))
      (set! reader.member-setup (zlib.work-total (& reader.member)))
      ;; Geometric growth only for bytes emitted, with capacity reused
      ;; across members. Completion copies each live body once.
      (set! reader.body.len 0)
      (set! reader.phase (Body)))))

(define (finish-size! [reader : (&mut reader PackReaderState)]) : unit
  (cond
    [(= reader.code 6) (set! reader.phase (Ofs))]
    [(= reader.code 7) (set! reader.phase (Ref))]
    [else (start-body! reader)]))

(define (field-string [reader : (& reader PackReaderState)]) : String
  (bytes.bytes-to-string
    (bytes.bytes-slice-view
      (bytes.as-bytes (& reader.field))
      0
      reader.field-size)))

(define (read-framing! [reader : (&mut reader PackReaderState)] [octet : u8]) : unit
  (let
    [value : i64 (cast octet : i64)]
    (match (& reader.phase)
      [(Header)
        (append-field! reader octet)
        (when (= reader.field-size 12) (finish-header! reader))]
      [(Entry)
        (set! reader.offset (- reader.raw 1))
        (set! reader.code (bit-and (shr value 4) 7))
        (set! reader.size (bit-and value 15))
        (set! reader.shift 4)
        (set! reader.base-id "")
        (set! reader.base-offset -1)
        (cond
          [(or (= reader.code 0) (= reader.code 5))
            (fail! reader (InvalidEntry))]
          [(>= value 128) (set! reader.phase (Size))]
          [else (finish-size! reader)])]
      [(Size)
        (let
          [chunk (bit-and value 127)]
          (cond
            [(or
                (> reader.shift 60)
                (and (= reader.shift 60) (or (> chunk 7) (>= value 128))))
              (fail! reader (InvalidEntry))]
            [else
              (set! reader.size (bit-or reader.size (shl chunk reader.shift)))
              (+= reader.shift 7)
              (when (< value 128) (finish-size! reader))]))]
      [(Ofs)
        (append-field! reader octet)
        (cond
          [(< value 128)
            (match (delta.git-delta-read-ofs-base
              (field-string reader)
              0
              reader.offset)
              [(Ok base)
                (set! reader.base-offset base.base-offset)
                (set! reader.field-size 0)
                (start-body! reader)]
              [(Err _) (fail! reader (InvalidBase))])]
          [(>= reader.field-size 9) (fail! reader (InvalidBase))]
          [else unit])]
      [(Ref)
        (append-field! reader octet)
        (when
          (=
            reader.field-size
            (git.git-object-id-bytes (format-copy (& reader.format))))
          (let
            [id (field-string reader)]
            (match (git.git-object-id-from-binary
              (format-copy (& reader.format))
              (& id))
              [(Err _) (fail! reader (InvalidBase))]
              [(Ok _)
                (set! reader.base-id id)
                (set! reader.field-size 0)
                (start-body! reader)])))]
      [(Trailer)
        (append-field! reader octet)
        (when
          (=
            reader.field-size
            (git.git-object-id-bytes (format-copy (& reader.format))))
          (let
            [actual (field-string reader)]
            (if (and
              (hash-finish! (&mut reader.hash) (&mut reader.field))
              (string.eq (& actual) (field-string reader)))
              (set! reader.phase (Ready))
              (fail! reader (TrailerMismatch)))))]
      [_ unit])))

(define (finish-body! [reader : (&mut reader PackReaderState)]) : unit
  (when
    (!= (builder.byte-buf-builder-len (& reader.body)) reader.size)
    (fail! reader (InvalidEntry))
    (return unit))
  (let
    [entry : PackEntry
      (PackEntry
        reader.offset
        reader.code
        reader.base-offset
        (replace! reader.base-id "")
        (builder.byte-buf-builder-finish-string (& reader.body))
        -1
        (array-ref (make-array git.GitObjectRecord 1) 0))]
    (set! (array-ref reader.entries reader.count) entry)
    (+= reader.count 1)
    (+= reader.inflated reader.size)
    (let
      [work (- (zlib.work-total (& reader.member)) reader.member-setup)]
      (when
        (> work (- reader.limits.max-inflate-work reader.inflate-work))
        (fail!
          reader
          (Inflater
            (zlib.ZlibError
              (WorkLimit)
              (zlib.input-total (& reader.member))
              (zlib.output-total (& reader.member)))))
        (return unit))
      (+= reader.inflate-work work))
    (set!
      reader.phase
      (if (= reader.count (array-length reader.entries))
        (Trailer)
        (Entry)))))

(define (feed-state!
  [reader : (&mut reader PackReaderState)]
  [input : (& input bytes)]
  [checkpoint : (-> bool)]) : GitPackStep
  (let
    [available (bytes.bytes-length input)]
    [cursor : i64 0]
    (while true
      (match (& reader.phase)
        [(Failed)
          (return (GitPackStep cursor (Error (error-copy (& reader.failure)))))]
        [(Ready) (return (GitPackStep cursor (PackEnd)))]
        [_ unit])
      (unless (checkpoint) (fail! reader (Cancelled)) (continue))
      (when (= cursor available) (return (GitPackStep cursor (NeedInput))))
      (when
        (= reader.raw reader.limits.max-pack-bytes)
        (fail! reader (PackLimit))
        (continue))
      (match (& reader.phase)
        [(Body)
          (let
            [span
              (if (> (- available cursor) 4096)
                4096
                (- available cursor))]
            [chunk : (& input bytes) (bytes.bytes-slice-view input cursor span)]
            [step
              (zlib.step!
                (&mut reader.member)
                chunk
                (bytes.as-mut-bytes (&mut reader.output))
                false)]
            (unless
              (hash-update!
                (&mut reader.hash)
                (bytes.bytes-slice-view chunk 0 step.consumed))
              (fail! reader (PackLimit))
              (continue))
            (+= cursor step.consumed)
            (+= reader.raw step.consumed)
            (when
              (> step.produced 0)
              (builder.byte-buf-builder-append-array-range
                (&mut reader.body)
                (& reader.output.slots)
                0
                step.produced))
            (match step.status
              [(Done) (finish-body! reader)]
              [(Error error) (fail! reader (Inflater error))]
              [(NeedDictionary _) (fail! reader (InvalidEntry))]
              [_ unit]))]
        [_
          (let
            [octet (bytes.bytes-ref input cursor)]
            (unless
              (or
                (match (& reader.phase)
                  [(Trailer) true]
                  [_ false])
                (hash-update!
                  (&mut reader.hash)
                  (bytes.bytes-slice-view input cursor 1)))
              (fail! reader (PackLimit))
              (continue))
            (+= cursor 1)
            (+= reader.raw 1)
            (read-framing! reader octet))]))
    (GitPackStep cursor (NeedInput))))

(define (feed!
  [reader : (&mut reader GitPackReader)]
  [input : (& input bytes)]
  [checkpoint : (-> bool)]) : GitPackStep
  (feed-state! (&mut reader.state) input checkpoint))

;; Use this for a standalone pack file whose EOF must coincide with PackEnd.
(define (feed-exact!
  [reader : (&mut reader GitPackReader)]
  [input : (& input bytes)]
  [checkpoint : (-> bool)]) : GitPackStep
  (let
    [step (feed! reader input checkpoint)]
    (match (& step.progress)
      [(PackEnd)
        (if (= step.consumed (bytes.bytes-length input))
          step
          (begin
            (fail! (&mut reader.state) (ExtraBytes))
            (GitPackStep step.consumed (Error (ExtraBytes)))))]
      [_ step])))

(define (kind-code [kind : (& git.GitObjectKind)]) : i64
  (match kind
    [(Commit) 1]
    [(Tree) 2]
    [(Blob) 3]
    [(Tag) 4]))

(define (entry-kind [code : i64]) : git.GitObjectKind
  (cond
    [(= code 1) (Commit)]
    [(= code 2) (Tree)]
    [(= code 3) (Blob)]
    [else (Tag)]))

(defenum IdentityResult
  (:must-use)
  (Ok git.GitObjectId)
  (Err GitPackError))

(define (identity-binary
  [format : git.GitObjectFormat]
  [kind : git.GitObjectKind]
  [body : (& str)]) : String
  (match (git.git-object-identity
    format
    kind
    body
    (lambda ([input : String])
      (object-digest format input)))
    [(Ok id) id.binary]
    [(Err _) ""]))

(define (identity
  [format : git.GitObjectFormat]
  [kind : git.GitObjectKind]
  [body : (& str)]) : IdentityResult
  (let
    [binary (with-scratch (identity-binary format kind body))]
    (match (git.git-object-id-from-binary format (& binary))
      [(Ok id) (Ok id)]
      [(Err _) (Err (ObjectIdentity))])))

(define (offset-probe
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [offset : i64]) : (Tuple i64 i64)
  (let
    [lo : i64 0]
    [hi : i64 (array-length entries)]
    [probes : i64 0]
    (while (< lo hi)
      (+= probes 1)
      (let
        [mid (+ lo (/ (- hi lo) 2))]
        [candidate (array-ref entries mid).offset]
        (cond
          [(< candidate offset) (set! lo (+ mid 1))]
          [(> candidate offset) (set! hi mid)]
          [else (return (tuple mid probes))])))
    (tuple -1 probes)))

(define (id-start [id : (& str)] [capacity : i64]) : i64
  (let
    [hash : i64 0]
    (for [i (iterator.range 0 4)]
      (set! hash (+ (shl hash 8) (git.git-object-byte id i))))
    (% hash capacity)))

(define (id-probe
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [slots : (& slots (__tl_dyn-array i64))]
  [id : (& str)]
  [max-probes : i64]) : (Tuple i64 i64)
  (let
    [capacity (array-length slots)]
    [bucket (id-start id capacity)]
    (for [probe (iterator.range 0 max-probes)]
      (let
        [value (array-ref slots bucket)]
        (when
          (or
            (= value 0)
            (string.eq id (& (array-ref entries (- value 1)).object.id.binary)))
          (return (tuple bucket (+ probe 1)))))
      (set! bucket (% (+ bucket 1) capacity)))
    (tuple -1 max-probes)))

(defstruct PackResolveBudget
  (delta delta.GitDeltaBudget)
  (object-bytes i64))

(defenum ResolveResult
  (:must-use)
  (Ok git.GitObjectRecord)
  (Err GitPackError))

(defenum ResolveStatus
  (:must-use)
  (Ok unit)
  (Err GitPackError))

(defstruct Dependency
  ;; One outgoing base edge per delta. Its waiter link belongs either to
  ;; a REF bucket or to the exact OFS entry's waiter list. Links are 1-based.
  (source i64)
  (next i64)
  (ofs-waiters i64)
  (queued bool)
  (blocked bool))

(defstruct RefBucket
  (waiters i64)
  (base i64)
  (depth i64))

(defstruct PackGraph
  (nodes (__tl_dyn-array Dependency))
  (refs (__tl_dyn-array RefBucket))
  (queue (__tl_dyn-array i64))
  (read i64)
  (size i64)
  (blocked i64)
  (remaining i64))

(defenum IndexResult
  (:must-use)
  (Ok i64)
  (Err GitPackError))

(define (bounded-probe
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [slots : (& slots (__tl_dyn-array i64))]
  [id : (& str)]
  [limits : (& limits delta.GitDeltaLimits)]
  [budget : (&mut budget delta.GitDeltaBudget)]) : IndexResult
  (let
    [work-left (- limits.max-total-work budget.total-work)]
    [lookups-left (- limits.max-lookups budget.lookups)]
    [max-probes
      (if (< work-left lookups-left)
        work-left
        lookups-left)]
    [result (id-probe entries slots id max-probes)]
    [bucket (tuple-ref result 0)]
    [probes (tuple-ref result 1)]
    (when (< bucket 0) (return (Err (DeltaLimit))))
    (+= budget.lookups probes)
    (+= budget.total-work probes)
    (Ok bucket)))

(define (same-object?
  [left : (& left git.GitObjectRecord)]
  [right : (& right git.GitObjectRecord)]) : bool
  (and
    (= (kind-code (& left.kind)) (kind-code (& right.kind)))
    (string.eq (& left.content) (& right.content))))

(define (charge-object!
  [limits : (& limits GitPackLimits)]
  [budget : (&mut budget PackResolveBudget)]
  [size : i64]) : bool
  (and
    (<= size (- limits.max-object-bytes-total budget.object-bytes))
    (delta.git-delta-budget-charge-work!
      (&mut budget.delta)
      (& limits.delta)
      size)))

(define (ref-probe
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [refs : (& refs (__tl_dyn-array RefBucket))]
  [id : (& str)]
  [limits : (& limits delta.GitDeltaLimits)]
  [budget : (&mut budget delta.GitDeltaBudget)]) : IndexResult
  (let
    [capacity (array-length refs)]
    [bucket (id-start id capacity)]
    (while (delta.git-delta-budget-charge-lookup! budget limits)
      (let
        [head (array-ref refs bucket).waiters]
        (when
          (or
            (= head 0)
            (string.eq id (& (array-ref entries (- head 1)).base-id)))
          (return (Ok bucket))))
      (set! bucket (% (+ bucket 1) capacity)))
    (Err (DeltaLimit))))

(define (register-dependency!
  [graph : (&mut graph PackGraph)]
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [index : i64]
  [limits : (& limits delta.GitDeltaLimits)]
  [budget : (&mut budget delta.GitDeltaBudget)]) : ResolveStatus
  (let
    [entry : (& entries PackEntry) (& (array-ref entries index))]
    (cond
      [(= entry.code 6)
        (let
          [result (offset-probe entries entry.base-offset)]
          [base (tuple-ref result 0)]
          (unless
            (and
              (delta.git-delta-budget-charge-lookup! budget limits)
              (delta.git-delta-budget-charge-work!
                budget
                limits
                (tuple-ref result 1)))
            (return (Err (DeltaLimit))))
          (when (or (< base 0) (>= base index)) (return (Err (InvalidBase))))
          (set! (array-ref graph.nodes index).source base)
          (set!
            (array-ref graph.nodes index).next
            (array-ref graph.nodes base).ofs-waiters)
          (set! (array-ref graph.nodes base).ofs-waiters (+ index 1)))]
      [(= entry.code 7)
        (let
          [bucket
            (try
              (ref-probe entries (& graph.refs) (& entry.base-id) limits budget))]
          (set! (array-ref graph.nodes index).source bucket)
          (set!
            (array-ref graph.nodes index).next
            (array-ref graph.refs bucket).waiters)
          (set! (array-ref graph.refs bucket).waiters (+ index 1)))]
      [else unit])
    (Ok unit)))

(define (enqueue-waiters!
  [graph : (&mut graph PackGraph)]
  [head : i64]
  [limits : (& limits delta.GitDeltaLimits)]
  [budget : (&mut budget delta.GitDeltaBudget)]
  [checkpoint : (-> bool)]) : ResolveStatus
  (let
    [link head]
    [capacity (array-length graph.queue)]
    (while (> link 0)
      (unless (checkpoint) (return (Err (Cancelled))))
      (unless
        (delta.git-delta-budget-charge-work! budget limits 1)
        (return (Err (DeltaLimit))))
      (let
        [index (- link 1)]
        (unless
          (array-ref graph.nodes index).queued
          (set!
            (array-ref graph.queue (% (+ graph.read graph.size) capacity))
            index)
          (set! (array-ref graph.nodes index).queued true)
          (+= graph.size 1))
        (set! link (array-ref graph.nodes index).next)))
    (Ok unit)))

(define (check-duplicate
  [left : (& left git.GitObjectRecord)]
  [right : (& right git.GitObjectRecord)]
  [limits : (& limits delta.GitDeltaLimits)]
  [budget : (&mut budget delta.GitDeltaBudget)]) : ResolveStatus
  (unless
    (delta.git-delta-budget-charge-work!
      budget
      limits
      (string.string-length (& left.content)))
    (return (Err (DeltaLimit))))
  (if (same-object? left right)
    (Ok unit)
    (Err (ConflictingObject))))

(define (publish!
  [graph : (&mut graph PackGraph)]
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [slots : (&mut slots (__tl_dyn-array i64))]
  [index : i64]
  [fresh : bool]
  [limits : (& limits delta.GitDeltaLimits)]
  [budget : (&mut budget delta.GitDeltaBudget)]
  [checkpoint : (-> bool)]) : ResolveStatus
  (let
    [entry : (& entries PackEntry) (& (array-ref entries index))]
    [id : (& entries str) (& entry.object.id.binary)]
    [bucket (try (bounded-probe entries slots id limits budget))]
    [existing (- (array-ref slots bucket) 1)]
    (when
      (and fresh (>= existing 0))
      (try
        (check-duplicate
          (& entry.object)
          (& (array-ref entries existing).object)
          limits
          budget)))
    (try
      (enqueue-waiters!
        graph
        (array-ref graph.nodes index).ofs-waiters
        limits
        budget
        checkpoint))
    ;; OFS always uses the exact offset. REF only needs notification when
    ;; the best known depth for its ID decreases.
    (when
      (or
        (< existing 0)
        (= existing index)
        (< entry.depth (array-ref entries existing).depth))
      (set! (array-ref slots bucket) (+ index 1))
      (let
        [ref (try (ref-probe entries (& graph.refs) id limits budget))]
        [head (array-ref graph.refs ref).waiters]
        (when
          (and
            (> head 0)
            (or
              (= (array-ref graph.refs ref).base 0)
              (< entry.depth (array-ref graph.refs ref).depth)))
          (set! (array-ref graph.refs ref).base (+ index 1))
          (set! (array-ref graph.refs ref).depth entry.depth)
          (try (enqueue-waiters! graph head limits budget checkpoint)))))
    (Ok unit)))

(define (resolve-from
  [format : git.GitObjectFormat]
  [entry : (& entry PackEntry)]
  [base : (& base git.GitObjectRecord)]
  [limits : (& limits GitPackLimits)]
  [budget : (&mut budget PackResolveBudget)]) : ResolveResult
  (let
    [first
      (match (delta.git-delta-read-size-varint (& entry.body) 0)
        [(Ok size) size.next]
        [(Err message) (return (Err (Delta message)))])]
    [length
      (match (delta.git-delta-read-size-varint (& entry.body) first)
        [(Ok size) size.value]
        [(Err message) (return (Err (Delta message)))])]
    (unless (charge-object! limits budget length) (return (Err (ObjectLimit))))
    (let
      [result
        (match (delta.git-delta-apply-with-budget
          (& base.content)
          (& entry.body)
          (& limits.delta)
          (&mut budget.delta))
          [(Ok content) content]
          [(Err message) (return (Err (Delta message)))])]
      [code (kind-code (& base.kind))]
      [id (try (identity format (entry-kind code) (& result)))]
      (+= budget.object-bytes length)
      (Ok (git.GitObjectRecord id (entry-kind code) result)))))

(define (verify-thin
  [format : git.GitObjectFormat]
  [base : (& base git.GitObjectRecord)]
  [limits : (& limits GitPackLimits)]
  [budget : (&mut budget PackResolveBudget)]) : ResolveStatus
  (let
    [size (string.string-length (& base.content))]
    [kind (entry-kind (kind-code (& base.kind)))]
    (when
      (or
        (> size limits.delta.max-object-bytes)
        (not (charge-object! limits budget size)))
      (return (Err (ObjectLimit))))
    (unless
      (with-arena
        validation
        (and
          (git.git-object-id-valid? format (& base.id))
          (let
            [actual (identity-binary format kind (& base.content))]
            (string.eq (& actual) (& base.id.binary)))))
      (return (Err (InvalidBase))))
    (+= budget.object-bytes size)
    (Ok unit)))

(define (seed-thin!
  [format : git.GitObjectFormat]
  [graph : (&mut graph PackGraph)]
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [limits : (& limits GitPackLimits)]
  [budget : (&mut budget PackResolveBudget)]
  [checkpoint : (-> bool)]) : ResolveStatus
  (when (> (length thin) limits.max-entries) (return (Err (EntryLimit))))
  (for [i (iterator.range 0 (length thin))]
    (unless (checkpoint) (return (Err (Cancelled))))
    (let
      [base : (& thin git.GitObjectRecord) (& (array-ref thin i))]
      (try (verify-thin format base limits budget))
      (let
        [bucket
          (try
            (ref-probe
              entries
              (& graph.refs)
              (& base.id.binary)
              (& limits.delta)
              (&mut budget.delta)))]
        [head (array-ref graph.refs bucket).waiters]
        [previous (array-ref graph.refs bucket).base]
        (when
          (> head 0)
          (if (< previous 0)
            (try
              (check-duplicate
                base
                (& (array-ref thin (- -1 previous)))
                (& limits.delta)
                (&mut budget.delta)))
            (begin
              (set! (array-ref graph.refs bucket).base (- 0 (+ i 1)))
              (set! (array-ref graph.refs bucket).depth 0)
              (try
                (enqueue-waiters!
                  graph
                  head
                  (& limits.delta)
                  (&mut budget.delta)
                  checkpoint))))))))
  (Ok unit))

(define (drain!
  [format : git.GitObjectFormat]
  [graph : (&mut graph PackGraph)]
  [entries : (&mut entries (__tl_dyn-array PackEntry))]
  [slots : (&mut slots (__tl_dyn-array i64))]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [limits : (& limits GitPackLimits)]
  [budget : (&mut budget PackResolveBudget)]
  [checkpoint : (-> bool)]) : ResolveStatus
  (while (> graph.size 0)
    (unless (checkpoint) (return (Err (Cancelled))))
    (unless
      (delta.git-delta-budget-charge-work!
        (&mut budget.delta)
        (& limits.delta)
        1)
      (return (Err (DeltaLimit))))
    (let
      [index (array-ref graph.queue graph.read)]
      [source (array-ref graph.nodes index).source]
      [ofs (= (array-ref entries index).code 6)]
      [base
        (if ofs
          (+ source 1)
          (array-ref graph.refs source).base)]
      [depth
        (if ofs
          (array-ref entries source).depth
          (array-ref graph.refs source).depth)]
      [old-depth (array-ref entries index).depth]
      (set! graph.read (% (+ graph.read 1) (array-length graph.queue)))
      (-= graph.size 1)
      (set! (array-ref graph.nodes index).queued false)
      (when
        (>= depth limits.delta.max-depth)
        (unless
          (array-ref graph.nodes index).blocked
          (set! (array-ref graph.nodes index).blocked true)
          (+= graph.blocked 1))
        (continue))
      (when (and (>= old-depth 0) (<= old-depth (+ depth 1))) (continue))
      (when
        (< old-depth 0)
        (let
          [object
            (if (< base 0)
              (try
                (resolve-from
                  format
                  (& (array-ref entries index))
                  (& (array-ref thin (- -1 base)))
                  limits
                  budget))
              (try
                (resolve-from
                  format
                  (& (array-ref entries index))
                  (& (array-ref entries (- base 1)).object)
                  limits
                  budget)))]
          (set! (array-ref entries index).object object)
          (set! (array-ref entries index).body "")
          (-= graph.remaining 1))
        (when
          (array-ref graph.nodes index).blocked
          (set! (array-ref graph.nodes index).blocked false)
          (-= graph.blocked 1)))
      (set! (array-ref entries index).depth (+ depth 1))
      (try
        (publish!
          graph
          entries
          slots
          index
          (< old-depth 0)
          (& limits.delta)
          (&mut budget.delta)
          checkpoint))))
  (Ok unit))

;; An external seed can have the same ID as an object reconstructed later.
(define (check-thin-overlap
  [thin : (& thin (Slice git.GitObjectRecord))]
  [entries : (& entries (__tl_dyn-array PackEntry))]
  [slots : (& slots (__tl_dyn-array i64))]
  [limits : (& limits delta.GitDeltaLimits)]
  [budget : (&mut budget delta.GitDeltaBudget)]
  [checkpoint : (-> bool)]) : ResolveStatus
  (for [base thin]
    (unless (checkpoint) (return (Err (Cancelled))))
    (let
      [bucket
        (try (bounded-probe entries slots (& base.id.binary) limits budget))]
      [index (- (array-ref slots bucket) 1)]
      (when
        (>= index 0)
        (unless
          (delta.git-delta-budget-charge-work!
            budget
            limits
            (string.string-length (& base.content)))
          (return (Err (DeltaLimit))))
        (unless
          (same-object? base (& (array-ref entries index).object))
          (return (Err (ConflictingObject)))))))
  (Ok unit))

(define (finish
  [handle : GitPackReader]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [checkpoint : (-> bool)]) : GitPackResult
  (let
    [reader handle.state]
    (match (& reader.phase)
      [(Failed) (return (Err reader.failure))]
      [(Ready) unit]
      [_ (return (Err (Truncated)))])
    (let
      [count reader.count]
      [entries reader.entries]
      [format (format-copy (& reader.format))]
      [limits : (& reader GitPackLimits) (& reader.limits)]
      [slots : (__tl_dyn-array i64) (__tl_make-array i64 (* count 2))]
      [graph
        (PackGraph
          (__tl_make-array Dependency count)
          (__tl_make-array RefBucket (* count 2))
          (__tl_make-array i64 count)
          0
          0
          0
          count)]
      [budget (PackResolveBudget (delta.git-delta-budget-new) 0)]
      (unless (checkpoint) (return (Err (Cancelled))))
      (for [i (iterator.range 0 count)]
        (unless (checkpoint) (return (Err (Cancelled))))
        (unless
          (delta.git-delta-budget-charge-work!
            (&mut budget.delta)
            (& limits.delta)
            1)
          (return (Err (DeltaLimit))))
        (try
          (register-dependency!
            (&mut graph)
            (& entries)
            i
            (& limits.delta)
            (&mut budget.delta))))
      ;; Publish every stored representation before any delta is dequeued.
      (for [i (iterator.range 0 count)]
        (unless (checkpoint) (return (Err (Cancelled))))
        (unless
          (delta.git-delta-budget-charge-work!
            (&mut budget.delta)
            (& limits.delta)
            1)
          (return (Err (DeltaLimit))))
        (let
          [entry : (&mut entries PackEntry) (&mut (array-ref entries i))]
          (when
            (< entry.code 6)
            (let
              [size (string.string-length (& entry.body))]
              (unless
                (charge-object! limits (&mut budget) size)
                (return (Err (ObjectLimit))))
              (let
                [id
                  (try (identity format (entry-kind entry.code) (& entry.body)))]
                (set!
                  entry.object
                  (git.GitObjectRecord
                    id
                    (entry-kind entry.code)
                    (replace! entry.body "")))
                (set! entry.depth 0)
                (+= budget.object-bytes size)
                (-= graph.remaining 1)
                (try
                  (publish!
                    (&mut graph)
                    (& entries)
                    (&mut slots)
                    i
                    true
                    (& limits.delta)
                    (&mut budget.delta)
                    checkpoint)))))))
      (try
        (drain!
          format
          (&mut graph)
          (&mut entries)
          (&mut slots)
          thin
          limits
          (&mut budget)
          checkpoint))
      (when
        (and (> graph.remaining 0) (> (length thin) 0))
        (try
          (seed-thin!
            format
            (&mut graph)
            (& entries)
            thin
            limits
            (&mut budget)
            checkpoint))
        (try
          (drain!
            format
            (&mut graph)
            (&mut entries)
            (&mut slots)
            thin
            limits
            (&mut budget)
            checkpoint))
        (try
          (check-thin-overlap
            thin
            (& entries)
            (& slots)
            (& limits.delta)
            (&mut budget.delta)
            checkpoint)))
      (when
        (> graph.remaining 0)
        (return
          (Err
            (if (> graph.blocked 0)
              (DeltaLimit)
              (IncompleteDeltaGraph)))))
      (unless (checkpoint) (return (Err (Cancelled))))
      (Ok (GitPackStore format entries slots)))))

(define (object-count [store : (& store GitPackStore)]) : i64
  (array-length store.entries))

(define (object-offset [store : (& store GitPackStore)] [index : i64]) : i64
  (if (or (< index 0) (>= index (object-count store)))
    -1
    (array-ref store.entries index).offset))

(define (lookup-offset [store : (& store GitPackStore)] [offset : i64]) : (GitPackLookup
    store)
  (let
    [index (tuple-ref (offset-probe (& store.entries) offset) 0)]
    (if (< index 0)
      (Missing)
      (Found (& (array-ref store.entries index).object)))))

(define (lookup-id
  [store : (& store GitPackStore)]
  [id : (& id git.GitObjectId)]) : (GitPackLookup store)
  (when
    (or
      (= (object-count store) 0)
      (not (git.git-object-id-valid? (format-copy (& store.format)) id)))
    (return (Missing)))
  (let
    [probe
      (id-probe
        (& store.entries)
        (& store.ids)
        (& id.binary)
        (array-length store.ids))]
    [index (- (array-ref store.ids (tuple-ref probe 0)) 1)]
    (if (< index 0)
      (Missing)
      (Found (& (array-ref store.entries index).object)))))