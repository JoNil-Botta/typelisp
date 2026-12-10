;; The owned GNU and Microsoft archive profiles share one layout pass.
(import compiler_backend_state as target)
(import compiler_object_archive as object)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import linker_archive_core as core)
(import linker_ar_dialect_reader as ar)
(import linker_coff_import_member_writer as imports)
(import linker_coff_object_reader as cor)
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
(define max-format-bytes : i64
  4294967295)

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
        (core.ArchiveNumberRule 10 windows? 0)
        (core.ArchiveNumberRule 10 windows? 0)
        (core.ArchiveNumberRule 10 windows? 0)
        (core.ArchiveNumberRule 8 windows? 420)
        (core.ArchiveNumberRule 10 false 4294967295))
      names
      true
      false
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

(define decoded-member-bytes : i64
  (comptime (size-of (type ar.ArMember))))
(define hint-bytes : i64
  (comptime (size-of (type ar.ArSymbolHint))))
(define order-bytes : i64
  (comptime (* 2 (size-of (type i64)))))

;; The owned reader and writer preflight the same costs. The base covers
;; the container passes, strict headers and claim bits, plus output copies.
(define (base-work [total : i64] [rows : i64]) : i64
  (+ 47 (* 266 rows) (* 4 total)))

(define (name-work [size : i64]) : i64
  (+
    64
    (* 8 size)
    (if (> size 15)
      (+ size 2)
      0)))

(define (long-name-retained [size : i64]) : i64
  (+ 64 size))

(define (index-retained [windows? : bool]) : i64
  (+
    hint-bytes
    order-bytes
    (if windows?
      hint-bytes
      0)))

;; Microsoft import libraries (#11281) have their own budget; the shared
;; default's 8 MiB retained limit held a table to about 21k code exports.
;; It retains what the largest writable library can need: every row of the
;; u16 member space (the three support objects and the member writer's 65532
;; short imports, plus three special members), two index symbols per import
;; and the three support symbols, one long name (the DLL basename, at most
;; 4096 bytes) and the shared index-name budget. Input bytes, members and
;; work keep the default ceilings. The import-library writer admits a table
;; against it. The COFF library reader rescans with it only an archive past the
;; default retained or index budget whose every member is an import member, so
;; it admits what the writer can produce and an object library keeps the
;; default budget.
(define import-library-max-symbols : i64
  (+ 3 (* 2 imports.coff-import-max-exports)))

(define (import-library-limits) : core.ArchiveLimits
  (core.ArchiveLimits
    max-archive-bytes
    65538
    (+
      (* 65538 core.retained-member-bytes)
      (* max-archive-members decoded-member-bytes)
      (long-name-retained imports.coff-import-max-name)
      (* import-library-max-symbols (index-retained true))
      object.max-name-bytes)
    3
    import-library-max-symbols
    65539
    4294967296))

;; Include the keys owned by the writer's per-member duplicate lookup in the
;; shared admission limit. The reader obtains the same byte count from the
;; first directory, excluding symbol terminators.
(define (index-fits-retained?
  [count : i64]
  [names : i64]
  [row-size : i64]
  [available : i64]) : bool
  (and
    (>= names 0)
    (<= names available)
    (<= count (/ (- available names) row-size))))

(define (index-work
  [ordinary : i64]
  [count : i64]
  [names : i64]
  [windows? : bool]) : i64
  (let
    [width : i64 1]
    [passes : i64 0]
    (while (< width count)
      (set! width (* width 2))
      (+= passes 1))
    ;; At most 17 probes per index mapping at the profile member ceiling.
    ;; Charge each merge comparison to the row consumed by that comparison.
    ;; Its name bounds the bytes compared. Both formats check duplicates.
    (+
      8
      (* 25 count)
      (* 3 names)
      (* passes (+ count (* 2 names)))
      (if windows?
        (+ 8 (* 4 ordinary) (* 4 count) names)
        0))))

;; Archive-wide totals charged against the profile limits. `layout` admits
;; its own totals through `admits?`; a writer that knows every member's name,
;; payload and export sizes up front (the import library, #7127) admits a
;; table through the same check before building any member.
(defstruct LayoutTotals
  (members i64)
  (long-size i64)
  (long-retained i64)
  (name-work i64)
  (symbols i64)
  (symbol-bytes i64)
  (body-size i64))

(define (base-special-count [members : i64] [windows? : bool]) : i64
  (if windows?
    2
    (if (> members 0)
      1
      0)))

(define (first-index-size [t : (& LayoutTotals)] [windows? : bool]) : i64
  (if (> (base-special-count t.members windows?) 0)
    (+ 4 (+ (* t.symbols 5) t.symbol-bytes))
    0))

(define (second-index-size [t : (& LayoutTotals)] [windows? : bool]) : i64
  (if windows?
    (+ 8 (+ (* t.members 4) (+ (* t.symbols 3) t.symbol-bytes)))
    0))

(define (archive-size [t : (& LayoutTotals)] [windows? : bool]) : i64
  (let
    [first (first-index-size t windows?)]
    [second (second-index-size t windows?)]
    (+
      8
      (if (> first 0)
        (member-size first)
        0)
      (if (> second 0)
        (member-size second)
        0)
      (if (> t.long-size 0)
        (member-size t.long-size)
        0)
      t.body-size)))

;; Every per-member check in `layout` is implied by these totals, so a table
;; whose totals are admitted lays out.
(define (admits?
  [t : (& LayoutTotals)]
  [windows? : bool]
  [limits : (& core.ArchiveLimits)]) : bool
  (let
    [base (base-special-count t.members windows?)]
    [specials
      (+
        base
        (if (> t.long-size 0)
          1
          0))]
    [rows (+ t.members specials)]
    [cap : i64
      (if (< limits.max-input-bytes max-format-bytes)
        limits.max-input-bytes
        max-format-bytes)]
    [total (archive-size t windows?)]
    (and
      (core.valid-limits? limits)
      (<= t.members max-archive-members)
      (<= specials limits.max-special-members)
      (<= rows limits.max-members)
      (<= t.symbols limits.max-index-entries)
      (<= t.symbols object.max-symbols)
      (<= t.symbol-bytes object.max-name-bytes)
      (<= total cap)
      (<=
        (+
          (* rows core.retained-member-bytes)
          (* t.members decoded-member-bytes)
          t.long-retained
          (* t.symbols (index-retained windows?))
          t.symbol-bytes)
        limits.max-retained-bytes)
      (<=
        (+
          (base-work total rows)
          t.name-work
          (if (> base 0)
            (index-work t.members t.symbols t.symbol-bytes windows?)
            0))
        limits.max-work))))

;; Microsoft bigobj objects share the short-import signature (Sig1 0, Sig2
;; 0xFFFF), so those payloads take the COFF reader's full classification
;; (version, class ID and header); only a checked object is a member.
(define (supported-payload?
  [bytes : (& str)]
  [windows? : bool]
  [imports? : bool]) : bool
  (and
    (not (string.is-string-prefix-at bytes "!<arch>\n" 0))
    (not (string.is-string-prefix-at bytes "!<thin>\n" 0))
    (or
      (not windows?)
      (< (string.string-length bytes) 4)
      (!= (cast (string.string-ref bytes 0) : u8) (cast 0 : u8))
      (!= (cast (string.string-ref bytes 1) : u8) (cast 0 : u8))
      (!= (cast (string.string-ref bytes 2) : u8) (cast 255 : u8))
      (!= (cast (string.string-ref bytes 3) : u8) (cast 255 : u8))
      (match (cor.read
        (& (buf.to-array (buf.from-bytes (buf.str-as-bytes bytes))))
        (& (cor.default-limits)))
        [(Object _) true]
        [(ShortImport) imports?]
        [_ false]))))

(define (member-error [ordinal : i64] [message : String]) : String
  (str_cat.str-cat "archive member " (string.int->string ordinal) ": " message))

(define (layout
  [members : (& m (Slice object.Member))]
  [windows? : bool]
  [imports? : bool]
  [limits : (& core.ArchiveLimits)]) : ResultLayout
  (let
    [count (array-length members)]
    [base-specials (base-special-count count windows?)]
    [cap : i64
      (if (< limits.max-input-bytes max-format-bytes)
        limits.max-input-bytes
        max-format-bytes)]
    (unless (core.valid-limits? limits) (return (Err "invalid archive limits")))
    (when
      (or
        (> count max-archive-members)
        (> count (- limits.max-members base-specials))
        (>
          (+
            (* (+ count base-specials) core.retained-member-bytes)
            (* count decoded-member-bytes))
          limits.max-retained-bytes))
      (return (Err "archive member count exceeds profile limit")))
    (when
      (> (base-work 0 (+ count base-specials)) limits.max-work)
      (return (Err "archive member layout exceeds work limit")))
    (let
      [headers (__tl_make-array i64 count)]
      [names (__tl_make-array i64 count)]
      [known (name_offsets.new)]
      [long-size : i64 0]
      [long-retained : i64 0]
      [names-work : i64 0]
      [symbol-count : i64 0]
      [symbol-bytes : i64 0]
      [body-size : i64 0]
      [retained-left
        (-
          limits.max-retained-bytes
          (+
            (* (+ count base-specials) core.retained-member-bytes)
            (* count decoded-member-bytes)))]
      [work-left (- limits.max-work (base-work 0 (+ count base-specials)))]
      [symbol-row-bytes (index-retained windows?)]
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
              (supported-payload? bytes windows? imports?))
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
            (> (name-work name-size) work-left)
            (return
              (Err (member-error i "archive member name exceeds work limit"))))
          (-= work-left (name-work name-size))
          (+= names-work (name-work name-size))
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
                  (when
                    (> (long-name-retained name-size) retained-left)
                    (return
                      (Err
                        (member-error
                          i
                          "archive long name exceeds retained limit"))))
                  (-= retained-left (long-name-retained name-size))
                  (+= long-retained (long-name-retained name-size))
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
          (when
            (or
              (not
                (index-fits-retained?
                  symbols.len
                  member.object.exports.name-bytes
                  symbol-row-bytes
                  retained-left))
              (> (+ symbol-count symbols.len) (/ work-left 25))
              (>
                member.object.exports.name-bytes
                (- object.max-name-bytes symbol-bytes))
              (>
                (+ symbol-bytes member.object.exports.name-bytes)
                (/ work-left 3)))
            (return
              (Err
                (member-error
                  i
                  "archive export summary exceeds resource limits"))))
          (-=
            retained-left
            (+
              (* symbols.len symbol-row-bytes)
              member.object.exports.name-bytes))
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
                    (<=
                      size
                      (-
                        member.object.exports.name-bytes
                        (- symbol-bytes before)))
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
                (+= symbol-bytes size)))
            (unless
              (= member.object.exports.name-bytes (- symbol-bytes before))
              (return
                (Err (member-error i "inconsistent export name byte count")))))))
      (let
        [totals
          (LayoutTotals
            count
            long-size
            long-retained
            names-work
            symbol-count
            symbol-bytes
            body-size)]
        [total (archive-size (& totals) windows?)]
        [start (- total body-size)]
        (unless
          (admits? (& totals) windows? limits)
          (return (Err "archive layout exceeds size, member or work limit")))
        (for [i (iterator.range 0 count)]
          (+= (array-ref headers i) start))
        (Ok
          (Layout
            headers
            names
            long-size
            (first-index-size (& totals) windows?)
            (second-index-size (& totals) windows?)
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

(define (long-metadata [windows? : bool]) : (Array i64 4)
  (if windows?
    (array -1 -1 -1 -1)
    (array 0 0 0 0)))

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
  (encode-profile members format limits false))

;; The import-library profile (#7127) also admits short import payloads.
(define (encode-import-library
  [members : (__tl_dyn-array object.Member)]
  [limits : core.ArchiveLimits]) : ResultArchive
  (encode-profile members (Windows) limits true))

(define (encode-profile
  [members : (__tl_dyn-array object.Member)]
  [format : target.CompilerBackendTarget]
  [limits : core.ArchiveLimits]
  [imports? : bool]) : ResultArchive
  (let
    [windows?
      (match format
        [(Windows) true]
        [(Linux) false])]
    [view (slice-view members 0 (array-length members))]
    [plan (try (layout view windows? imports? (& limits)))]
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
          (long-metadata windows?)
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

(define (first-mismatch
  [bytes : (& str)]
  [expected : (& str)]
  [offset : i64]
  [end : i64]) : i64
  (let
    [size (string.string-length expected)]
    (for [i (iterator.range 0 size)]
      (let
        [at (+ offset i)]
        (when
          (or
            (>= at end)
            (!= (string.string-ref bytes at) (string.string-ref expected i)))
          (return at))))
    (+ offset size)))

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
        [mismatch (first-mismatch bytes (& header) start (+ start 60))]
        (return
          (InvalidRow
            (if (< mismatch (+ start 16))
              (BadName)
              (BadNumeric))
            mismatch))))
    (unless
      (string.is-string-prefix-at bytes payload member.payload-offset)
      (return
        (InvalidRow
          kind
          (first-mismatch
            bytes
            payload
            member.payload-offset
            (+ member.payload-offset member.payload-size)))))
    (ValidRow)))

;; Verify a known producer plan. The scanner preserves stable physical IDs
;; and borrowed payload spans. A matching envelope alone is not provenance.
(define (verify-plan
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
      (match (layout members windows? false (& limits))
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
                (&
                  (if long?
                    (long-metadata windows?)
                    special))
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

(defstruct DecodedArchive
  (:lifetimes input)
  (directory (core.ArchiveDirectory input))
  (members (__tl_dyn-array ar.ArMember))
  (first (__tl_dyn-array ar.ArSymbolHint))
  (second (__tl_dyn-array ar.ArSymbolHint)))

(defenum DecodeResult
  (:lifetimes input)
  (Decoded (DecodedArchive input))
  (DecodeFailed ar.ArError))

(define (member-name
  [decoded : (& (DecodedArchive input))]
  [member : (& ar.ArMember)]) : (& input str)
  (string.substring-view
    decoded.directory.bytes
    member.name-offset
    member.name-size))

(define (member-payload
  [decoded : (& (DecodedArchive input))]
  [member : (& ar.ArMember)]) : (& input str)
  (string.substring-view
    decoded.directory.bytes
    member.content-offset
    member.content-size))

(define (export-name
  [decoded : (& (DecodedArchive input))]
  [symbol : (& ar.ArSymbolHint)]) : (& input str)
  (string.substring-view
    decoded.directory.bytes
    symbol.name-offset
    symbol.name-size))

(define (strict-long-end!
  [check : (&mut ar.ArCheck)]
  [bytes : (& str)]
  [start : i64]
  [end : i64]
  [windows? : bool]) : i64
  (if windows?
    (ar.symbol-end! check bytes start end)
    (ar.long-name-end! check bytes start end)))

(define (strict-name!
  [check : (&mut ar.ArCheck)]
  [bytes : (& input str)]
  [raw : (& core.ArchiveMember)]
  [table-start : i64]
  [table-end : i64]
  [next-long : (&mut i64)]
  [names : (&mut name_offsets.Map)]
  [windows? : bool]) : ar.ArMember
  (let
    [at raw.id.header-offset]
    [start at]
    [size : i64 16]
    [relative : i64 -1]
    [bad (ar.ArMember (Ordinary) at 0 raw.payload-offset raw.payload-size)]
    (unless (ar.charge! check 64 at) (return bad))
    (while (and (> size 0) (= (string.string-ref bytes (+ at (- size 1))) ' '))
      (-= size 1))
    (if (= (string.string-ref bytes at) '/')
      (begin
        (set! relative (ar.decimal! check bytes (+ at 1) (- size 1)))
        (set! start (+ table-start relative))
        (when
          (or
            (not check.ok)
            (and (> size 2) (= (string.string-ref bytes (+ at 1)) '0'))
            (< table-start 0)
            (>= relative (- table-end table-start))
            (> start (deref next-long))
            (and
              (> relative 0)
              (if windows?
                (!= (string.string-ref bytes (- start 1)) '\0')
                (or
                  (< relative 2)
                  (not (string.is-string-prefix-at bytes "/\n" (- start 2)))))))
          (ar.fail! check (NameReference) at (cast relative : u64))
          (return bad))
        (set!
          size
          (- (strict-long-end! check bytes start table-end windows?) start))
        (when (<= size 15) (ar.fail! check (BadName) start (cast size : u64))))
      (begin
        (unless
          (and (> size 0) (= (string.string-ref bytes (+ at (- size 1))) '/'))
          (ar.fail! check (BadName) at (cast size : u64))
          (return bad))
        (-= size 1)))
    (unless
      (and
        check.ok
        (> size 0)
        (<= size 255)
        (ar.charge! check (* 8 size) start))
      (ar.fail! check (BadName) start (cast size : u64))
      (return bad))
    (let
      [name : (& input str) (string.substring-view bytes start size)]
      (unless
        (object.valid-member-name? name)
        (ar.fail! check (BadName) at (cast 0 : u64))
        (return bad))
      (when
        (>= relative 0)
        (let
          [previous
            (name_offsets.lookup-value-or
              (name_offsets.get-borrowed names name)
              -1)]
          (if (= start (deref next-long))
            (begin
              (unless
                (and
                  (< previous 0)
                  (ar.reserve! check 1 (long-name-retained size) start))
                (ar.fail! check (NameReference) at (cast relative : u64))
                (return bad))
              (name_offsets.insert-ref! names (string.copy name) relative)
              (set!
                (deref next-long)
                (+
                  start
                  size
                  (if windows?
                    1
                    2))))
            (unless
              (= previous relative)
              (ar.fail! check (NameReference) at (cast relative : u64)))))))
    (ar.ArMember (Ordinary) start size raw.payload-offset raw.payload-size)))

(define (strict-first!
  [check : (&mut ar.ArCheck)]
  [directory : (& dir (core.ArchiveDirectory input))]
  [session : (&mut core.ArchiveSession)]
  [ordinary : i64]
  [work-left : i64]
  [windows? : bool]) : (__tl_dyn-array ar.ArSymbolHint)
  (let
    [raw : (& dir core.ArchiveMember) (& (array-ref directory.members 0))]
    [entry
      (ar.ArMember
        (SymbolIndex 4 false false)
        0
        0
        raw.payload-offset
        raw.payload-size)]
    [start raw.payload-offset]
    [end (+ start raw.payload-size)]
    [count (ar.word! check directory.bytes start end 4 false)]
    [names (- (- raw.payload-size 4) (* 5 count))]
    [_
      (begin
        (when
          (or
            (> count object.max-symbols)
            (< names count)
            (> names object.max-name-bytes))
          (ar.fail! check (IndexSize) start (cast count : u64)))
        (when
          (and
            check.ok
            (not
              (index-fits-retained?
                count
                names
                (index-retained windows?)
                check.retained-left)))
          (ar.fail! check (Container (RetainedLimit)) start (cast count : u64)))
        (when
          (and
            check.ok
            (> (index-work ordinary count names windows?) work-left))
          (ar.fail! check (Container (WorkLimit)) start (cast count : u64))))]
    [hints
      (if check.ok
        (ar.read-index! check directory session (& entry) (GnuSystemV))
        (__tl_make-array ar.ArSymbolHint 0))]
    [last raw.payload-offset]
    [previous : i64 -1]
    (for [i (iterator.range 0 (array-length hints))]
      (unless check.ok (return hints))
      (let
        [hint (& (array-ref hints i))]
        (set! last (+ hint.name-offset hint.name-size 1))
        (when
          (or
            (< hint.target.ordinal previous)
            (<= hint.name-size 0)
            (> hint.name-size 4096))
          (set! check.error.entry i)
          (ar.fail! check (IndexSize) hint.name-offset (cast i : u64)))
        (set! previous hint.target.ordinal)))
    (when (= (array-length hints) 0) (+= last 4))
    (unless
      (= last (+ raw.payload-offset raw.payload-size))
      (ar.fail! check (TrailingData) last (cast 0 : u64)))
    hints))

;; Sort references into the first directory. Charge comparisons as they scan
;; borrowed bytes and preserve first-index order for equal export names.
(define (index-order!
  [check : (&mut ar.ArCheck)]
  [bytes : (& str)]
  [first : (& rows (__tl_dyn-array ar.ArSymbolHint))]) : (__tl_dyn-array i64)
  (let
    [count (array-length first)]
    [empty (__tl_make-array i64 0)]
    (set! check.error.member 0)
    (unless
      (and (ar.charge! check count 0) (ar.reserve! check count order-bytes 0))
      (return empty))
    (let
      [order (__tl_make-array i64 count)]
      [scratch (__tl_make-array i64 count)]
      [width : i64 1]
      (for [i (iterator.range 0 count)]
        (set! (array-ref order i) i))
      (while (< width count)
        (unless (ar.charge! check count 0) (return empty))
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
                  (< left mid)
                  (or
                    (>= right end)
                    (ar.ordered!
                      check
                      bytes
                      (& (array-ref first (array-ref order left)))
                      (& (array-ref first (array-ref order right))))))
                  (begin
                    (set! (array-ref scratch i) (array-ref order left))
                    (+= left 1))
                  (begin
                    (set! (array-ref scratch i) (array-ref order right))
                    (+= right 1)))
                (unless check.ok (return empty)))
              (set! start end))))
        (set! scratch (replace! order scratch))
        (set! width (* width 2)))
      (for [i (iterator.range 1 count)]
        (let
          [a : (& rows ar.ArSymbolHint)
            (& (array-ref first (array-ref order (- i 1))))]
          [b : (& rows ar.ArSymbolHint)
            (& (array-ref first (array-ref order i)))]
          (when
            (and
              (= a.target.ordinal b.target.ordinal)
              (ar.ordered! check bytes b a))
            (set! check.error.entry (array-ref order i))
            (ar.fail! check (IndexSize) b.name-offset (cast i : u64)))
          (unless check.ok (return empty))))
      order)))

(define (strict-index!
  [check : (&mut ar.ArCheck)]
  [directory : (& dir (core.ArchiveDirectory input))]
  [first : (& rows (__tl_dyn-array ar.ArSymbolHint))]
  [prefix : i64]
  [windows? : bool]
  [second-alignment : i64]
  [canonical? : bool]) : (__tl_dyn-array ar.ArSymbolHint)
  (let
    [empty (__tl_make-array ar.ArSymbolHint 0)]
    [count (array-length first)]
    [bytes : (& input str) directory.bytes]
    [order (index-order! check bytes first)]
    (unless (and check.ok windows?) (return empty))
    (set! check.error.member 1)
    (let
      [row : (& dir core.ArchiveMember) (& (array-ref directory.members 1))]
      [ordinary (- (array-length directory.members) prefix)]
      [start row.payload-offset]
      [end (+ start row.payload-size)]
      [members (ar.word! check bytes start end 4 true)]
      [offsets (+ start 4)]
      [count-at (+ offsets (* 4 ordinary))]
      [indices (+ count-at 4)]
      [name (+ indices (* 2 count))]
      (unless
        (= members ordinary)
        (ar.fail! check (IndexSize) start (cast members : u64)))
      (when
        check.ok
        (unless
          (and
            (<= name end)
            (= count (ar.word! check bytes count-at end 4 true)))
          (ar.fail! check (IndexSize) count-at (cast count : u64))))
      (unless
        (and
          (ar.charge! check count start)
          (if canonical?
            (ar.reserve! check count hint-bytes start)
            (ar.reserve! check ordinary 9 offsets)))
        (return empty))
      (let
        ;; SDK linker members may list the physical headers in another order.
        [mapped
          (__tl_make-array
            i64
            (if canonical?
              0
              ordinary))]
        [seen (__tl_make-array bool (array-length mapped))]
        [second
          (__tl_make-array
            ar.ArSymbolHint
            (if canonical?
              count
              0))]
        (for [i (iterator.range 0 ordinary)]
          (set! check.error.entry i)
          (let
            [at (+ offsets (* 4 i))]
            [offset (ar.word! check bytes at end 4 true)]
            (unless check.ok (return empty))
            (if canonical?
              (unless
                (=
                  offset
                  (array-ref directory.members (+ prefix i)).id.header-offset)
                (ar.fail!
                  check
                  (Container (InvalidIndexTarget))
                  at
                  (cast offset : u64)))
              (match (core.map-offset!
                directory
                (&mut check.work-left)
                offset
                true)
                [(IndexFailed error)
                  (ar.fail! check (Container error.kind) at (cast offset : u64))]
                [(IndexMapped id)
                  (let
                    [slot (- id.ordinal prefix)]
                    (when
                      (array-ref seen slot)
                      (ar.fail!
                        check
                        (Container (InvalidIndexTarget))
                        at
                        (cast offset : u64)))
                    (set! (array-ref seen slot) true)
                    (set! (array-ref mapped i) id.ordinal))]))
            (unless check.ok (return empty))))
        (for [i (iterator.range 0 count)]
          (set! check.error.entry i)
          (let
            [at (+ indices (* 2 i))]
            [index (ar.word! check bytes at end 2 true)]
            [hint : (& rows ar.ArSymbolHint)
              (& (array-ref first (array-ref order i)))]
            [size hint.name-size]
            (unless
              (if canonical?
                (= index (+ 1 (- hint.target.ordinal prefix)))
                (and
                  (>= index 1)
                  (<= index ordinary)
                  (= (array-ref mapped (- index 1)) hint.target.ordinal)))
              (ar.fail! check (IndexSize) at (cast index : u64))
              (return empty))
            (let
              [available (- end name)]
              [width (+ size 1)]
              [expected (string.substring-view bytes hint.name-offset size)]
              (unless
                (ar.charge!
                  check
                  (if (< available width)
                    available
                    width)
                  name)
                (return empty))
              (unless
                (and
                  (>= available width)
                  (= (string.string-ref bytes (+ name size)) '\0')
                  (string.is-string-prefix-at bytes expected name))
                (ar.fail!
                  check
                  (IndexSize)
                  (first-mismatch bytes expected name end)
                  (cast index : u64))
                (return empty)))
            (when
              canonical?
              (set!
                (array-ref second i)
                (ar.ArSymbolHint
                  name
                  size
                  (core.clone-archive-member-id (& hint.target)))))
            (set! name (+ name size 1))))
        (set! check.error.entry -1)
        (ar.check-tail! check bytes start name end second-alignment)
        second))))

(define (strict-header-mismatch
  [bytes : (& str)]
  [raw : (& core.ArchiveMember)]
  [metadata : (& str)]) : i64
  (let
    [start (+ raw.id.header-offset 16)]
    [at (+ start 32)]
    ;; The container scan has already checked the decimal digits and padding.
    (cond
      [(not (string.is-string-prefix-at bytes metadata start))
        (first-mismatch bytes metadata start at)]
      [(= raw.payload-size 0)
        (if (string.is-string-prefix-at bytes "0         " at)
          -1
          (first-mismatch bytes "0         " at (+ at 10)))]
      [(= (string.string-ref bytes at) '0') at]
      [else -1])))

(defenum MemberResult
  (Ok (__tl_dyn-array ar.ArMember) ar.ArCheck i64)
  (Err ar.ArError))

(define (read-directory-members
  [directory : (& dir (core.ArchiveDirectory input))]
  [windows? : bool]) : MemberResult
  (let
    [bytes : (& input str) directory.bytes]
    [count (array-length directory.members)]
    [indices : i64
      (if windows?
        2
        (if (> count 0)
          1
          0))]
    [prefix indices]
    [table-start : i64 -1]
    [table-end : i64 -1]
    [work-left
      (-
        directory.limits.max-work
        (base-work (string.string-length bytes) count))]
    [check
      (ar.ArCheck
        true
        (ar.ArError
          (SpecialOrder)
          (core.clone-archive-identity (& directory.identity))
          -1
          -1
          0
          (cast 0 : u64))
        directory.work-left
        (-
          directory.limits.max-retained-bytes
          (* count core.retained-member-bytes)))]
    (when (< count indices) (return (Err check.error)))
    (when
      (and
        (> count indices)
        (string.is-string-prefix-at
          bytes
          (& names-name)
          (array-ref directory.members indices).id.header-offset))
      (let
        [table : (& dir core.ArchiveMember)
          (& (array-ref directory.members indices))]
        (set! table-start table.payload-offset)
        (set! table-end (+ table-start table.payload-size))
        (+= prefix 1)
        (when
          (= table-start table-end)
          (set! check.error.member indices)
          (ar.fail!
            (&mut check)
            (EmptyLongNameTable)
            table-start
            (cast 0 : u64))
          (return (Err check.error)))))
    (when
      (and (not windows?) (> count 0) (= count indices))
      (return (Err check.error)))
    (when
      (< work-left 0)
      (ar.fail! (&mut check) (Container (WorkLimit)) 0 (cast 0 : u64))
      (return (Err check.error)))
    (unless
      (and
        (<= (- count prefix) max-archive-members)
        (ar.charge! (&mut check) (* 64 count) 0)
        (ar.reserve! (&mut check) (- count prefix) decoded-member-bytes 0))
      (ar.fail! (&mut check) (Container (MemberLimit)) 0 (cast count : u64))
      (return (Err check.error)))
    (for [i (iterator.range 0 count)]
      (let
        [raw : (& dir core.ArchiveMember) (& (array-ref directory.members i))]
        [at raw.id.header-offset]
        [metadata
          (cond
            [(>= i prefix) "0           0     0     644     "]
            [(and windows? (= i indices)) "                                "]
            [else "0           0     0     0       "])]
        (set! check.error.member i)
        (unless
          (and
            (= raw.special (< i prefix))
            (or
              (>= i indices)
              (string.is-string-prefix-at bytes (& directory-name) at)))
          (ar.fail! (&mut check) (SpecialOrder) at (cast i : u64)))
        (unless check.ok (return (Err check.error)))
        (let
          [mismatch (strict-header-mismatch bytes raw metadata)]
          (when
            (>= mismatch 0)
            (ar.fail!
              (&mut check)
              (Container (BadNumeric))
              mismatch
              (cast 0 : u64))
            (return (Err check.error))))))
    (let
      [members (__tl_make-array ar.ArMember (- count prefix))]
      [next-long table-start]
      [names (name_offsets.new)]
      (for [i (iterator.range prefix count)]
        (set! check.error.member i)
        (let
          [raw : (& dir core.ArchiveMember) (& (array-ref directory.members i))]
          [member
            (strict-name!
              (&mut check)
              bytes
              raw
              table-start
              table-end
              (&mut next-long)
              (&mut names)
              windows?)]
          (unless check.ok (return (Err check.error)))
          (-= work-left (name-work member.name-size))
          (when
            (< work-left 0)
            (ar.fail!
              (&mut check)
              (Container (WorkLimit))
              member.name-offset
              (cast 0 : u64))
            (return (Err check.error)))
          (unless
            (supported-payload?
              (string.substring-view
                bytes
                member.content-offset
                member.content-size)
              windows?
              false)
            (ar.fail!
              (&mut check)
              (Container (InvalidMember))
              member.content-offset
              (cast 0 : u64))
            (return (Err check.error)))
          (set! (array-ref members (- i prefix)) member)))
      (unless
        (= next-long table-end)
        (set! check.error.member indices)
        (ar.fail!
          (&mut check)
          (UnusedLongNameData)
          next-long
          (cast (- table-end next-long) : u64))
        (return (Err check.error)))
      (Ok members check work-left))))

(define (decode-directory
  [directory : (core.ArchiveDirectory input)]
  [windows? : bool]) : (DecodeResult input)
  (match (read-directory-members (& directory) windows?)
    [(Err error) (DecodeFailed error)]
    [(Ok members check work-left)
      (let
        [count (array-length directory.members)]
        [prefix (- count (array-length members))]
        (match (core.new-session (& directory))
          [(SessionFailed error) (DecodeFailed (ar.container-error error))]
          [(SessionReady session)
            (unless
              (ar.charge! (&mut check) count 0)
              (return (DecodeFailed check.error)))
            (set! check.error.member 0)
            (let
              [first
                (if (= count 0)
                  (__tl_make-array ar.ArSymbolHint 0)
                  (strict-first!
                    (&mut check)
                    (& directory)
                    (&mut session)
                    (- count prefix)
                    work-left
                    windows?))]
              (unless check.ok (return (DecodeFailed check.error)))
              (set!
                check.error.member
                (if windows?
                  1
                  0))
              (let
                [second
                  (strict-index!
                    (&mut check)
                    (& directory)
                    (& first)
                    prefix
                    windows?
                    1
                    true)]
                (if check.ok
                  (Decoded (DecodedArchive directory members first second))
                  (DecodeFailed check.error))))]))]))

;; Read the physical member order without decoding symbol indexes or objects.
(define (inventory [contents : (& input bytes)] [windows? : bool]) : cli_svec.Vec
  ;; The directory borrows the file storage during the scan. Each returned
  ;; member name is copied by substring before that borrow ends.
  (let
    [storage : String
      (unsafe
        (string-from-bytes
          (buf.bytes-data contents)
          (buf.bytes-length contents)))]
    (match (core.scan
      (& storage)
      (core.ArchiveIdentity 0 0)
      (& (profile windows?))
      (default-limits))
      [(ScanFailed _) (cli_svec.new)]
      [(Scanned directory)
        (match (read-directory-members (& directory) windows?)
          [(Err _) (cli_svec.new)]
          [(Ok members _ _)
            (let
              [names (cli_svec.with-capacity (array-length members))]
              (for [i (iterator.range 0 (array-length members))]
                (let
                  [row (& (array-ref members i))]
                  (cli_svec.push-ref!
                    (&mut names)
                    (string.substring (& storage) row.name-offset row.name-size))))
              names)])])))

;; Decode the owned profile using the archive bytes alone. Member and export
;; spans retain the input lifetime. Index mappings identify physical members.
(define (decode
  [bytes : (& input str)]
  [format : target.CompilerBackendTarget]
  [identity : core.ArchiveIdentity]
  [limits : core.ArchiveLimits]) : (DecodeResult input)
  (when
    (> (string.string-length bytes) max-format-bytes)
    (return
      (DecodeFailed
        (ar.container-error (core.ArchiveError (InputLimit) identity -1 0)))))
  (let
    [windows?
      (match format
        [(Windows) true]
        [(Linux) false])]
    (match (core.scan bytes identity (& (profile windows?)) limits)
      [(ScanFailed error) (DecodeFailed (ar.container-error error))]
      [(Scanned directory) (decode-directory directory windows?)])))