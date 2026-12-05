;; Line-level PDB streams for the private PE oracle. Addresses come from the
;; verified image, and each compiland comes from one selected physical object.
(import linker_archive_core as ar)
(import linker_pe_codeview as cv)
(import linker_pe_layout as layout)
(import linker_pe_input as input)
(import linker_static_graph as graph)
(import linker_pdb_msf as msf)
(import stdlib.byte_buf as buf)
(import stdlib.byte_buf_core as bytes)
(import stdlib.byte_le as le)
(import stdlib.crypto_sha256 as sha)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.clone)
(import stdlib.sort)
(import stdlib.vector)
(import (vector.vector i64) as positions)
(import (sort.vec i64) as position_sort)

(define names-index : i64
  5)
(define sections-index : i64
  6)
(define globals-index : i64
  7)
(define publics-index : i64
  8)
(define symbols-index : i64
  9)
(define first-module-stream : i64
  10)
(define empty-ec-bytes : i64
  25)

(define (zeroes! [out : (&mut bytes.ByteBufBuilder)] [count : i64]) : unit
  (bytes.byte-buf-builder-reserve out count)
  (+= out.len count))

(define (pad4! [out : (&mut bytes.ByteBufBuilder)]) : unit
  (zeroes! out (% (- 4 (% out.len 4)) 4)))

(define (cstring! [out : (&mut bytes.ByteBufBuilder)] [name : (& str)]) : unit
  (bytes.byte-buf-builder-reserve out (+ 1 (string.string-length name)))
  (for [i (iterator.range 0 (string.string-length name))]
    (bytes.byte-buf-builder-push out (cast (string.string-ref name i) : u8)))
  (bytes.byte-buf-builder-push out 0))

(define (stream [out : (& bytes.ByteBufBuilder)]) : msf.Stream
  (msf.Stream.Present (bytes.byte-buf-builder-finish-array out)))

;; PDB hashStringV1 over little-endian 4-, 2- and 1-byte words.
(define (hash-name [name : (& str)]) : i64
  (let
    [length (string.string-length name)]
    [hash : i64 0]
    [word : i64 0]
    (for [i (iterator.range 0 length)]
      (let
        [shift (* (% i 4) 8)]
        (set!
          word
          (bit-or word (shl (cast (string.string-ref name i) : i64) shift)))
        (when (= shift 24) (set! hash (bit-xor hash word)) (set! word 0))))
    (when
      (= (% length 4) 3)
      (set! word (bit-xor (bit-and word 0xffff) (shr word 16))))
    (set! hash (bit-or (bit-xor hash word) 0x20202020))
    (set! hash (bit-xor hash (shr hash 11)))
    (bit-xor hash (shr hash 16))))

(defstruct Names
  (strings bytes.ByteBufBuilder)
  (offsets (__tl_dyn-array i64))
  (buckets (__tl_dyn-array i64))
  (count i64))

(defenum BuiltNames
  (Ok Names)
  (Err msf.Failure))

(defenum Status
  (Ok)
  (Err msf.Failure))

(define (build-names [out : (& out cv.Projection)]) : BuiltNames
  (let
    [capacity (+ (* 2 out.files.len) 1)]
    [names
      (Names
        (bytes.byte-buf-builder-new)
        (__tl_make-array i64 out.files.len)
        (__tl_make-array i64 capacity)
        0)]
    ;; Probe work is linear for real inputs. The admitted-input ceiling bounds
    ;; it when names collide adversarially.
    [work input.max-bytes]
    (zeroes! (&mut names.strings) 1)
    (for [i (iterator.range 0 out.files.len)]
      (let
        [name : (& out str) (& (array-ref out.files.slots i))]
        [slot (% (hash-name name) capacity)]
        [key (array-ref names.buckets slot)]
        (while (and
          (> key 0)
          (not (string.eq name (& (array-ref out.files.slots (- key 1))))))
          (-= work (+ 1 (string.string-length name)))
          (when
            (< work 0)
            (return
              (Err
                (msf.capacity "PDB name table work exceeds the input ceiling"))))
          (set! slot (% (+ slot 1) capacity))
          (set! key (array-ref names.buckets slot)))
        (cond
          ;; The table's leading NUL is the empty name, outside the hash.
          [(= (string.string-length name) 0)
            (set! (array-ref names.offsets i) 0)]
          [(> key 0)
            (set!
              (array-ref names.offsets i)
              (array-ref names.offsets (- key 1)))]
          [else
            (set! (array-ref names.buckets slot) (+ i 1))
            (set! (array-ref names.offsets i) names.strings.len)
            (+= names.count 1)
            (cstring! (&mut names.strings) name)])))
    (Ok names)))

(define (names-stream [names : (& Names)]) : msf.Stream
  (let
    [out (bytes.byte-buf-builder-new)]
    [capacity (array-length names.buckets)]
    (le.push-u32! (&mut out) 0xeffeeffe)
    (le.push-u32! (&mut out) 1)
    (le.push-u32! (&mut out) names.strings.len)
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      (& names.strings.slots)
      0
      names.strings.len)
    (le.push-u32! (&mut out) capacity)
    (for [i (iterator.range 0 capacity)]
      (let
        [key (array-ref names.buckets i)]
        (le.push-u32!
          (&mut out)
          (if (= key 0)
            0
            (array-ref names.offsets (- key 1))))))
    (le.push-u32! (&mut out) names.count)
    (stream (& out))))

(define (empty-types) : msf.Stream
  (let
    [out (bytes.byte-buf-builder-with-capacity 56)]
    (le.push-u32! (&mut out) 20040203)
    (le.push-u32! (&mut out) 56)
    (le.push-u32! (&mut out) 0x1000)
    (le.push-u32! (&mut out) 0x1000)
    (le.push-u32! (&mut out) 0)
    (le.push-u32! (&mut out) 0xffffffff)
    ;; Both hash stream indices absent.
    (le.push-u32! (&mut out) 4)
    (le.push-u32! (&mut out) 0x3ffff)
    (zeroes! (&mut out) 24)
    (stream (& out))))

(define (info-stream [digest : (& sha.Sha256Digest)]) : msf.Stream
  (let
    [out (bytes.byte-buf-builder-new)]
    (le.push-u32! (&mut out) 20000404)
    (for [i (iterator.range 16 20)]
      (bytes.byte-buf-builder-push (&mut out) (sha.digest-byte digest i)))
    (le.push-u32! (&mut out) 1)
    (for [i (iterator.range 0 16)]
      (bytes.byte-buf-builder-push (&mut out) (sha.digest-byte digest i)))
    (le.push-u32! (&mut out) 7)
    (cstring! (&mut out) "/names")
    (le.push-u32! (&mut out) 1)
    ;; One entry in a two-bucket named stream map.
    (le.push-u32! (&mut out) 2)
    (le.push-u32! (&mut out) 1)
    (le.push-u32! (&mut out) (shl 1 (% (hash-name "/names") 2)))
    (le.push-u32! (&mut out) 0)
    ;; No deleted buckets.
    (le.push-u32! (&mut out) 0)
    ;; Name offset within the map.
    (le.push-u32! (&mut out) names-index)
    (le.push-u32! (&mut out) 0)
    (le.push-u32! (&mut out) 20140508)
    ;; VC140 feature advertises the IPI stream.
    (stream (& out))))

(define (same-object? [a : (& ar.ArchiveMemberId)] [b : (& ar.ArchiveMemberId)]) : bool
  (and (= a.archive.input b.archive.input) (= a.ordinal b.ordinal)))

(define (module-end [out : (& out cv.Projection)] [start : i64]) : i64
  (let
    [first : (& out cv.Contribution)
      (& (array-ref out.contributions.slots start))]
    [end (+ start 1)]
    (while (and
      (< end out.contributions.len)
      (same-object?
        (& first.origin.member)
        (& (array-ref out.contributions.slots end).origin.member)))
      (+= end 1))
    end))

(define (module-name [member : (& ar.ArchiveMemberId)]) : String
  (if (< member.ordinal 0)
    "primary.obj"
    (format.format
      "archive-{}-member-{}.obj"
      member.archive.input
      member.ordinal)))

(defstruct FileSlot
  (module-tag i64)
  (offset i64))

(define (push-lines!
  [out : (&mut bytes.ByteBufBuilder)]
  [debug : (& debug cv.Projection)]
  [c : (& cv.Contribution)]
  [checks : (& (__tl_dyn-array FileSlot))]) : unit
  (let
    [start out.len]
    [limit (+ c.first-line c.line-count)]
    [at c.first-line]
    [columns (array-ref debug.lines.slots at).columns]
    [row-width : i64
      (if columns
        12
        8)]
    (le.push-u32! out 0xf2)
    (le.push-u32! out 0)
    (le.push-u32! out c.section-offset)
    (le.push-u16! out c.section-number)
    (le.push-u16!
      out
      (if columns
        1
        0))
    (le.push-u32! out c.size)
    (while (< at limit)
      (let
        [file (array-ref debug.lines.slots at).file]
        [end (+ at 1)]
        (while (and
          (< end limit)
          (= (array-ref debug.lines.slots end).file file))
          (+= end 1))
        (let
          [count (- end at)]
          (le.push-u32! out (array-ref checks file).offset)
          (le.push-u32! out count)
          (le.push-u32! out (+ 12 (* row-width count)))
          (for [i (iterator.range at end)]
            (let
              [row : (& debug cv.Line) (& (array-ref debug.lines.slots i))]
              (le.push-u32! out row.start)
              (le.push-u32!
                out
                (bit-or
                  row.line-start
                  (shl (- row.line-end row.line-start) 24)
                  (if row.statement
                    0x80000000
                    0)))))
          (when
            columns
            (for [i (iterator.range at end)]
              (let
                [row : (& debug cv.Line) (& (array-ref debug.lines.slots i))]
                (le.push-u16! out row.column-start)
                (le.push-u16! out row.column-end))))
          (set! at end))))
    (le.set-u32! (&mut out.slots) (+ start 4) (- out.len (+ start 8)))))

(define (push-contribution!
  [out : (&mut bytes.ByteBufBuilder)]
  [c : (& cv.Contribution)]
  [module : i64]
  [image : (& (__tl_dyn-array u8))]) : unit
  (le.push-u32! out c.section-number)
  (le.push-u32! out c.section-offset)
  (le.push-u32! out c.size)
  (le.push-u32!
    out
    (le.read-u32 image (+ layout.table (* 40 (- c.section-number 1)) 36)))
  (le.push-u32! out module)
  (zeroes! out 8))

;; No contribution CRCs in the oracle profile.
(defstruct Dbi
  (modules bytes.ByteBufBuilder)
  (contributions bytes.ByteBufBuilder)
  (file-offsets bytes.ByteBufBuilder)
  (file-counts (__tl_dyn-array i64))
  (checks (__tl_dyn-array FileSlot)))

(define (build-module!
  [dbi : (&mut Dbi)]
  [debug : (& debug cv.Projection)]
  [names : (& Names)]
  [image : (& (__tl_dyn-array u8))]
  [module : i64]
  [start : i64]
  [end : i64]) : msf.Stream
  (let
    [out (bytes.byte-buf-builder-new)]
    [checks (bytes.byte-buf-builder-new)]
    [file-count : i64 0]
    (le.push-u32! (&mut out) 4)
    ;; C13 symbol signature with no symbol records.
    (for [i (iterator.range start end)]
      (let
        [c : (& debug cv.Contribution)
          (& (array-ref debug.contributions.slots i))]
        (for [j (iterator.range c.first-line (+ c.first-line c.line-count))]
          (let
            [file (array-ref debug.lines.slots j).file]
            (unless
              (= (array-ref dbi.checks file).module-tag (+ module 1))
              (let
                [name-offset (array-ref names.offsets file)]
                (set!
                  (array-ref dbi.checks file)
                  (FileSlot (+ module 1) checks.len))
                (le.push-u32! (&mut checks) name-offset)
                (le.push-u32! (&mut checks) 0)
                ;; No checksum, plus padding.
                (le.push-u32! (&mut dbi.file-offsets) name-offset)
                (+= file-count 1)))))
        (push-contribution! (&mut dbi.contributions) c module image)
        (push-lines! (&mut out) debug c (& dbi.checks))))
    (le.push-u32! (&mut out) 0xf4)
    (le.push-u32! (&mut out) checks.len)
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      (& checks.slots)
      0
      checks.len)
    (let
      [first : (& debug cv.Contribution)
        (& (array-ref debug.contributions.slots start))]
      [name (module-name (& first.origin.member))]
      (set! (array-ref dbi.file-counts module) file-count)
      (le.push-u32! (&mut dbi.modules) 0)
      (push-contribution! (&mut dbi.modules) first module image)
      (le.push-u16! (&mut dbi.modules) 0)
      (le.push-u16! (&mut dbi.modules) (+ first-module-stream module))
      (le.push-u32! (&mut dbi.modules) 4)
      (le.push-u32! (&mut dbi.modules) 0)
      (le.push-u32! (&mut dbi.modules) (- out.len 4))
      (le.push-u32! (&mut dbi.modules) file-count)
      (zeroes! (&mut dbi.modules) 12)
      (cstring! (&mut dbi.modules) (& name))
      (cstring! (&mut dbi.modules) (& name))
      (pad4! (&mut dbi.modules)))
    (le.push-u32! (&mut out) 0)
    ;; Empty module global-reference array.
    (stream (& out))))

(define (push-segment!
  [out : (&mut bytes.ByteBufBuilder)]
  [frame : i64]
  [flags : i64]
  [extent : i64]) : unit
  (le.push-u16! out flags)
  (zeroes! out 4)
  (le.push-u16! out frame)
  (le.push-u32! out 0xffffffff)
  (le.push-u32! out 0)
  (le.push-u32! out extent))

(define (push-sorted-contributions!
  [out : (&mut bytes.ByteBufBuilder)]
  [records : (& bytes.ByteBufBuilder)]
  [image : (& (__tl_dyn-array u8))]) : unit
  (when (= records.len 0) (return unit))
  (let
    [order (positions.with-capacity (/ records.len 28))]
    ;; PE section headers ascend by RVA, so sorting by RVA sorts by section
    ;; and offset. A PE32+ RVA is a u32. The DBI header sizes this substream
    ;; with an i32, so fewer than 2^31 records follow the RVA in 31 bits.
    (for [i (iterator.range 0 (/ records.len 28))]
      (let
        [at (* i 28)]
        [section (le.read-u16 (& records.slots) at)]
        [rva
          (+
            (le.read-u32 image (+ layout.table (* 40 (- section 1)) 12))
            (le.read-u32 (& records.slots) (+ at 4)))]
        (positions.push-ref! (&mut order) (bit-or (shl rva 31) i))))
    (position_sort.sort! (&mut order))
    (le.push-u32! out 0xf12eba2d)
    (for [i (iterator.range 0 order.len)]
      (bytes.byte-buf-builder-append-array-range
        out
        (& records.slots)
        (* 28 (bit-and (array-ref order.slots i) 0x7fffffff))
        28))))

(define (dbi-stream
  [dbi : (& dbi Dbi)]
  [names : (& Names)]
  [image : (& (__tl_dyn-array u8))]
  [sections : i64]) : msf.Stream
  (let
    [modules (array-length dbi.file-counts)]
    [out (bytes.byte-buf-builder-new)]
    [section-map-size (+ 4 (* 20 (+ sections 1)))]
    [file-info-size
      (+ 4 (* 4 modules) dbi.file-offsets.len (cv.align4 names.strings.len))]
    (le.push-u32! (&mut out) 0xffffffff)
    (le.push-u32! (&mut out) 19990903)
    (le.push-u32! (&mut out) 1)
    (le.push-u16! (&mut out) 0xffff)
    ;; Global symbol hash.
    (le.push-u16! (&mut out) 0x8000)
    ;; New DBI build-number encoding.
    (le.push-u16! (&mut out) publics-index)
    ;; Public symbol hash.
    (le.push-u16! (&mut out) 0)
    (le.push-u16! (&mut out) symbols-index)
    ;; Shared symbol records.
    (le.push-u16! (&mut out) 0)
    (le.push-u32! (&mut out) dbi.modules.len)
    (le.push-u32!
      (&mut out)
      (if (= dbi.contributions.len 0)
        0
        (+ 4 dbi.contributions.len)))
    (le.push-u32! (&mut out) section-map-size)
    (le.push-u32! (&mut out) file-info-size)
    (zeroes! (&mut out) 8)
    (le.push-u32! (&mut out) 22)
    ;; Eleven optional debug header indices.
    (le.push-u32! (&mut out) empty-ec-bytes)
    (le.push-u16! (&mut out) 0)
    (le.push-u16! (&mut out) 0x8664)
    (le.push-u32! (&mut out) 0)
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      (& dbi.modules.slots)
      0
      dbi.modules.len)
    (push-sorted-contributions! (&mut out) (& dbi.contributions) image)
    (le.push-u16! (&mut out) (+ sections 1))
    (le.push-u16! (&mut out) (+ sections 1))
    (for [i (iterator.range 0 sections)]
      (let
        [header (+ layout.table (* i 40))]
        [mode (shr (le.read-u32 image (+ header 36)) 29)]
        [rwx (bit-or (bit-and (shr mode 1) 3) (shl (bit-and mode 1) 2))]
        ;; PE stores the high bits in execute/read/write order.
        (push-segment!
          (&mut out)
          (+ i 1)
          (bit-or 0x108 rwx)
          (le.read-u32 image (+ header 8)))))
    (push-segment! (&mut out) (+ sections 1) 0x208 0xffffffff)
    (le.push-u16! (&mut out) modules)
    ;; Readers count files from the per-module u16 counts. This u16 total
    ;; saturates, as in LLVM's writer.
    (le.push-u16!
      (&mut out)
      (if (> names.count 0xffff)
        0xffff
        names.count))
    (for [i (iterator.range 0 modules)]
      (le.push-u16! (&mut out) i))
    (for [i (iterator.range 0 modules)]
      (le.push-u16! (&mut out) (array-ref dbi.file-counts i)))
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      (& dbi.file-offsets.slots)
      0
      dbi.file-offsets.len)
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      (& names.strings.slots)
      0
      names.strings.len)
    (pad4! (&mut out))
    ;; Module name indices of zero refer to the empty EC string.
    (le.push-u32! (&mut out) 0xeffeeffe)
    (le.push-u32! (&mut out) 1)
    (le.push-u32! (&mut out) 1)
    (zeroes! (&mut out) 1)
    (le.push-u32! (&mut out) 1)
    (zeroes! (&mut out) 8)
    (for [i (iterator.range 0 11)]
      (le.push-u16!
        (&mut out)
        (if (= i 5)
          sections-index
          0xffff)))
    (stream (& out))))

(defstruct Public
  (name String)
  (ascii bool)
  (bucket i64)
  (address i64)
  (record i64))

(clone.gen-clone Public)

(define (eq-public [left : (& Public)] [right : (& Public)]) : bool
  (= left.record right.record))

(import (stdlib.vector.vector Public) as publics)

(define (ascii? [name : (& str)]) : bool
  (for [i (iterator.range 0 (string.string-length name))]
    (when (>= (cast (string.string-ref name i) : i64) 128) (return false)))
  true)

(define (lower-ascii [c : i64]) : i64
  (if (and (>= c 65) (<= c 90))
    (+ c 32)
    c))

(define (public-hash-less? [left : (& Public)] [right : (& Public)]) : bool
  (when (!= left.bucket right.bucket) (return (< left.bucket right.bucket)))
  (let
    [length (string.string-length (& left.name))]
    [other (string.string-length (& right.name))]
    (when (!= length other) (return (< length other)))
    (let
      [fold? (and left.ascii right.ascii)]
      (for [i (iterator.range 0 length)]
        (let
          [a (cast (string.string-ref (& left.name) i) : i64)]
          [b (cast (string.string-ref (& right.name) i) : i64)]
          (when fold? (set! a (lower-ascii a)) (set! b (lower-ascii b)))
          (when (!= a b) (return (< a b)))))
      (< left.record right.record))))

(define (public-address-less? [left : (& Public)] [right : (& Public)]) : bool
  (if (= left.address right.address)
    (sort.string-less-borrowed? (& left.name) (& right.name))
    (< left.address right.address)))

;; Stable merge of record indices. Keep the public records and their names in
;; place for both orders, including address ties in the preceding hash order.
(define (sort-public-indices!
  [items : (& items publics.Vec)]
  [order : (&mut (__tl_dyn-array i64))]
  [scratch : (&mut (__tl_dyn-array i64))]
  [lo : i64]
  [hi : i64]
  [by-address : bool]) : unit
  (when (<= (- hi lo) 1) (return unit))
  (let
    [mid (/ (+ lo hi) 2)]
    [a lo]
    [b mid]
    (sort-public-indices! items order scratch lo mid by-address)
    (sort-public-indices! items order scratch mid hi by-address)
    (for [i (iterator.range lo hi)]
      (if (or
        (= a mid)
        (and
          (< b hi)
          (let
            [right (& (array-ref items.slots (array-ref order b)))]
            [left (& (array-ref items.slots (array-ref order a)))]
            (if by-address
              (public-address-less? right left)
              (public-hash-less? right left)))))
        (begin
          (set! (array-ref scratch i) (array-ref order b))
          (+= b 1))
        (begin
          (set! (array-ref scratch i) (array-ref order a))
          (+= a 1))))
    (for [i (iterator.range lo hi)]
      (set! (array-ref order i) (array-ref scratch i)))))

(define (public-hash [items : (& items publics.Vec)]) : msf.Stream
  (let
    [out (bytes.byte-buf-builder-new)]
    [buckets (bytes.byte-buf-builder-new)]
    [record-bytes (* items.len 8)]
    [bitmap-bytes : i64 516]
    [order (__tl_make-array i64 items.len)]
    [scratch (__tl_make-array i64 items.len)]
    (le.push-u32! (&mut out) 0)
    ;; Patched with hash substream extent below.
    (le.push-u32! (&mut out) (* items.len 4))
    (zeroes! (&mut out) 20)
    ;; No thunk map or incremental section offsets.
    (le.push-u32! (&mut out) 0xffffffff)
    (le.push-u32! (&mut out) 0xf12f091a)
    (le.push-u32! (&mut out) record-bytes)
    (le.push-u32! (&mut out) 0)
    (for [i (iterator.range 0 items.len)]
      (set! (array-ref order i) i))
    (sort-public-indices! items (&mut order) (&mut scratch) 0 items.len false)
    (bytes.byte-buf-builder-reserve (&mut out) (+ record-bytes bitmap-bytes))
    (let
      [bitmap (+ out.len record-bytes)]
      [prior : i64 -1]
      (for [i (iterator.range 0 items.len)]
        (let
          [item : (& items Public)
            (& (array-ref items.slots (array-ref order i)))]
          (le.push-u32! (&mut out) (+ item.record 1))
          (le.push-u32! (&mut out) 1)
          (when
            (!= item.bucket prior)
            (let
              [byte (+ bitmap (/ item.bucket 8))]
              (set!
                (array-ref out.slots byte)
                (bit-or
                  (array-ref out.slots byte)
                  (cast (shl 1 (% item.bucket 8)) : u8))))
            (le.push-u32! (&mut buckets) (* 12 i))
            (set! prior item.bucket)))))
    (zeroes! (&mut out) bitmap-bytes)
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      (& buckets.slots)
      0
      buckets.len)
    (le.set-u32! (&mut out.slots) 0 (- out.len 28))
    (le.set-u32! (&mut out.slots) 40 (+ bitmap-bytes buckets.len))
    (sort-public-indices! items (&mut order) (&mut scratch) 0 items.len true)
    (for [i (iterator.range 0 items.len)]
      (le.push-u32!
        (&mut out)
        (array-ref items.slots (array-ref order i)).record))
    (stream (& out))))

(define (build-publics!
  [streams : (&mut (__tl_dyn-array msf.Stream))]
  [g : (& g graph.Graph)]
  [plan : (& plan layout.Plan)]) : Status
  (let
    [out (bytes.byte-buf-builder-new)]
    [items (publics.new)]
    (for [i (iterator.range 0 g.symbols.len)]
      (let
        [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots i))]
        (when
          (and sym.global (> sym.section 0) (= (graph.winner g i) i))
          (let
            [section : (& g graph.LinkSection)
              (& (array-ref g.sections.slots sym.section))]
            (unless
              (and
                (graph.section-live? g section)
                (> section.class 0)
                (!= section.class input.pdata))
              (continue))
            (let
              [span : (& plan layout.Span)
                (& (array-ref plan.sections section.class))]
              [offset (+ section.offset sym.value)]
              (when
                (and (> span.number 0) (< offset span.size))
                (let
                  [name (& sym.name)]
                  [size (cv.align4 (+ 15 (string.string-length name)))]
                  [record out.len]
                  ;; CodeView caps a symbol record at 0xff00 bytes. The
                  ;; stream itself is bounded when the MSF is packed.
                  (when
                    (> size 0xff00)
                    (return
                      (Err
                        (msf.capacity
                          "PDB public name exceeds a CodeView record"))))
                  (le.push-u16! (&mut out) (- size 2))
                  (le.push-u16! (&mut out) 0x110e)
                  (le.push-u32!
                    (&mut out)
                    (if (= section.class input.code)
                      1
                      0))
                  (le.push-u32! (&mut out) offset)
                  (le.push-u16! (&mut out) span.number)
                  (cstring! (&mut out) name)
                  (pad4! (&mut out))
                  (publics.push-ref!
                    (&mut items)
                    (Public
                      (string.copy name)
                      (ascii? name)
                      (% (hash-name name) 4096)
                      (bit-or (shl span.number 32) offset)
                      record)))))))))
    (set! (array-ref streams symbols-index) (stream (& out)))
    (set! (array-ref streams publics-index) (public-hash (& items)))
    (Ok)))

(define identity-domain
  "TypeLisp PE oracle line PDB v1")

(define (hash-bytes! [hash : (&mut sha.Sha256State)] [data : (& bytes)]) : graph.Status
  (match (sha.update! hash data)
    [(Sha256UpdateOk) (Ok)]
    [(Sha256UpdateErr _) (Err "PDB identity hash failed")]))

(define (plain [status : graph.Status]) : Status
  (match status
    [(Ok) (Ok)]
    [(Err message) (Err (msf.failed message))]))

(define (pack-verified [streams : (& streams (__tl_dyn-array msf.Stream))]) : msf.Packed
  (let
    [out (try (msf.pack streams))]
    (match (msf.verify (& out) streams)
      [(Ok) unit]
      [(Err message) (return (Err (msf.failed message)))])
    (Ok out)))

(define (build
  [debug : (& debug cv.Projection)]
  [image : (& (__tl_dyn-array u8))]
  [g : (& graph.Graph)]
  [plan : (& layout.Plan)]) : msf.Packed
  (let
    [modules : i64 0]
    [at : i64 0]
    (while (< at debug.contributions.len)
      (+= modules 1)
      (set! at (module-end debug at)))
    (when
      (> (+ modules first-module-stream) msf.max-streams)
      (return (Err (msf.capacity "PDB modules exceed u16 stream indices"))))
    (let
      [path-bytes : i64 0]
      (for [i (iterator.range 0 debug.files.len)]
        (+=
          path-bytes
          (+ 1 (string.string-length (& (array-ref debug.files.slots i))))))
      ;; Upper bounds for C13 rows with separate file blocks, DBI records,
      ;; checksum and file indices, module headers, and two copies of paths.
      ;; Reject a projection that cannot fit the MSF before building it.
      (when
        (>
          (+
            (* 24 debug.lines.len)
            (* 48 debug.contributions.len)
            (* 32 debug.files.len)
            (* 160 modules)
            (* 2 path-bytes))
          (* msf.max-blocks msf.block-bytes))
        (return (Err (msf.capacity "PDB line streams exceed 4 GiB")))))
    (let
      [sections (le.read-u16 image (+ layout.pe 6))]
      [headers (__tl_make-array u8 (* 40 sections))]
      [names (try (build-names debug))]
      [streams (__tl_make-array msf.Stream (+ first-module-stream modules))]
      [dbi
        (Dbi
          (bytes.byte-buf-builder-new)
          (bytes.byte-buf-builder-new)
          (bytes.byte-buf-builder-new)
          (__tl_make-array i64 modules)
          (__tl_make-array FileSlot debug.files.len))]
      [start : i64 0]
      (bytes.byte-buf-builder-copy-array-range-into
        (&mut headers)
        0
        image
        layout.table
        (* 40 sections))
      (for [i (iterator.range 0 modules)]
        (let
          [end (module-end debug start)]
          (set!
            (array-ref streams (+ first-module-stream i))
            (build-module! (&mut dbi) debug (& names) image i start end))
          ;; ModInfo and the DBI file info count each module's files in u16.
          (when
            (> (array-ref dbi.file-counts i) 0xffff)
            (return
              (Err (msf.capacity "PDB module names more than 65535 files"))))
          (set! start end)))
      (try (build-publics! (&mut streams) g plan))
      (set! (array-ref streams globals-index) (msf.Stream.Absent))
      (set! (array-ref streams 0) (msf.Stream.Present (__tl_make-array u8 0)))
      (set! (array-ref streams 2) (empty-types))
      (set! (array-ref streams 3) (dbi-stream (& dbi) (& names) image sections))
      (set! (array-ref streams 4) (empty-types))
      (set! (array-ref streams names-index) (names-stream (& names)))
      (set! (array-ref streams sections-index) (msf.Stream.Present headers))
      (let
        [hash (sha.new)]
        [word (bytes.byte-buf-builder-with-capacity 4)]
        ;; Private identity domain. Length-frame all streams after the fixed
        ;; old-directory slot and Info, which carries the digest bytes.
        (try
          (plain
            (hash-bytes! (&mut hash) (buf.str-as-bytes (& identity-domain)))))
        (le.push-u32! (&mut word) 0)
        (for [i (iterator.range 2 (array-length streams))]
          (let
            [item : (& streams msf.Stream) (& (array-ref streams i))]
            (le.set-u32! (&mut word.slots) 0 (msf.stream-size item))
            (try
              (plain (hash-bytes! (&mut hash) (__tl_bytes-view word.slots 0 4))))
            (match item
              [(Present raw)
                (try
                  (plain
                    (hash-bytes!
                      (&mut hash)
                      (__tl_bytes-view (deref raw) 0 (array-length raw)))))]
              [(Absent) unit])))
        (match (sha.finalize! (&mut hash))
          [(Sha256FinalizeOk digest)
            (set! (array-ref streams 1) (info-stream (& digest)))
            (pack-verified (& streams))]
          [(Sha256FinalizeErr _) (Err (msf.failed "PDB identity hash failed"))])))))