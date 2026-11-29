;; The owned GNU and Microsoft archive profiles share one layout pass.
(import compiler_backend_state as target)
(import compiler_object_archive as object)
(import linker_archive_core as core)
(import linker_archive_output as output)
(import stdlib.byte_buf as buf)
(import stdlib.hashmap)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import (hashmap.hashmap String i64) as name_offsets)

(define (profile-name [format : target.CompilerBackendTarget]) : String
  (match format
    [(Linux) "gnu-ar-v1"]
    [(Windows) "ms-coff-lib-v1"]))

(define max-archive-members : i64
  65535)
(define max-archive-bytes : i64
  536870912)

(define (default-limits) : core.ArchiveLimits
  (core.ArchiveLimits max-archive-bytes 65538 8388608 3 262144 65539 4294967296))

(define directory-name : String
  "/               ")
(define names-name : String
  "//              ")

(define (profile [windows? : bool]) : core.ArchiveProfile
  (let
    [names (__tl_make-array String 2)]
    (set! (array-ref names 0) (string.copy (& directory-name)))
    (set! (array-ref names 1) (string.copy (& names-name)))
    (core.ArchiveProfile
      (if windows?
        2
        1)
      (array
        (core.ArchiveNumberRule 10 false 0)
        (core.ArchiveNumberRule 10 false 0)
        (core.ArchiveNumberRule 10 false 0)
        (core.ArchiveNumberRule 8 false 420)
        (core.ArchiveNumberRule 10 false 4294967295))
      names
      true
      false)))

(defstruct SymbolPosition
  (member i64)
  (symbol i64))

(defstruct Layout
  (headers (__tl_dyn-array i64))
  (names (__tl_dyn-array i64))
  (long-size i64)
  (first-size i64)
  (second-size i64)
  (symbols i64)
  (total i64))

(defenum ResultLayout
  (Ok Layout)
  (Err String))

(defenum ResultArchive
  (Ok buf.ByteBuf)
  (Err String))

(define (member-size [payload : i64]) : i64
  (+ 60 (+ payload (% payload 2))))

(define (supported-payload? [bytes : (& str)] [windows? : bool]) : bool
  (and
    (not (string.is-string-prefix-at bytes "!<arch>\n" 0))
    (not (string.is-string-prefix-at bytes "!<thin>\n" 0))
    (not
      (and
        windows?
        (>= (string.string-length bytes) 4)
        (= (cast (string.string-ref bytes 0) : u8) (cast 0 : u8))
        (= (cast (string.string-ref bytes 1) : u8) (cast 0 : u8))
        (= (cast (string.string-ref bytes 2) : u8) (cast 255 : u8))
        (= (cast (string.string-ref bytes 3) : u8) (cast 255 : u8))))))

(define (member-error [ordinal : i64] [message : String]) : String
  (str_cat.str-cat "archive member " (string.int->string ordinal) ": " message))

(define (layout
  [members : (& m (Slice object.Member))]
  [windows? : bool]
  [limits : (& core.ArchiveLimits)]) : ResultLayout
  (let
    [count (array-length members)]
    [base-specials : i64
      (if windows?
        2
        (if (> count 0)
          1
          0))]
    [cap : i64
      (if (< limits.max-input-bytes 4294967295)
        limits.max-input-bytes
        4294967295)]
    (unless (core.valid-limits? limits) (return (Err "invalid archive limits")))
    (when
      (or
        (> count (- limits.max-members base-specials))
        (> count (/ limits.max-retained-bytes core.retained-member-bytes))
        (> count max-archive-members))
      (return (Err "archive member count exceeds profile limit")))
    (when
      (> (+ 32 (* count 152)) limits.max-work)
      (return (Err "archive member layout exceeds work limit")))
    (let
      [headers (__tl_make-array i64 count)]
      [names (__tl_make-array i64 count)]
      [known (name_offsets.new)]
      [long-size : i64 0]
      [symbol-count : i64 0]
      [symbol-bytes : i64 0]
      [max-symbol-size : i64 0]
      [body-size : i64 0]
      [long-end : i64
        (if windows?
          1
          2)]
      (for [i (iterator.range 0 count)]
        (let
          [member : (& m object.Member) (& (array-ref members i))]
          [name (& member.name)]
          [name-size (string.string-length name)]
          [bytes (& member.object.bytes)]
          [size (string.string-length bytes)]
          [symbols (& member.object.exports.symbols)]
          (unless
            (and
              (=
                windows?
                (match member.target
                  [(Windows) true]
                  [(Linux) false]))
              (object.valid-member-name? name)
              (supported-payload? bytes windows?))
            (return
              (Err (member-error i "invalid name, object format or payload"))))
          (when
            (or
              (< (- cap body-size) 60)
              (> (+ size (% size 2)) (- (- cap body-size) 60)))
            (return (Err (member-error i "archive size exceeds profile limit"))))
          (set! (array-ref headers i) body-size)
          (+= body-size (member-size size))
          (set! (array-ref names i) -1)
          (when
            (> name-size 15)
            (let
              [old
                (name_offsets.lookup-value-or
                  (name_offsets.get-borrowed (& known) name)
                  -1)]
              (if (>= old 0)
                (set! (array-ref names i) old)
                (begin
                  (set! (array-ref names i) long-size)
                  (name_offsets.insert-ref!
                    (&mut known)
                    (string.copy name)
                    long-size)
                  (+= long-size (+ name-size long-end))))))
          (when
            (or
              (< symbols.len 0)
              (> symbols.len (array-length symbols.slots))
              (> symbols.len (- limits.max-index-entries symbol-count))
              (> symbols.len (- object.max-symbols symbol-count)))
            (return
              (Err
                (member-error i "archive symbol count exceeds profile limit"))))
          (+= symbol-count symbols.len)
          (let
            [known-exports (name_offsets.with-capacity symbols.len)]
            [previous-ordinal : i64 -1]
            [before symbol-bytes]
            (for [j (iterator.range 0 symbols.len)]
              (let
                [name (& (array-ref symbols.slots j).name)]
                [ordinal (array-ref symbols.slots j).ordinal]
                [size (string.string-length name)]
                (unless
                  (and
                    (<= size (- object.max-name-bytes symbol-bytes))
                    (> ordinal previous-ordinal)
                    (object.valid-export-name? name))
                  (return
                    (Err
                      (member-error
                        i
                        (str_cat.str-cat
                          "invalid export or archive symbol name budget exceeded at index "
                          (string.int->string j))))))
                (let
                  [first
                    (name_offsets.lookup-value-or
                      (name_offsets.get-borrowed (& known-exports) name)
                      -1)]
                  (when
                    (>= first 0)
                    (return
                      (Err
                        (member-error
                          i
                          (str_cat.str-cat
                            "duplicate export at symbol ordinals "
                            (string.int->string first)
                            " and "
                            (string.int->string ordinal))))))
                  (name_offsets.insert-ref!
                    (&mut known-exports)
                    (string.copy name)
                    ordinal))
                (set! previous-ordinal ordinal)
                (when (> size max-symbol-size) (set! max-symbol-size size))
                (+= symbol-bytes size)))
            (unless
              (= member.object.exports.name-bytes (- symbol-bytes before))
              (return
                (Err (member-error i "inconsistent export name byte count")))))))
      (let
        [first-size
          (if (> base-specials 0)
            (+ 4 (+ (* symbol-count 5) symbol-bytes))
            0)]
        [second-size
          (if windows?
            (+ 8 (+ (* count 4) (+ (* symbol-count 3) symbol-bytes)))
            0)]
        [specials
          (+
            base-specials
            (if (> long-size 0)
              1
              0))]
        [start
          (+
            8
            (+
              (if (> first-size 0)
                (member-size first-size)
                0)
              (+
                (if windows?
                  (member-size second-size)
                  0)
                (if (> long-size 0)
                  (member-size long-size)
                  0))))]
        [total (+ start body-size)]
        ;; 18 merge passes suffice for the profile symbol-count ceiling.
        [sort-work
          (if windows?
            (* 36 (* symbol-count (+ 1 max-symbol-size)))
            0)]
        (when
          (or
            (> total cap)
            (> specials limits.max-special-members)
            (> (+ count specials) limits.max-members)
            (>
              (+ count specials)
              (/ limits.max-retained-bytes core.retained-member-bytes))
            (>
              (+ sort-work (* total 4) (* (+ count specials) 152) 32)
              limits.max-work))
          (return (Err "archive layout exceeds size, member or work limit")))
        (for [i (iterator.range 0 count)]
          (+= (array-ref headers i) start))
        (Ok
          (Layout
            headers
            names
            long-size
            first-size
            second-size
            symbol-count
            total))))))

(define (append-int [bytes : buf.ByteBuf] [n : i64] [width : i64] [big? : bool]) : buf.ByteBuf
  (for [i (iterator.range 0 width)]
    (let
      [shift
        (*
          8
          (if big?
            (- (- width 1) i)
            i))]
      (set! bytes (buf.push bytes (cast (bit-and (shr n shift) 255) : u8)))))
  bytes)

(define (append-name [bytes : buf.ByteBuf] [s : (& str)] [terminator : i64]) : buf.ByteBuf
  (buf.push
    (buf.append-bytes bytes (buf.str-as-bytes s))
    (cast terminator : u8)))

(define (positions [members : (& m (Slice object.Member))] [count : i64]) : (__tl_dyn-array
    SymbolPosition)
  (let
    [rows (__tl_make-array SymbolPosition count)]
    [n : i64 0]
    (for [i (iterator.range 0 (length members))]
      (for [j
        (iterator.range 0 (array-ref members i).object.exports.symbols.len)]
        (set! (array-ref rows n) (SymbolPosition i j))
        (+= n 1)))
    rows))

(define (symbol-name
  [members : (& m (Slice object.Member))]
  [row : SymbolPosition]) : (& m str)
  (&
    (array-ref
      (array-ref members row.member).object.exports.symbols.slots
      row.symbol).name))

;; Merge references to the original rows. Equal names retain first-index
;; order, so neither spelling nor member order is lost.
(define (sorted-positions
  [members : (& m (Slice object.Member))]
  [rows : (__tl_dyn-array SymbolPosition)]) : (__tl_dyn-array SymbolPosition)
  (let
    [count (array-length rows)]
    [scratch (__tl_make-array SymbolPosition count)]
    [width : i64 1]
    (while (< width count)
      (let
        [start : i64 0]
        (while (< start count)
          (let
            [mid
              (if (< (+ start width) count)
                (+ start width)
                count)]
            [end
              (if (< (+ mid width) count)
                (+ mid width)
                count)]
            [left start]
            [right mid]
            (for [i (iterator.range start end)]
              (if (and
                (< right end)
                (or
                  (>= left mid)
                  (sort.string-less-borrowed?
                    (symbol-name members (array-ref rows right))
                    (symbol-name members (array-ref rows left)))))
                (begin
                  (set! (array-ref scratch i) (array-ref rows right))
                  (+= right 1))
                (begin
                  (set! (array-ref scratch i) (array-ref rows left))
                  (+= left 1))))
            (set! start end)))
        (set! scratch (replace! rows scratch))
        (set! width (* width 2))))
    rows))

(define (first-directory
  [members : (& m (Slice object.Member))]
  [plan : (& Layout)]) : String
  (let
    [bytes (append-int (buf.with-capacity plan.first-size) plan.symbols 4 true)]
    (for [i (iterator.range 0 (length members))]
      (for [_j
        (iterator.range 0 (array-ref members i).object.exports.symbols.len)]
        (set! bytes (append-int bytes (array-ref plan.headers i) 4 true))))
    (for [i (iterator.range 0 (length members))]
      (let
        [member : (& m object.Member) (& (array-ref members i))]
        [symbols (& member.object.exports.symbols)]
        (for [j (iterator.range 0 symbols.len)]
          (set!
            bytes
            (append-name bytes (& (array-ref symbols.slots j).name) 0)))))
    (buf.to-string bytes)))

(define (second-directory
  [members : (& m (Slice object.Member))]
  [plan : (& Layout)]) : String
  (let
    [count (length members)]
    [rows (sorted-positions members (positions members plan.symbols))]
    [bytes (append-int (buf.with-capacity plan.second-size) count 4 false)]
    (for [i (iterator.range 0 count)]
      (set! bytes (append-int bytes (array-ref plan.headers i) 4 false)))
    (set! bytes (append-int bytes plan.symbols 4 false))
    (for [i (iterator.range 0 plan.symbols)]
      (set! bytes (append-int bytes (+ 1 (array-ref rows i).member) 2 false)))
    (for [i (iterator.range 0 plan.symbols)]
      (set!
        bytes
        (append-name bytes (symbol-name members (array-ref rows i)) 0)))
    (buf.to-string bytes)))

(define (long-names
  [members : (& m (Slice object.Member))]
  [plan : (& Layout)]
  [windows? : bool]) : String
  (let
    [bytes (buf.with-capacity plan.long-size)]
    (for [i (iterator.range 0 (length members))]
      (when
        (= (array-ref plan.names i) (buf.len bytes))
        (let
          [member : (& m object.Member) (& (array-ref members i))]
          [name (& member.name)]
          (set!
            bytes
            (append-name
              bytes
              name
              (if windows?
                0
                47)))
          (unless windows? (set! bytes (buf.push bytes (cast 10 : u8)))))))
    (buf.to-string bytes)))

(define (raw-name [name : (& str)] [long-offset : i64]) : String
  (let
    [spelling
      (if (>= long-offset 0)
        (str_cat.str-cat "/" (string.int->string long-offset))
        (str_cat.str-cat (string.copy name) "/"))]
    [padding (- 16 (string.string-length (& spelling)))]
    (str_cat.str-cat spelling (string.substring "                " 0 padding))))

(define (special-count [plan : (& Layout)] [windows? : bool]) : i64
  (+
    (if (> plan.first-size 0)
      1
      0)
    (+
      (if windows?
        1
        0)
      (if (> plan.long-size 0)
        1
        0))))

(define (encode
  [members : (__tl_dyn-array object.Member)]
  [format : target.CompilerBackendTarget]
  [limits : core.ArchiveLimits]) : ResultArchive
  (let
    [windows?
      (match format
        [(Windows) true]
        [(Linux) false])]
    [view (slice-view members 0 (array-length members))]
    [plan (try (layout view windows? (& limits)))]
    [count (length view)]
    [prefix (special-count (& plan) windows?)]
    [rows (__tl_make-array output.ArchiveEncodeMember (+ prefix count))]
    [special-meta : (Array i64 4) (array 0 0 0 0)]
    (when
      (> plan.first-size 0)
      (set!
        (array-ref rows 0)
        (output.ArchiveEncodeMember
          (string.copy (& directory-name))
          special-meta
          (first-directory view (& plan)))))
    (when
      windows?
      (set!
        (array-ref rows 1)
        (output.ArchiveEncodeMember
          (string.copy (& directory-name))
          special-meta
          (second-directory view (& plan)))))
    (when
      (> plan.long-size 0)
      (set!
        (array-ref rows (- prefix 1))
        (output.ArchiveEncodeMember
          (string.copy (& names-name))
          special-meta
          (long-names view (& plan) windows?))))
    (for [i (iterator.range 0 count)]
      (let
        [member
          (replace!
            (array-ref members i)
            (object.Member "" format (object.Object "" (object.empty-summary))))]
        (set!
          (array-ref rows (+ prefix i))
          (output.ArchiveEncodeMember
            (raw-name (& member.name) (array-ref plan.names i))
            (array 0 0 0 420)
            member.object.bytes))))
    (match (output.encode-buffer
      (slice-view rows 0 (array-length rows))
      (core.ArchiveIdentity 0 0)
      (& (profile windows?))
      limits)
      [(Buffer bytes) (Ok bytes)]
      [(BufferFailed failure)
        (Err
          (str_cat.str-cat
            (member-error failure.ordinal "invalid archive layout at byte ")
            (string.int->string failure.offset)))])))

(defenum RowCheck
  (ValidRow)
  (InvalidRow core.ArchiveErrorKind i64))

(define (first-mismatch [bytes : (& str)] [expected : (& str)] [offset : i64]) : i64
  (let
    [length (string.string-length bytes)]
    (for [i (iterator.range 0 (string.string-length expected))]
      (let
        [at (+ offset i)]
        (when
          (or
            (>= at length)
            (!= (string.string-ref bytes at) (string.string-ref expected i)))
          (return at))))
    offset))

(define (verify-row
  [bytes : (& str)]
  [member : (& core.ArchiveMember)]
  [name : (& str)]
  [metadata : (& (Array i64 4))]
  [payload : (& str)]
  [profile : (& core.ArchiveProfile)]
  [kind : core.ArchiveErrorKind]) : RowCheck
  (let
    [header
      (buf.to-string
        (output.append-header
          (buf.with-capacity 60)
          name
          metadata
          (string.string-length payload)
          profile))]
    [start member.id.header-offset]
    (unless
      (string.is-string-prefix-at bytes (& header) start)
      (let
        [mismatch (first-mismatch bytes (& header) start)]
        (return
          (InvalidRow
            (if (< mismatch (+ start 16))
              (BadName)
              (BadNumeric))
            mismatch))))
    (unless
      (string.is-string-prefix-at bytes payload member.payload-offset)
      (return
        (InvalidRow kind (first-mismatch bytes payload member.payload-offset))))
    (ValidRow)))

;; Verify a known producer plan. The scanner preserves stable physical IDs
;; and borrowed payload spans. A matching envelope alone is not provenance.
(define (decode
  [bytes : (& input str)]
  [members : (& m (Slice object.Member))]
  [format : target.CompilerBackendTarget]
  [identity : core.ArchiveIdentity]
  [limits : core.ArchiveLimits]) : (core.ArchiveScanResult input)
  (let
    [windows?
      (match format
        [(Windows) true]
        [(Linux) false])]
    [profile (profile windows?)]
    [plan
      (match (layout members windows? (& limits))
        [(Ok plan) plan]
        [(Err _)
          (return
            (ScanFailed (core.ArchiveError (InvalidEncoder) identity -1 0)))])]
    [prefix (special-count (& plan) windows?)]
    [count (length members)]
    (match (core.scan bytes identity (& profile) limits)
      [(ScanFailed error) (ScanFailed error)]
      [(Scanned directory)
        (when
          (or
            (!= plan.total (string.string-length bytes))
            (!= (+ prefix count) (array-length directory.members)))
          (return
            (ScanFailed
              (core.ArchiveError
                (PayloadRange)
                identity
                -1
                (string.string-length bytes)))))
        (let
          [special : (Array i64 4) (array 0 0 0 0)]
          [ordinary : (Array i64 4) (array 0 0 0 420)]
          (for [i (iterator.range 0 prefix)]
            (let
              [member (& (array-ref directory.members i))]
              [long? (and (> plan.long-size 0) (= i (- prefix 1)))]
              [name
                (if long?
                  (string.copy (& names-name))
                  (string.copy (& directory-name)))]
              [payload
                (cond
                  [long? (long-names members (& plan) windows?)]
                  [(= i 0) (first-directory members (& plan))]
                  [else (second-directory members (& plan))])]
              (match (verify-row
                bytes
                member
                (& name)
                (& special)
                (& payload)
                (& profile)
                (InvalidIndexTarget))
                [(ValidRow) unit]
                [(InvalidRow kind offset)
                  (return
                    (ScanFailed (core.ArchiveError kind identity i offset)))])))
          (for [i (iterator.range 0 count)]
            (let
              [ordinal (+ prefix i)]
              [member (& (array-ref directory.members ordinal))]
              [expected : (& m object.Member) (& (array-ref members i))]
              [name (raw-name (& expected.name) (array-ref plan.names i))]
              (unless
                (= member.id.header-offset (array-ref plan.headers i))
                (return
                  (ScanFailed
                    (core.ArchiveError
                      (InvalidMember)
                      identity
                      ordinal
                      member.id.header-offset))))
              (match (verify-row
                bytes
                member
                (& name)
                (& ordinary)
                (& expected.object.bytes)
                (& profile)
                (PayloadRange))
                [(ValidRow) unit]
                [(InvalidRow kind offset)
                  (return
                    (ScanFailed
                      (core.ArchiveError kind identity ordinal offset)))])))
          (Scanned directory))])))