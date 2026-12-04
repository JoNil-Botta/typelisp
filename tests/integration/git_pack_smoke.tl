(import git_object_core as git)
(import git_pack_core as pack)
(import git_pack_fixtures as fixtures)
(import stdlib.byte_buf as bytes)
(import stdlib.byte_buf_core as builder)
(import stdlib.compress.adler32)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)

(define (from-hex [hex : (& hex str)]) : bytes.ByteBuf
  (let
    [length (/ (string.string-length hex) 2)]
    [out (bytes.from-array (__tl_make-array u8 length))]
    (for [i (iterator.range 0 length)]
      (bytes.bytes-set!
        (bytes.as-mut-bytes (&mut out))
        i
        (cast
          (+
            (* 16 (git.git-object-hex-digit (git.git-object-byte hex (* i 2))))
            (git.git-object-hex-digit (git.git-object-byte hex (+ (* i 2) 1))))
          : u8)))
    out))

(define (repo-format [wide : bool]) : git.GitObjectFormat
  (if wide
    (Sha256)
    (Sha1)))

(define (proceed) : bool
  true)

(define (stop) : bool
  false)

(define (ended? [step : (& step pack.GitPackStep)] [count : i64]) : bool
  (and
    (= step.consumed count)
    (match (& step.progress)
      [(PackEnd) true]
      [_ false])))

(define (awaiting? [step : (& step pack.GitPackStep)] [count : i64]) : bool
  (and
    (= step.consumed count)
    (match (& step.progress)
      [(NeedInput) true]
      [_ false])))

(define (check-mixed [store : (& store pack.GitPackStore)] [wide : bool]) : bool
  (unless (= (pack.object-count store) 5) (return false))
  (let
    [first (pack.object-offset store 0)]
    [second (pack.object-offset store 1)]
    [third (pack.object-offset store 2)]
    [fourth (pack.object-offset store 3)]
    [fifth (pack.object-offset store 4)]
    [tip
      (match (git.git-object-id-from-hex
        (repo-format wide)
        (fixtures.mixed-tip wide))
        [(Ok oid) oid]
        [_ (return false)])]
    (and
      (= first 12)
      (< first second)
      (< second third)
      (< third fourth)
      (< fourth fifth)
      (match (pack.lookup-offset store first)
        [(Found obj) (string.eq (& obj.content) "hello world")]
        [_ false])
      (match (pack.lookup-offset store (+ first 1))
        [(Missing) true]
        [_ false])
      (match (pack.lookup-offset store second)
        [(Found obj) (string.eq (& obj.content) "hello world!")]
        [_ false])
      (match (pack.lookup-offset store third)
        [(Found obj) (string.eq (& obj.content) "hello")]
        [_ false])
      (match (pack.lookup-offset store fourth)
        [(Found obj) (= (string.string-length (& obj.content)) 0)]
        [_ false])
      (match (pack.lookup-offset store fifth)
        [(Found obj) (string.eq (& obj.content) "hello")]
        [_ false])
      (match (pack.lookup-id store (& tip))
        [(Found obj) (string.eq (& obj.content) "hello world!")]
        [_ false]))))

(define (split-test [wide : bool] [input : (& input bytes)] [split : i64]) : bool
  (let
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [reader
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    [size (bytes.bytes-length input)]
    [first
      (pack.feed! (&mut reader) (bytes.bytes-slice-view input 0 split) proceed)]
    (unless
      (if (= split size)
        (ended? (& first) split)
        (awaiting? (& first) split))
      (return false))
    (unless
      (ended?
        (&
          (pack.feed!
            (&mut reader)
            (bytes.bytes-slice-view input split (- size split))
            proceed))
        (- size split))
      (return false))
    (match (pack.finish reader (& empty) proceed)
      [(Ok store) (check-mixed (& store) wide)]
      [_ false])))

(define (bytewise-test [wide : bool] [input : (& input bytes)]) : bool
  (let
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [reader
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    [size (bytes.bytes-length input)]
    (for [i (iterator.range 0 size)]
      (let
        [step
          (pack.feed! (&mut reader) (bytes.bytes-slice-view input i 1) proceed)]
        (unless
          (if (= (+ i 1) size)
            (ended? (& step) 1)
            (awaiting? (& step) 1))
          (return false))))
    (match (pack.finish reader (& empty) proceed)
      [(Ok store) (check-mixed (& store) wide)]
      [_ false])))

(define (blob [altered : bool]) : String
  (let
    [out (bytes.with-capacity 3200)]
    (for [_index
      (iterator.range
        0
        (if altered
          127
          128))]
      (set! out (bytes.append-string out "line with common content\n")))
    (when altered (set! out (bytes.append-string out "updated\n")))
    (bytes.to-string out)))

(define (lookup-kind
  [store : (& store pack.GitPackStore)]
  [wide : bool]
  [hex : (& hex str)]) : i64
  (let
    [oid
      (match (git.git-object-id-from-hex (repo-format wide) hex)
        [(Ok id) id]
        [_ (return 0)])]
    (match (pack.lookup-id store (& oid))
      [(Found obj)
        (match (& obj.kind)
          [(Commit) 1]
          [(Tree) 2]
          [(Blob) 3]
          [(Tag) 4])]
      [_ 0])))

(define (host-test
  [wide : bool]
  [hex : (& hex str)]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [is-thin : bool]) : bool
  (let
    [input (from-hex hex)]
    [reader
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    (unless
      (ended?
        (& (pack.feed-exact! (&mut reader) (bytes.as-bytes (& input)) proceed))
        (bytes.len (& input)))
      (return false))
    (match (pack.finish reader thin proceed)
      [(Ok store)
        (let
          [tip
            (match (git.git-object-id-from-hex
              (repo-format wide)
              (fixtures.host-result-id wide))
              [(Ok oid) oid]
              [_ (return false)])]
          (and
            (=
              (pack.object-count (& store))
              (if is-thin
                3
                7))
            (= (lookup-kind (& store) wide (fixtures.host-commit-id wide)) 1)
            (= (lookup-kind (& store) wide (fixtures.host-tree-id wide)) 2)
            (=
              (lookup-kind (& store) wide (fixtures.host-tag-id wide))
              (if is-thin
                0
                4))
            (=
              (lookup-kind (& store) wide (fixtures.host-base-id wide))
              (if is-thin
                0
                3))
            (match (pack.lookup-id (& store) (& tip))
              [(Found obj)
                (and
                  (string.eq (& obj.content) (blob true))
                  (match (& obj.kind)
                    [(Blob) true]
                    [_ false]))]
              [_ false])))]
      [_ false])))

(define (expect-failure
  [wide : bool]
  [input : (& input bytes)]
  [limits : pack.GitPackLimits]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [expected : (-> (& pack.GitPackError) bool)]) : bool
  (let
    [reader
      (match (pack.new (repo-format wide) limits)
        [(Ok reader) reader]
        [_ (return false)])]
    (pack.feed-exact! (&mut reader) input proceed)
    (match (pack.finish reader thin proceed)
      [(Err error) (expected (& error))]
      [_ false])))

(define (any-error [error : (& pack.GitPackError)]) : bool
  (match error
    [_ true]))

(define (incomplete? [error : (& pack.GitPackError)]) : bool
  (match error
    [(IncompleteDeltaGraph) true]
    [_ false]))

(define (invalid-base? [error : (& pack.GitPackError)]) : bool
  (match error
    [(InvalidBase) true]
    [_ false]))

(define (truncated? [error : (& pack.GitPackError)]) : bool
  (match error
    [(Truncated) true]
    [_ false]))

(define (extra-bytes? [error : (& pack.GitPackError)]) : bool
  (match error
    [(ExtraBytes) true]
    [_ false]))

(define (ratio? [error : (& pack.GitPackError)]) : bool
  (match error
    [(Inflater detail)
      (match (& detail.kind)
        [(RatioLimit) true]
        [_ false])]
    [_ false]))

(define (work-limit? [error : (& pack.GitPackError)]) : bool
  (match error
    [(Inflater detail)
      (match (& detail.kind)
        [(WorkLimit) true]
        [_ false])]
    [_ false]))

(define (mutated? [wide : bool] [inputs : (& inputs bytes)] [index : i64]) : bool
  (let
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [changed (bytes.from-bytes inputs)]
    (bytes.bytes-set!
      (bytes.as-mut-bytes (&mut changed))
      index
      (bit-xor (bytes.bytes-ref inputs index) (cast 1 : u8)))
    (expect-failure
      wide
      (bytes.as-bytes (& changed))
      (pack.default-limits)
      (& empty)
      any-error)))

(define (prefix-rejected? [wide : bool] [input : (& input bytes)]) : bool
  (let
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    (expect-failure wide input (pack.default-limits) (& empty) truncated?)))

(define (mutation-test [wide : bool] [inputs : (& inputs bytes)]) : bool
  (for [i (iterator.range 0 (bytes.bytes-length inputs))]
    (unless (with-arena staging (mutated? wide inputs i)) (return false))
    (unless
      (with-arena
        staging
        (prefix-rejected? wide (bytes.bytes-slice-view inputs 0 i)))
      (return false)))
  true)

(define (suffix-test [wide : bool]) : bool
  (let
    [hex (fixtures.mixed wide)]
    [input (from-hex (& hex))]
    [size (bytes.len (& input))]
    [combined (bytes.append-string input "suffix")]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [reader
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    (and
      (ended?
        (& (pack.feed! (&mut reader) (bytes.as-bytes (& combined)) proceed))
        size)
      (= (bytes.ref (& combined) size) 115)
      (match (pack.finish reader (& empty) proceed)
        [(Ok store) (check-mixed (& store) wide)]
        [_ false])
      (expect-failure
        wide
        (bytes.as-bytes (& combined))
        (pack.default-limits)
        (& empty)
        extra-bytes?))))

(define (cancel-test [wide : bool] [input : (& input bytes)]) : bool
  (let
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [reader
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    [other
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    [size (bytes.bytes-length input)]
    (and
      (awaiting?
        (&
          (pack.feed! (&mut reader) (bytes.bytes-slice-view input 0 19) proceed))
        19)
      (match (pack.feed!
        (&mut reader)
        (bytes.bytes-slice-view input 19 (- size 19))
        stop)
        [(pack.GitPackStep accepted progress)
          (and
            (= accepted 0)
            (match (& progress)
              [(Error e)
                (match e
                  [(Cancelled) true]
                  [_ false])]
              [_ false]))])
      (match (pack.finish reader (& empty) proceed)
        [(Err (Cancelled)) true]
        [_ false])
      (ended? (& (pack.feed! (&mut other) input proceed)) size)
      (match (pack.finish other (& empty) stop)
        [(Err (Cancelled)) true]
        [_ false]))))

(define (independent-readers-test [wide : bool] [input : (& input bytes)]) : bool
  (let
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [abandoned
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    [other
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    [first (bytes.bytes-slice-view input 0 19)]
    [rest (bytes.bytes-slice-view input 19 (- (bytes.bytes-length input) 19))]
    (unless
      (and
        (awaiting? (& (pack.feed! (&mut abandoned) first proceed)) 19)
        (awaiting? (& (pack.feed! (&mut other) first proceed)) 19))
      (return false))
    (and
      (match (pack.finish abandoned (& empty) proceed)
        [(Err (Truncated)) true]
        [_ false])
      (ended?
        (& (pack.feed! (&mut other) rest proceed))
        (bytes.bytes-length rest))
      (match (pack.finish other (& empty) proceed)
        [(Ok store) (check-mixed (& store) wide)]
        [_ false]))))

(define (caps-test [wide : bool] [input : (& input bytes)]) : bool
  (let
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [limits (pack.default-limits)]
    (set! limits.max-index-bytes 1)
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.max-pack-bytes (- (bytes.bytes-length input) 1))
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.max-entries 4)
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.max-inflated-bytes 5)
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.max-object-bytes-total 5)
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.inflate.max-input 9)
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.max-inflate-work 8)
    (unless
      (expect-failure wide input limits (& empty) work-limit?)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.delta.max-total-work 1)
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.delta.max-depth 1)
    (unless
      (expect-failure wide input limits (& empty) any-error)
      (return false))
    (set! limits (pack.default-limits))
    (set! limits.inflate.ratio 4)
    (set! limits.inflate.startup-bytes 0)
    (let
      [bomb (from-hex (fixtures.bomb wide))]
      (expect-failure wide (bytes.as-bytes (& bomb)) limits (& empty) ratio?))))

(define (bad-fixture?
  [wide : bool]
  [hex : (& hex str)]
  [expected : (-> (& pack.GitPackError) bool)]) : bool
  (let
    [input (from-hex hex)]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    (expect-failure
      wide
      (bytes.as-bytes (& input))
      (pack.default-limits)
      (& empty)
      expected)))

(define (thin-failure?
  [wide : bool]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [expected : (-> (& pack.GitPackError) bool)]) : bool
  (let
    [input (from-hex (fixtures.host-thin wide))]
    (expect-failure
      wide
      (bytes.as-bytes (& input))
      (pack.default-limits)
      thin
      expected)))

(define (empty-test [wide : bool]) : bool
  (let
    [input (from-hex (fixtures.empty-pack wide))]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [reader
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    (unless
      (ended?
        (& (pack.feed-exact! (&mut reader) (bytes.as-bytes (& input)) proceed))
        (bytes.len (& input)))
      (return false))
    (match (pack.finish reader (& empty) proceed)
      [(Ok store)
        (and
          (= (pack.object-count (& store)) 0)
          (= (pack.object-offset (& store) 0) -1)
          (match (pack.lookup-offset (& store) 12)
            [(Missing) true]
            [_ false]))]
      [_ false])))

(define (large-member-test [wide : bool] [bytewise : bool]) : bool
  (let
    [input (from-hex (fixtures.bomb wide))]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [reader
      (match (pack.new (repo-format wide) (pack.default-limits))
        [(Ok reader) reader]
        [_ (return false)])]
    [size (bytes.len (& input))]
    [offset : i64 0]
    (while (< offset size)
      (let
        [count
          (if bytewise
            1
            size)]
        [step
          (pack.feed!
            (&mut reader)
            (bytes.bytes-slice-view (bytes.as-bytes (& input)) offset count)
            proceed)]
        (+= offset count)
        (unless
          (if (= offset size)
            (ended? (& step) count)
            (awaiting? (& step) count))
          (return false))))
    (match (pack.finish reader (& empty) proceed)
      [(Ok store)
        (match (pack.lookup-offset (& store) 12)
          [(Found obj) (= (string.string-length (& obj.content)) 16384)]
          [_ false])]
      [_ false])))

;; Generated fixtures use short RFC 1950 members with one uncompressed block.
(define (push-be32! [out : (&mut builder.ByteBufBuilder)] [value : i64]) : unit
  (for [i (iterator.range 0 4)]
    (builder.byte-buf-builder-push out (cast (shr value (* 8 (- 3 i))) : u8))))

(define (pack-header [count : i64]) : builder.ByteBufBuilder
  (let
    [out (builder.byte-buf-builder-new)]
    (push-be32! (&mut out) 1346454347)
    (push-be32! (&mut out) 2)
    (push-be32! (&mut out) count)
    out))

(define (append-member!
  [out : (&mut builder.ByteBufBuilder)]
  [code : i64]
  [base : (& str)]
  [body : (& str)]) : unit
  (let
    [len (string.string-length body)]
    (when (> len 15) (io.panic "fixture member exceeds a one-byte size"))
    (builder.byte-buf-builder-push out (cast (+ (shl code 4) len) : u8))
    (builder.byte-buf-builder-append-string out (string.copy base))
    (builder.byte-buf-builder-push out 120)
    (builder.byte-buf-builder-push out 1)
    (builder.byte-buf-builder-push out 1)
    (builder.byte-buf-builder-push out (cast len : u8))
    (builder.byte-buf-builder-push out 0)
    (builder.byte-buf-builder-push out (cast (- 255 len) : u8))
    (builder.byte-buf-builder-push out 255)
    (builder.byte-buf-builder-append-string out (string.copy body))
    (push-be32! out (adler32.checksum (bytes.str-as-bytes body)))))

(define (seal-pack [out : (&mut builder.ByteBufBuilder)] [wide : bool]) : bytes.ByteBuf
  (let
    [sum
      (pack.object-digest
        (repo-format wide)
        (builder.byte-buf-builder-finish-string out))]
    (builder.byte-buf-builder-append-string out sum)
    (bytes.from-array (builder.byte-buf-builder-finish-array out))))

(define (small-body [i : i64]) : String
  (string.int->string (+ 1000 i)))

(define (blob-id [wide : bool] [body : (& str)]) : git.GitObjectId
  (match (pack.identity (repo-format wide) (git.Blob) body)
    [(Ok id) id]
    [_ (io.panic "fixture object could not be hashed")]))

(define (literal-delta [i : i64]) : String
  (let
    [prefix (from-hex "040404")]
    (string.concat
      (bytes.bytes-to-string (bytes.as-bytes (& prefix)))
      (small-body i))))

(define (accepts?
  [wide : bool]
  [input : (& input bytes.ByteBuf)]
  [limits : pack.GitPackLimits]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [count : i64]
  [first : i64]) : bool
  (let
    [reader
      (match (pack.new (repo-format wide) limits)
        [(Ok reader) reader]
        [_ (return false)])]
    (unless
      (ended?
        (& (pack.feed-exact! (&mut reader) (bytes.as-bytes input) proceed))
        (bytes.len input))
      (return false))
    (match (pack.finish reader thin proceed)
      [(Ok store)
        (and
          (= (pack.object-count (& store)) count)
          (match (pack.lookup-offset (& store) 12)
            [(Found object) (string.eq (& object.content) (small-body first))]
            [_ false]))]
      [_ false])))

(define (build-and-check
  [wide : bool]
  [out : (&mut builder.ByteBufBuilder)]
  [limits : pack.GitPackLimits]
  [thin : (& thin (Slice git.GitObjectRecord))]
  [count : i64]
  [first : i64]) : bool
  (let
    [input (seal-pack out wide)]
    (accepts? wide (& input) limits thin count first)))

(define (many-stored-test [wide : bool] [count : i64]) : bool
  (let
    [out (pack-header count)]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    (for [i (iterator.range 0 count)]
      (append-member! (&mut out) 3 "" (small-body i)))
    (build-and-check wide (&mut out) (pack.default-limits) (& empty) count 0)))

(define (with-inflate-work [work : i64]) : pack.GitPackLimits
  (let
    [limits (pack.default-limits)]
    (set! limits.max-inflate-work work)
    limits))

;; Member setup is charged per entry, so the aggregate inflate budget sees only
;; data work. Under the old shared charge, 8,200 setups of 721 + 32,768 units
;; exceeded the former 268,435,456 default. Each member's zlib framing alone
;; costs 6 units, so six units per member must still reach WorkLimit.
(define (tiny-members-test [wide : bool]) : bool
  (let
    [count : i64 8200]
    [out (pack-header count)]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    (for [i (iterator.range 0 count)]
      (append-member! (&mut out) 3 "" (small-body i)))
    (let
      [input (seal-pack (&mut out) wide)]
      (and
        (accepts? wide (& input) (pack.default-limits) (& empty) count 0)
        (accepts?
          wide
          (& input)
          (with-inflate-work 268435456)
          (& empty)
          count
          0)
        (expect-failure
          wide
          (bytes.as-bytes (& input))
          (with-inflate-work (* 6 count))
          (& empty)
          work-limit?)))))

(define (history-reuse-test [wide : bool]) : bool
  (let
    [original (from-hex (fixtures.bomb wide))]
    [length
      (-
        (- (bytes.len (& original)) 12)
        (git.git-object-id-bytes (repo-format wide)))]
    [out (pack-header 3)]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    (builder.byte-buf-builder-append-array-range
      (&mut out)
      (& original.slots)
      12
      length)
    (append-member! (&mut out) 3 "" (small-body 0))
    (let
      [last-offset out.len]
      (builder.byte-buf-builder-append-array-range
        (&mut out)
        (& original.slots)
        12
        length)
      (let
        [input (seal-pack (&mut out) wide)]
        [reader
          (match (pack.new (repo-format wide) (pack.default-limits))
            [(Ok reader) reader]
            [_ (return false)])]
        (unless
          (ended?
            (&
              (pack.feed-exact!
                (&mut reader)
                (bytes.as-bytes (& input))
                proceed))
            (bytes.len (& input)))
          (return false))
        (match (pack.finish reader (& empty) proceed)
          [(Ok store)
            (match (pack.lookup-offset (& store) 12)
              [(Found first)
                (match (pack.lookup-offset (& store) last-offset)
                  [(Found last)
                    (and
                      (= (pack.object-count (& store)) 3)
                      (= (string.string-length (& first.content)) 16384)
                      (string.eq (& first.content) (& last.content)))]
                  [_ false])]
              [_ false])]
          [_ false])))))

(define (forward-chain-test [wide : bool]) : bool
  (let
    [count : i64 512]
    [out (pack-header (+ count 1))]
    [limits (pack.default-limits)]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    (set! limits.delta.max-depth count)
    (set! limits.delta.max-total-work 32768)
    (for [i (iterator.range 0 count)]
      (let
        [base (- count (+ i 1))]
        [id (blob-id wide (small-body base))]
        (append-member! (&mut out) 7 (& id.binary) (literal-delta (+ base 1)))))
    (append-member! (&mut out) 3 "" (small-body 0))
    (build-and-check wide (&mut out) limits (& empty) (+ count 1) count)))

(define (many-thin-test [wide : bool]) : bool
  (let
    [count : i64 512]
    [out (pack-header count)]
    [limits (pack.default-limits)]
    [bases (__tl_make-array git.GitObjectRecord count)]
    (set! limits.delta.max-lookups (* count 16))
    (for [i (iterator.range 0 count)]
      (let
        [content (small-body i)]
        [id (blob-id wide (& content))]
        (append-member! (&mut out) 7 (& id.binary) (literal-delta (+ count i)))
        (set! (array-ref bases i) (git.GitObjectRecord id (git.Blob) content))))
    (build-and-check
      wide
      (&mut out)
      limits
      (slice-view bases 0 count)
      count
      count)))

(define (delta-limit? [error : (& pack.GitPackError)]) : bool
  (match error
    [(DeltaLimit) true]
    [_ false]))

;; A -> B -> C -> D with a depth cap of two. A later stored C suffices
;; for REF D only. A thin B also makes C shallower at its original offset.
(define (depth-test [wide : bool] [ofs : bool] [external : bool]) : bool
  (let
    [count : i64
      (if external
        4
        5)]
    [out (pack-header count)]
    [limits (pack.default-limits)]
    [a (blob-id wide (small-body 0))]
    [b (blob-id wide (small-body 1))]
    [c (blob-id wide (small-body 2))]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    (set! limits.delta.max-depth 2)
    (append-member! (&mut out) 3 "" (small-body 0))
    (append-member! (&mut out) 7 (& a.binary) (literal-delta 1))
    (let
      [start out.len]
      (append-member! (&mut out) 7 (& b.binary) (literal-delta 2))
      (if ofs
        (let
          [distance (bytes.from-array (__tl_make-array u8 1))]
          (bytes.bytes-set!
            (bytes.as-mut-bytes (&mut distance))
            0
            (cast (- out.len start) : u8))
          (append-member!
            (&mut out)
            6
            (bytes.bytes-to-string (bytes.as-bytes (& distance)))
            (literal-delta 3)))
        (append-member! (&mut out) 7 (& c.binary) (literal-delta 3))))
    (if external
      (let
        [thin (array (git.GitObjectRecord b (git.Blob) (small-body 1)))]
        (build-and-check wide (&mut out) limits (& thin) count 0))
      (begin
        (append-member! (&mut out) 3 "" (small-body 2))
        (if ofs
          (let
            [input (seal-pack (&mut out) wide)]
            (expect-failure
              wide
              (bytes.as-bytes (& input))
              limits
              (& empty)
              delta-limit?))
          (build-and-check wide (&mut out) limits (& empty) count 0))))))

(define (run-format [wide : bool]) : i64
  (let
    [mixed (from-hex (fixtures.mixed wide))]
    [size (bytes.len (& mixed))]
    [empty : (Array git.GitObjectRecord 0) (make-array git.GitObjectRecord 0)]
    [base-id
      (match (git.git-object-id-from-hex
        (repo-format wide)
        (fixtures.host-base-id wide))
        [(Ok id) id]
        [_ (return 1)])]
    [thin : (Array git.GitObjectRecord 1)
      (array (git.GitObjectRecord base-id (Blob) (blob false)))]
    [wrong-id
      (match (git.git-object-id-from-hex
        (repo-format wide)
        (fixtures.host-base-id wide))
        [(Ok id) id]
        [_ (return 1)])]
    [bad-thin : (Array git.GitObjectRecord 1)
      (array (git.GitObjectRecord wrong-id (Tree) (blob false)))]
    [other-format
      (match (git.git-object-id-from-hex
        (repo-format (not wide))
        (fixtures.host-base-id (not wide)))
        [(Ok id) id]
        [_ (return 1)])]
    [other-thin : (Array git.GitObjectRecord 1)
      (array (git.GitObjectRecord other-format (Blob) (blob false)))]
    (for [i (iterator.range 0 (+ size 1))]
      (with-arena
        staging
        (unless (split-test wide (bytes.as-bytes (& mixed)) i) (return 2))))
    (with-arena
      staging
      (unless (bytewise-test wide (bytes.as-bytes (& mixed))) (return 3)))
    (unless (mutation-test wide (bytes.as-bytes (& mixed))) (return 4))
    (with-arena staging (unless (suffix-test wide) (return 5)))
    (with-arena
      staging
      (unless (cancel-test wide (bytes.as-bytes (& mixed))) (return 6)))
    (with-arena
      staging
      (unless (caps-test wide (bytes.as-bytes (& mixed))) (return 7)))
    (unless
      (host-test wide (fixtures.host-ofs wide) (& empty) false)
      (return 8))
    (unless
      (host-test wide (fixtures.host-ref wide) (& empty) false)
      (return 9))
    (unless
      (host-test wide (fixtures.host-thin wide) (& thin) true)
      (return 10))
    (unless (thin-failure? wide (& empty) incomplete?) (return 11))
    (unless (thin-failure? wide (& bad-thin) invalid-base?) (return 12))
    (unless (thin-failure? wide (& other-thin) invalid-base?) (return 16))
    (unless
      (and
        (bad-fixture? wide (fixtures.bad-magic wide) any-error)
        (bad-fixture? wide (fixtures.bad-version wide) any-error)
        (bad-fixture? wide (fixtures.bad-count wide) any-error)
        (bad-fixture? wide (fixtures.short-count wide) any-error)
        (bad-fixture? wide (fixtures.bad-type wide) any-error)
        (bad-fixture? wide (fixtures.bad-size wide) any-error)
        (bad-fixture? wide (fixtures.size-mismatch wide) any-error)
        (bad-fixture? wide (fixtures.invalid-ofs wide) invalid-base?)
        (bad-fixture? wide (fixtures.bad-ref wide) invalid-base?)
        (bad-fixture? wide (fixtures.bad-delta wide) any-error)
        (bad-fixture? wide (fixtures.bad-checksum wide) any-error)
        (bad-fixture? wide (fixtures.self-reference wide) incomplete?)
        (bad-fixture? wide (fixtures.bad-dictionary wide) any-error))
      (return 13))
    (unless (empty-test wide) (return 14))
    (with-arena staging (unless (large-member-test wide false) (return 17)))
    (with-arena staging (unless (large-member-test wide true) (return 18)))
    (unless
      (bad-fixture? wide (fixtures.mixed (not wide)) any-error)
      (return 15))
    (with-arena staging (unless (many-stored-test wide 4096) (return 19)))
    (with-arena staging (unless (forward-chain-test wide) (return 20)))
    (with-arena staging (unless (many-thin-test wide) (return 21)))
    (with-arena staging (unless (depth-test wide false false) (return 22)))
    (with-arena staging (unless (depth-test wide true false) (return 23)))
    (with-arena staging (unless (depth-test wide true true) (return 24)))
    (with-arena
      staging
      (unless
        (independent-readers-test wide (bytes.as-bytes (& mixed)))
        (return 25)))
    (with-arena staging (unless (history-reuse-test wide) (return 26)))
    (with-arena staging (unless (tiny-members-test wide) (return 27)))
    0))

(define (main) : i64
  (let
    [narrow (with-arena fixtures (run-format false))]
    (when (!= narrow 0) (return narrow))
    (let
      [wide (with-arena fixtures (run-format true))]
      (if (= wide 0)
        42
        (+ wide 50)))))