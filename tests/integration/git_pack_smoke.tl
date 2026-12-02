(import git_object_core as git)
(import git_pack_core as pack)
(import git_pack_fixtures as fixtures)
(import stdlib.byte_buf as bytes)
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
    (set! limits.max-inflate-work 35000)
    (unless
      (expect-failure wide input limits (& empty) any-error)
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