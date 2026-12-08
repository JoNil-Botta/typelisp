;; Oracle reader for the compiler's ordinary AMD64 COFF C13 line stream and
;; the symbol records of /Z7 C objects. The selected graph and retained COFF
;; bytes come from the same admission.
(import linker_archive_core as ar)
(import linker_pe_codeview_types as cvt)
(import linker_pe_input as input)
(import linker_pe_layout as layout)
(import linker_pe_resolve as resolve)
(import linker_pdb_msf as msf)
(import linker_static_graph as graph)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.iterator)
(import stdlib.format)
(import stdlib.hashmap)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String core) as paths)
(import (vector.vector Contribution core) as contributions)
(import (vector.vector Line core) as lines)
(import (vector.vector Module core) as modules)
(import (vector.vector Global core) as globals)
(import (vector.vector i64 core) as ints)
(import (hashmap.hashmap String i64) as keys)
(cfg test (import stdlib.test))

(defstruct Contribution
  (origin input.ObjectOrigin)
  (debug-section i64)
  (object-byte i64)
  (symbol-slot i64)
  (symbol i64)
  (owner-section i64)
  (owner-offset i64)
  (section-number i64)
  (section-offset i64)
  (size i64)
  (first-line i64)
  (line-count i64))

(defstruct Line
  (file i64)
  (checksum-offset i64)
  (start i64)
  (end i64)
  (line-start i64)
  (line-end i64)
  (statement bool)
  (columns bool)
  (column-start i64)
  (column-end i64))

;; One compiland: an object with line contributions or symbol records.
;; `symbols-start` and `symbols-end` delimit its records in `symbols`.
(defstruct Module
  (origin input.ObjectOrigin)
  (first-contribution i64)
  (contribution-end i64)
  (symbols-start i64)
  (symbols-end i64))

;; A global symbol record at `start` in `global-records`, hashed by `name`.
(defstruct Global
  (name String)
  (start i64))

(defstruct Projection
  (files paths.Vec)
  (contributions contributions.Vec)
  (lines lines.Vec)
  (modules modules.Vec)
  (symbols buf.ByteBufBuilder)
  (globals globals.Vec)
  (global-records buf.ByteBufBuilder))

(define (projection) : Projection
  (Projection
    (paths.new)
    (contributions.new)
    (lines.new)
    (modules.new)
    (buf.byte-buf-builder-new)
    (globals.new)
    (buf.byte-buf-builder-new)))

(defenum ResultProjection
  (Ok Projection)
  (Err msf.Failure))

(defstruct Container
  (:lifetimes obj)
  (object (& obj resolve.Object))
  (section i64)
  (start i64)
  (end i64)
  (last-relocation i64)
  (first-edge i64))

(defstruct Tables
  (strings i64)
  (strings-end i64)
  (checksums i64)
  (checksums-end i64))

(defenum ResultTables
  (Ok Tables)
  (Err String))

(defstruct FileEntry
  (start i64)
  (size i64)
  (file i64)
  (canonical i64))

(defenum ResultFiles
  (Ok (__tl_dyn-array FileEntry))
  (Err String))

(define (error-at [c : (& (Container obj))] [at : i64] [message : String]) : String
  (input.debug-error (& c.object.origin) c.section at message))

(define (align4 [at : i64]) : i64
  (bit-and (+ at 3) (bit-not 3)))

(define (tables [c : (& (Container obj))]) : ResultTables
  (let
    [raw (& c.object.raw)]
    [at (+ c.start 4)]
    [out (Tables -1 -1 -1 -1)]
    (unless
      (and
        (reader.range-present? c.end c.start 4)
        (= (le.read-u32 raw c.start) 4))
      (return (Err (error-at c c.start "expected C13 signature"))))
    (while (< at c.end)
      (unless
        (reader.range-present? c.end at 8)
        (return (Err (error-at c at "short C13 subsection header"))))
      (let
        [start (+ at 8)]
        [size (le.read-u32 raw (+ at 4))]
        [end (+ start size)]
        [next (+ start (align4 size))]
        (unless
          (<= next c.end)
          (return
            (Err (error-at c (+ at 4) "C13 subsection extent or alignment"))))
        (for [pad (iterator.range end next)]
          (unless
            (= (le.byte-le-at raw pad) 0)
            (return (Err (error-at c pad "nonzero C13 subsection padding")))))
        (cond
          [(= (le.read-u32 raw at) 0xf3)
            (when
              (>= out.strings 0)
              (return (Err (error-at c at "duplicate C13 string table"))))
            (unless
              (and
                (> size 0)
                (= (le.byte-le-at raw start) 0)
                (= (le.byte-le-at raw (- end 1)) 0))
              (return (Err (error-at c start "invalid C13 string table"))))
            (set! out.strings start)
            (set! out.strings-end end)]
          [(= (le.read-u32 raw at) 0xf4)
            (when
              (>= out.checksums 0)
              (return (Err (error-at c at "duplicate C13 checksum table"))))
            (set! out.checksums start)
            (set! out.checksums-end end)]
          [(= (le.read-u32 raw at) 0xf2)
            (unless
              (>= size 12)
              (return (Err (error-at c (+ at 4) "short C13 line header"))))]
          [(= (le.read-u32 raw at) 0xf1) unit]
          [(= (le.read-u32 raw at) 0xf6)
            (return
              (Err
                (error-at
                  c
                  at
                  "inlinee lines (C13 subsection 0xf6) are not supported yet; compile without inlining (/Ob0)")))]
          [(= (le.read-u32 raw at) 0xf5)
            (return
              (Err
                (error-at
                  c
                  at
                  "frame data (C13 subsection 0xf5) is not supported yet")))]
          [else (return (Err (error-at c at "unsupported C13 subsection")))])
        (set! at next)))
    (Ok out)))

(define (checksum-size [kind : i64]) : i64
  (cond
    [(= kind 0) 0]
    [(= kind 1) 16]
    [(= kind 2) 20]
    [(= kind 3) 32]
    [else -1]))

;; Entries are indexed by the 4-byte word at which they start, the unit of a
;; line block's checksum offset; other words keep start -1. Each entry is a
;; name offset, a checksum size and kind (none, MD5, SHA-1 or SHA-256), the
;; checksum, then padding to 4 bytes.
(define (file-entries! [c : (& (Container obj))] [t : (& Tables)]) : ResultFiles
  (let
    [raw (& c.object.raw)]
    [count (/ (- t.checksums-end t.checksums) 4)]
    [files (__tl_make-array FileEntry count)]
    ;; Entries may repeat a filename. Each string is scanned and later copied
    ;; once, through the first entry that names it, so both stay linear in
    ;; the string table.
    [first (__tl_make-array i64 (- t.strings-end t.strings))]
    [at t.checksums]
    (for [i (iterator.range 0 count)]
      (set! (array-ref files i) (FileEntry -1 0 -1 -1)))
    (while (< at t.checksums-end)
      (unless
        (reader.range-present? t.checksums-end at 6)
        (return (Err (error-at c at "partial C13 checksum entry"))))
      (let
        [i (/ (- at t.checksums) 4)]
        [offset (le.read-u32 raw at)]
        [start (+ t.strings offset)]
        [end start]
        [bytes (le.byte-le-at raw (+ at 4))]
        [next (+ t.checksums (align4 (+ (- at t.checksums) 6 bytes)))]
        (unless
          (and
            (= bytes (checksum-size (le.byte-le-at raw (+ at 5))))
            (<= next t.checksums-end))
          (return (Err (error-at c (+ at 4) "unsupported C13 checksum entry"))))
        ;; A name may be empty: the compiler emits `.cv_file N ""` for code
        ;; with no source path. The table's leading NUL is the empty name at
        ;; offset 0.
        (unless
          (and
            (< start t.strings-end)
            (or (= offset 0) (= (le.byte-le-at raw (- start 1)) 0)))
          (return (Err (error-at c at "invalid C13 filename offset"))))
        (if (> (array-ref first offset) 0)
          (set!
            (array-ref files i)
            (FileEntry start 0 -1 (- (array-ref first offset) 1)))
          (begin
            ;; The validated terminal NUL bounds the search.
            (while (!= (le.byte-le-at raw end) 0)
              (+= end 1))
            (set! (array-ref first offset) (+ i 1))
            (set! (array-ref files i) (FileEntry start (- end start) -1 i))))
        (set! at next)))
    (Ok files)))

(define (record-byte [c : (& (Container obj))] [edge : i64]) : i64
  (- c.last-relocation (* 10 (- c.first-edge edge))))

(define (read-lines!
  [c : (& (Container obj))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [at : i64]
  [end : i64]
  [fixups : (&mut (__tl_dyn-array i32))]
  [files : (&mut files (__tl_dyn-array FileEntry))]
  [out : (&mut Projection)]) : graph.Status
  (let
    [raw (& c.object.raw)]
    [slot (/ (- at c.start) 4)]
    [off-edge (- (cast (array-ref fixups slot) : i64) 1)]
    [seg-edge (- (cast (array-ref fixups (+ slot 1)) : i64) 1)]
    [flags (le.read-u16 raw (+ at 6))]
    [size (le.read-u32 raw (+ at 8))]
    (when
      (or (< off-edge 0) (!= (array-ref g.edges.slots off-edge).kind 11))
      (return (Err (error-at c at "expected C13 SECREL fixup"))))
    (when
      (or (< seg-edge 0) (!= (array-ref g.edges.slots seg-edge).kind 10))
      (return (Err (error-at c (+ at 4) "expected C13 SECTION fixup"))))
    (let
      [off-record (record-byte c off-edge)]
      [seg-record (record-byte c seg-edge)]
      [id (le.read-u32 raw (+ off-record 4))]
      [symbol (+ (le.read-u32 raw 8) (* id 18))]
      [physical (le.read-u16 raw (+ symbol 12))]
      [value (le.read-u32 raw (+ symbol 8))]
      (unless
        (= id (le.read-u32 raw (+ seg-record 4)))
        (return
          (Err
            (error-at
              c
              (+ seg-record 4)
              "C13 fixups name different physical symbols"))))
      (unless
        (= (le.read-u32 raw at) 0)
        (return (Err (error-at c at "nonzero C13 SECREL addend"))))
      (unless
        (= (le.read-u16 raw (+ at 4)) 0)
        (return (Err (error-at c (+ at 4) "nonzero C13 SECTION addend"))))
      (unless
        (<= flags 1)
        (return (Err (error-at c (+ at 6) "unsupported C13 line flags"))))
      (unless
        (and (> physical 0) (<= physical (le.read-u16 raw 2)))
        (return
          (Err
            (error-at
              c
              (+ off-record 4)
              "C13 target is not a defined code symbol"))))
      (let
        [owner-id (+ c.object.first-section (- physical 1))]
        [owner : (& g graph.LinkSection)
          (& (array-ref g.sections.slots owner-id))]
        [owner-flags (le.read-u32 raw (+ 56 (* (- physical 1) 40)))]
        [columns (= flags 1)]
        [first out.lines.len]
        [block (+ at 12)]
        [previous : i64 -1]
        ;; Admission already checked the name and flags. The flags preserve
        ;; the original class even if COMDAT selection discarded this owner.
        (unless
          (input.code-flags? owner-flags)
          (return
            (Err
              (error-at c (+ off-record 4) "C13 target is not a code section"))))
        (unless
          (reader.range-present? owner.size value size)
          (return
            (Err
              (error-at
                c
                (+ at 8)
                (format.format
                  "C13 contribution from {} of size {} exceeds physical owner {} of size {}"
                  value
                  size
                  physical
                  owner.size)))))
        (set! (array-ref fixups slot) (cast 0 : i32))
        (set! (array-ref fixups (+ slot 1)) (cast 0 : i32))
        (while (< block end)
          (unless
            (reader.range-present? end block 12)
            (return (Err (error-at c block "short C13 file block"))))
          (let
            [checksum (le.read-u32 raw block)]
            [index (/ checksum 4)]
            [count (le.read-u32 raw (+ block 4))]
            [length (le.read-u32 raw (+ block 8))]
            [rows (+ block 12)]
            [cols (+ rows (* count 8))]
            (unless
              (and
                (= (% checksum 4) 0)
                (< index (array-length files))
                (>= (array-ref (deref files) index).start 0))
              (return
                (Err
                  (error-at c block "invalid module-local C13 checksum offset"))))
            (unless
              (and
                (> count 0)
                (=
                  length
                  (+
                    12
                    (*
                      count
                      (if columns
                        12
                        8))))
                (reader.range-present? end block length))
              (return
                (Err (error-at c (+ block 8) "invalid C13 file block extent"))))
            (let
              [canonical (array-ref (deref files) index).canonical]
              [file : (&mut files FileEntry)
                (&mut (array-ref (deref files) canonical))]
              (when
                (and (graph.section-live? g owner) (< file.file 0))
                (let
                  [path (buf.byte-buf-builder-with-capacity file.size)]
                  (buf.byte-buf-builder-append-array-range
                    (&mut path)
                    raw
                    file.start
                    file.size)
                  (set! file.file out.files.len)
                  (paths.push-ref!
                    (&mut out.files)
                    (buf.byte-buf-builder-finish-string (& path)))))
              (for [i (iterator.range 0 count)]
                (let
                  [row (+ rows (* 8 i))]
                  [col (+ cols (* 4 i))]
                  [delta (le.read-u32 raw row)]
                  [bits (le.read-u32 raw (+ row 4))]
                  [line (bit-and bits 0xffffff)]
                  [end-line (+ line (bit-and (shr bits 24) 0x7f))]
                  [start-col
                    (if columns
                      (le.read-u16 raw col)
                      0)]
                  [end-col
                    (if columns
                      (le.read-u16 raw (+ col 2))
                      0)]
                  (unless
                    (and (<= previous delta) (<= delta size))
                    (return
                      (Err (error-at c row "invalid C13 row displacement"))))
                  (when
                    (> end-line 0xffffff)
                    (return
                      (Err (error-at c (+ row 4) "C13 line number overflow"))))
                  (when
                    (and (> end-col 0) (< end-col start-col))
                    (return
                      (Err (error-at c (+ col 2) "invalid C13 column range"))))
                  (set! previous delta)
                  (when
                    (graph.section-live? g owner)
                    (when
                      (> out.lines.len first)
                      (set!
                        (array-ref out.lines.slots (- out.lines.len 1)).end
                        delta))
                    (lines.push-ref!
                      (&mut out.lines)
                      (Line
                        file.file
                        checksum
                        delta
                        size
                        line
                        end-line
                        (>= bits 0x80000000)
                        columns
                        start-col
                        end-col))))))
            (+= block length)))
        (when
          (and (graph.section-live? g owner) (> out.lines.len first))
          (let
            [span : (& p layout.Span) (& (array-ref p.sections owner.class))]
            [offset (+ owner.offset value)]
            [origin (& c.object.origin)]
            [target (array-ref g.edges.slots off-edge).symbol]
            (unless
              (and
                (> span.number 0)
                (reader.range-present? span.size offset size))
              (return
                (Err
                  (error-at c at "C13 contribution outside selected PE section"))))
            (contributions.push-ref!
              (&mut out.contributions)
              (Contribution
                (input.ObjectOrigin
                  (ar.clone-archive-member-id (& origin.member))
                  origin.payload-offset)
                c.section
                at
                id
                target
                physical
                value
                span.number
                offset
                size
                first
                (- out.lines.len first)))))))
    (Ok)))

;; Symbol records (C13 subsection 0xf1) of one object. `object` selects its
;; type index map; `module` is the index its compiland takes. `open` holds the
;; positions in `Projection.symbols` of the scopes still open, and `dead` the
;; depth inside a procedure whose code did not survive GC or COMDAT selection.
(defstruct Scopes
  (object i64)
  (module i64)
  (start i64)
  (open ints.Vec)
  (dead i64))

(define (proc? [kind : i64]) : bool
  (or (= kind 0x110f) (= kind 0x1110) (= kind 0x1146) (= kind 0x1147)))

;; Procedures, thunks, blocks and separated code open a scope; S_END and
;; S_PROC_ID_END close it.
(define (opens-scope? [kind : i64]) : bool
  (or (proc? kind) (= kind 0x1102) (= kind 0x1103) (= kind 0x1132)))

(define (closes-scope? [kind : i64]) : bool
  (or (= kind 0x0006) (= kind 0x114f)))

;; S_LDATA32, S_GDATA32, S_LTHREAD32 and S_GTHREAD32.
(define (data? [kind : i64]) : bool
  (or (= kind 0x110c) (= kind 0x110d) (= kind 0x1112) (= kind 0x1113)))

;; A procedure's address is at 32 and its name at 39, global data's at 8 and
;; 14; a scope's end offset is at 8.
(define (min-symbol-length [kind : i64]) : i64
  (cond [(proc? kind) 40] [(data? kind) 15] [(opens-scope? kind) 16] [else 4]))

;; Kinds that hold no type index and no string table offset.
(define (plain-symbol? [kind : i64]) : bool
  (or
    (closes-scope? kind)
    (= kind 0x1012)
    (= kind 0x1019)
    (= kind 0x1101)
    (= kind 0x1102)
    (= kind 0x1103)
    (= kind 0x1105)
    (= kind 0x1116)
    (= kind 0x1124)
    (= kind 0x1132)
    (= kind 0x113a)
    (= kind 0x113c)
    (= kind 0x113d)
    (and (>= kind 0x1141) (<= kind 0x1145))
    (= kind 0x1159)))

;; Rewrites the record's type or id index into the merged streams. As in the
;; Microsoft linkers, a procedure names its TPI type, not its id, in a PDB.
(define (symbol-types!
  [types : (& cvt.Types)]
  [object : i64]
  [rec : (&mut (__tl_dyn-array u8))]
  [kind : i64]) : String
  (cond
    [(or (= kind 0x110f) (= kind 0x1110))
      (cvt.symbol-index! types object rec 28 false)]
    [(or (= kind 0x1146) (= kind 0x1147))
      (let
        [why (cvt.symbol-index! types object rec 28 true)]
        (when
          (string.eq (& why) "")
          (le.set-u32!
            rec
            28
            (cvt.function-type types (le.read-u32 (& (deref rec)) 28)))
          (le.set-u16!
            rec
            2
            (if (= kind 0x1147)
              0x1110
              0x110f)))
        why)]
    [(or
        (data? kind)
        (= kind 0x1106)
        (= kind 0x1107)
        (= kind 0x1108)
        (= kind 0x113e))
      (cvt.symbol-index! types object rec 4 false)]
    [(or (= kind 0x110b) (= kind 0x1111))
      (cvt.symbol-index! types object rec 8 false)]
    [(or (= kind 0x1139) (= kind 0x115e))
      (cvt.symbol-index! types object rec 12 false)]
    [(= kind 0x114c) (cvt.symbol-index! types object rec 4 true)]
    [(= kind 0x114f)
      (le.set-u16! rec 2 0x0006)
      ""]
    [(plain-symbol? kind) ""]
    [(or
        (= kind 0x114d)
        (= kind 0x114e)
        (= kind 0x115a)
        (= kind 0x115b)
        (= kind 0x115d)
        (= kind 0x1168))
      "inlined-function symbols are not supported yet; compile without inlining (/Ob0)"]
    [else (format.format "unsupported CodeView symbol kind 0x{:x}" kind)]))

;; The PE section number (from bit 32) and section offset of a fixup's
;; target, or -1 when the section holding it was collected or discarded. A
;; symbol defined in this object names its own section, as line blocks do,
;; even when COMDAT selection kept another copy.
(define (target-address
  [c : (& (Container obj))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [edge : i64]) : i64
  (let
    [raw (& c.object.raw)]
    [id (le.read-u32 raw (+ (record-byte c edge) 4))]
    [symbol (+ (le.read-u32 raw 8) (* id 18))]
    [physical (le.read-u16 raw (+ symbol 12))]
    [section : i64 -1]
    [value : i64 0]
    (if (and (> physical 0) (<= physical (le.read-u16 raw 2)))
      (begin
        (set! section (+ c.object.first-section (- physical 1)))
        (set! value (le.read-u32 raw (+ symbol 8))))
      (let
        [winner (graph.winner g (array-ref g.edges.slots edge).symbol)]
        (when
          (>= winner 0)
          (set! section (array-ref g.symbols.slots winner).section)
          (set! value (array-ref g.symbols.slots winner).value))))
    (when (< section 0) (return -1))
    (let
      [owner : (& g graph.LinkSection) (& (array-ref g.sections.slots section))]
      (unless (and (graph.section-live? g owner) (> owner.class 0)) (return -1))
      (let
        [span : (& p layout.Span) (& (array-ref p.sections owner.class))]
        (if (> span.number 0)
          (bit-or (shl span.number 32) (+ owner.offset value))
          -1)))))

;; The fixup at `field` of the record at `at`, as an edge, or -1.
(define (fixup-at
  [c : (& (Container obj))]
  [fixups : (& (__tl_dyn-array i32))]
  [at : i64]
  [field : i64]) : i64
  (let
    [offset (+ (- at c.start) field)]
    (if (= (% offset 4) 0)
      (- (cast (array-ref fixups (/ offset 4)) : i64) 1)
      -1)))

;; Consumes the fixups of the `length`-byte record at `at`, resolving them into
;; its copy `rec` unless it is dropped. A fixup reaching a collected section
;; resolves to zero, as in the Microsoft linkers.
(define (symbol-fixups!
  [c : (& (Container obj))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [at : i64]
  [length : i64]
  [fixups : (&mut (__tl_dyn-array i32))]
  [rec : (&mut (__tl_dyn-array u8))]
  [keep : bool]) : String
  (let
    [base (- at c.start)]
    (for [word (iterator.range (/ (+ base 3) 4) (/ (+ base length 3) 4))]
      (let
        [entry (cast (array-ref (deref fixups) word) : i64)]
        [field (- (* word 4) base)]
        (when
          (> entry 0)
          (set! (array-ref (deref fixups) word) (cast 0 : i32))
          (when
            keep
            (let
              [kind (array-ref g.edges.slots (- entry 1)).kind]
              [address (target-address c g p (- entry 1))]
              (cond
                [(and (= kind 11) (<= (+ field 4) length))
                  (le.set-u32!
                    rec
                    field
                    (if (< address 0)
                      0
                      (+
                        (le.read-u32 (& (deref rec)) field)
                        (bit-and address 0xffffffff))))]
                [(and (= kind 10) (<= (+ field 2) length))
                  (le.set-u16!
                    rec
                    field
                    (if (< address 0)
                      0
                      (+ (le.read-u16 (& (deref rec)) field) (shr address 32))))]
                [else (return "unsupported CodeView symbol fixup")]))))))
    ""))

;; Appends a global record unless an identical one is already present.
(define (push-global!
  [out : (&mut Projection)]
  [seen : (&mut keys.Map)]
  [rec : (& (__tl_dyn-array u8))]
  [name : i64]) : String
  (let
    [end
      (if (< name 0)
        -1
        (cvt.name-end rec name))]
    (when (< end 0) (return "invalid CodeView symbol name"))
    (let
      [key (cvt.text rec 0 (array-length rec))]
      (when
        (<
          (keys.lookup-value-or (keys.get-borrowed (& (deref seen)) (& key)) -1)
          0)
        (keys.insert-ref! seen key 0)
        (globals.push-ref!
          (&mut out.globals)
          (Global (cvt.text rec name (- (- end name) 1)) out.global-records.len))
        (buf.byte-buf-builder-append-array-range
          (&mut out.global-records)
          rec
          0
          (array-length rec)))
      "")))

;; S_PROCREF or S_LPROCREF for the procedure at module stream `offset`.
;; Like MSVC, the module field counts from one.
(define (procref [rec : (& (__tl_dyn-array u8))] [module : i64] [offset : i64]) : (__tl_dyn-array
    u8)
  (let
    [end (cvt.name-end rec 39)]
    [out (buf.byte-buf-builder-new)]
    [size
      (align4
        (+
          14
          (if (< end 0)
            0
            (- end 39))))]
    (le.push-u16! (&mut out) (- size 2))
    (le.push-u16!
      (&mut out)
      (if (= (le.read-u16 rec 2) 0x1110)
        0x1125
        0x1127))
    (le.push-u32! (&mut out) 0)
    (le.push-u32! (&mut out) offset)
    (le.push-u16! (&mut out) (+ module 1))
    (when
      (>= end 0)
      (buf.byte-buf-builder-append-array-range (&mut out) rec 39 (- end 39)))
    (while (< out.len size)
      (buf.byte-buf-builder-push (&mut out) 0))
    (buf.byte-buf-builder-to-array (& out))))

;; Rewrites the symbol records of the subsection [at, end) into the module
;; stream and the global records. Global data, and UDTs and constants outside
;; any scope, are global records only; procedures add a reference to theirs.
(define (read-symbols!
  [c : (& (Container obj))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [types : (& cvt.Types)]
  [at : i64]
  [end : i64]
  [fixups : (&mut (__tl_dyn-array i32))]
  [s : (&mut Scopes)]
  [seen : (&mut keys.Map)]
  [out : (&mut Projection)]) : graph.Status
  (let
    [raw (& c.object.raw)]
    (while (< at end)
      (unless
        (reader.range-present? end at 4)
        (return (Err (error-at c at "short CodeView symbol record"))))
      (let
        [length (+ 2 (le.read-u16 raw at))]
        [kind (le.read-u16 raw (+ at 2))]
        [depth s.open.len]
        [rec (__tl_make-array u8 (align4 length))]
        [keep (= s.dead 0)]
        (unless
          (and
            (reader.range-present? end at length)
            (>= length (min-symbol-length kind)))
          (return (Err (error-at c at "invalid CodeView symbol record length"))))
        (cond
          [(not keep)
            (when (opens-scope? kind) (+= s.dead 1))
            (when (closes-scope? kind) (set! s.dead (- s.dead 1)))]
          [(or (proc? kind) (and (= depth 0) (data? kind)))
            (let
              [edge
                (fixup-at
                  c
                  fixups
                  at
                  (if (proc? kind)
                    32
                    8))]
              (when
                (< edge 0)
                (return
                  (Err (error-at c at "CodeView symbol has no address fixup"))))
              (when
                (< (target-address c g p edge) 0)
                (set! keep false)
                (when (proc? kind) (set! s.dead 1))))]
          [else unit])
        (buf.byte-buf-builder-copy-array-range-into (&mut rec) 0 raw at length)
        (le.set-u16! (&mut rec) 0 (- (array-length rec) 2))
        (let
          [why (symbol-fixups! c g p at length fixups (&mut rec) keep)]
          (unless (string.eq (& why) "") (return (Err (error-at c at why)))))
        (when
          keep
          (let
            [why (symbol-types! types s.object (&mut rec) kind)]
            [offset (+ 4 (- out.symbols.len s.start))]
            [global (le.read-u16 (& rec) 2)]
            [name : i64 -1]
            [module? true]
            (unless (string.eq (& why) "") (return (Err (error-at c at why))))
            (when
              (closes-scope? kind)
              (when
                (= depth 0)
                (return
                  (Err (error-at c at "unbalanced CodeView symbol scope"))))
              (le.set-u32!
                (&mut out.symbols.slots)
                (+ (array-ref s.open.slots (- depth 1)) 8)
                offset)
              (set! s.open.len (- depth 1)))
            (when
              (opens-scope? kind)
              (le.set-u32!
                (&mut rec)
                4
                (if (= depth 0)
                  0
                  (+ 4 (- (array-ref s.open.slots (- depth 1)) s.start))))
              (ints.push-ref! (&mut s.open) out.symbols.len))
            (cond
              [(or (= global 0x110d) (= global 0x1113))
                (set! module? false)
                (set! name 14)]
              [(> depth 0) unit]
              [(data? global) (set! name 14)]
              [(= global 0x1107)
                (set! module? false)
                (set! name (cvt.after-numeric (& rec) 8))]
              [(= global 0x1108)
                (set! module? false)
                (set! name 8)]
              [else unit])
            (when
              (>= name 0)
              (let
                [why (push-global! out seen (& rec) name)]
                (unless
                  (string.eq (& why) "")
                  (return (Err (error-at c at why))))))
            (when
              (proc? global)
              (let
                [ref (procref (& rec) s.module offset)]
                [why (push-global! out seen (& ref) 14)]
                (unless
                  (string.eq (& why) "")
                  (return (Err (error-at c at why))))))
            (when
              module?
              (buf.byte-buf-builder-append-array-range
                (&mut out.symbols)
                (& rec)
                0
                (array-length rec)))))
        (+= at length)))
    (Ok)))

(define (read-container!
  [c : (& (Container obj))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [types : (& cvt.Types)]
  [t : (& Tables)]
  [files : (&mut files (__tl_dyn-array FileEntry))]
  [s : (&mut Scopes)]
  [seen : (&mut keys.Map)]
  [out : (&mut Projection)]) : graph.Status
  (let
    [size (- c.end c.start)]
    [fixups (__tl_make-array i32 (/ (+ size 3) 4))]
    [edge c.first-edge]
    [at (+ c.start 4)]
    [raw (& c.object.raw)]
    ;; Reuse the checked edge chain, in reverse physical relocation order.
    (while (>= edge 0)
      (let
        [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        (unless
          (= (% e.offset 4) 0)
          (return (Err (error-at c (record-byte c edge) "unaligned C13 fixup"))))
        (set! (array-ref fixups (/ e.offset 4)) (cast (+ edge 1) : i32))
        (set! edge e.next)))
    ;; `tables` checked the subsection chain.
    (while (< at c.end)
      (let
        [size (le.read-u32 raw (+ at 4))]
        [start (+ at 8)]
        (when
          (= (le.read-u32 raw at) 0xf2)
          (when
            (< t.checksums 0)
            (return (Err (error-at c at "missing C13 checksum table"))))
          (try (read-lines! c g p start (+ start size) (&mut fixups) files out)))
        (when
          (= (le.read-u32 raw at) 0xf1)
          (try
            (read-symbols!
              c
              g
              p
              types
              start
              (+ start size)
              (&mut fixups)
              s
              seen
              out)))
        (set! at (+ start (align4 size)))))
    (when
      (or (> s.open.len 0) (> s.dead 0))
      (return (Err (error-at c c.end "unterminated CodeView symbol scope"))))
    (for [i (iterator.range 0 (array-length fixups))]
      (let
        [entry (array-ref fixups i)]
        (when
          (> entry 0)
          (return
            (Err
              (error-at
                c
                (record-byte c (- (cast entry : i64) 1))
                "unexpected C13 fixup"))))))
    (Ok)))

(define (container
  [object : (& obj resolve.Object)]
  [g : (& g graph.Graph)]
  [j : i64]) : (Container obj)
  (let
    [raw (& object.raw)]
    [sec : (& g graph.LinkSection)
      (& (array-ref g.sections.slots (+ object.first-section j)))]
    [h (+ 20 (* 40 j))]
    [start (le.read-u32 raw (+ h 20))]
    [overflow (!= (bit-and (le.read-u32 raw (+ h 36)) 0x01000000) 0)]
    [relocs (le.read-u32 raw (+ h 24))]
    [count
      (if overflow
        (le.read-u32 raw relocs)
        (le.read-u16 raw (+ h 32)))]
    (Container
      object
      (+ j 1)
      start
      (+ start sec.size)
      (+ relocs (* 10 (- count 1)))
      sec.first-edge)))

(define (codeview?
  [object : (& resolve.Object)]
  [g : (& graph.Graph)]
  [j : i64]) : bool
  (=
    (array-ref g.sections.slots (+ object.first-section j)).class
    input.codeview))

(define (project-object!
  [object : (& obj resolve.Object)]
  [index : i64]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [types : (& cvt.Types)]
  [seen : (&mut keys.Map)]
  [out : (&mut Projection)]) : graph.Status
  (let
    [sections (le.read-u16 (& object.raw) 2)]
    [s (Scopes index out.modules.len out.symbols.len (ints.new) 0)]
    [first out.contributions.len]
    ;; /Gy splits one object's CodeView across associative `.debug$S`
    ;; sections that share its single string and checksum tables.
    [t (Tables -1 -1 -1 -1)]
    [checks : i64 -1]
    (for [j (iterator.range 0 sections)]
      (when
        (codeview? object g j)
        (let
          [c (container object g j)]
          [part (try (tables (& c)))]
          (when
            (>= part.strings 0)
            (when
              (>= t.strings 0)
              (return
                (Err (error-at (& c) c.start "duplicate C13 string table"))))
            (set! t.strings part.strings)
            (set! t.strings-end part.strings-end))
          (when
            (>= part.checksums 0)
            (when
              (>= t.checksums 0)
              (return
                (Err (error-at (& c) c.start "duplicate C13 checksum table"))))
            (set! t.checksums part.checksums)
            (set! t.checksums-end part.checksums-end)
            (set! checks j)))))
    (let
      [files
        (if (< checks 0)
          (__tl_make-array FileEntry 0)
          (let
            [c (container object g checks)]
            (when
              (< t.strings 0)
              (return (Err (error-at (& c) c.start "missing C13 string table"))))
            (try (file-entries! (& c) (& t)))))]
      (for [j (iterator.range 0 sections)]
        (when
          (codeview? object g j)
          (try
            (read-container!
              (& (container object g j))
              g
              p
              types
              (& t)
              (&mut files)
              (&mut s)
              seen
              out)))))
    (when
      (or (> out.contributions.len first) (> out.symbols.len s.start))
      (modules.push-ref!
        (&mut out.modules)
        (Module
          (input.ObjectOrigin
            (ar.clone-archive-member-id (& object.origin.member))
            object.origin.payload-offset)
          first
          out.contributions.len
          s.start
          out.symbols.len)))
    (Ok)))

(define (project
  [inspect : (& inspect resolve.Inspection)]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [types : (& cvt.Types)]) : ResultProjection
  (let
    ;; Rows, contributions, symbol records, scanned C13 bytes and copied paths
    ;; are linear in the admitted inputs, which `input.max-bytes` bounds. The
    ;; PDB's format limits are checked when its streams are sized.
    [out (projection)]
    [seen (keys.with-capacity 64)]
    (for [i (iterator.range 0 inspect.objects.len)]
      (let
        [object : (& inspect resolve.Object)
          (& (array-ref inspect.objects.slots i))]
        (match (project-object! object i g p types (&mut seen) (&mut out))
          [(Ok) unit]
          [(Err why) (return (Err (msf.failed why)))])))
    (Ok out)))

;; A C13 table as the compiler writes it for files "a.tl" and "", plus a third
;; entry naming the table's leading empty string. `second` replaces the
;; offset of the compiler's empty name.
(cfg
  test
  (define (filename-fixture [second : i64]) : (__tl_dyn-array u8)
    (let
      [out (buf.byte-buf-builder-new)]
      (le.push-u32! (&mut out) 4)
      (le.push-u32! (&mut out) 0xf3)
      (le.push-u32! (&mut out) 8)
      ;; "\0a.tl\0" then the empty name's NUL at offset 6, then padding.
      (le.push-u32! (&mut out) 0x742e6100)
      (le.push-u32! (&mut out) 0x6c)
      (le.push-u32! (&mut out) 0xf4)
      (le.push-u32! (&mut out) 24)
      (for [offset (iterator.range 0 3)]
        (le.push-u32!
          (&mut out)
          (cond [(= offset 0) 1] [(= offset 1) second] [else 0]))
        (le.push-u32! (&mut out) 0))
      (buf.byte-buf-builder-to-array (& out)))))

(cfg
  test
  (define (filename-entries [second : i64]) : ResultFiles
    (let
      [object (resolve.Object (input.primary) 1 (filename-fixture second))]
      [c (Container (& object) 1 0 (array-length object.raw) 0 -1)]
      (match (tables (& c))
        [(Ok t) (file-entries! (& c) (& t))]
        [(Err message) (Err message)]))))

(test
  empty-c13-filenames
  (match (filename-entries 6)
    [(Ok files)
      ;; Three 8-byte entries, indexed by the 4-byte word each starts at.
      (test.assert-i64-eq (array-length files) 6 "checksum words")
      (test.assert-i64-eq (array-ref files 0).size 4 "named file")
      (test.assert-i64-eq (array-ref files 2).size 0 "compiler empty name")
      (test.assert-i64-eq (array-ref files 4).size 0 "leading empty name")
      (for [word (iterator.range 0 3)]
        (test.assert-i64-eq
          (array-ref files (+ 1 (* 2 word))).start
          -1
          "entry interior"))]
    [(Err message) (test.assert-true false message)])
  ;; Offset 2 starts inside "a.tl"; offset 8 is past the table.
  (for [bad (iterator.range 0 2)]
    (match (filename-entries
      (if (= bad 0)
        2
        8))
      [(Ok _) (test.assert-true false "C13 filename offset accepted")]
      [(Err message)
        (test.assert-true
          (string.contains (& message) "invalid C13 filename offset")
          message)])))

;; One CodeView symbol record of `length` bytes, holding only its header.
(cfg
  test
  (define (short-symbol-status [kind : i64] [length : i64]) : graph.Status
    (let
      [raw (__tl_make-array u8 length)]
      (le.set-u16! (&mut raw) 0 (- length 2))
      (le.set-u16! (&mut raw) 2 kind)
      (let
        [object (resolve.Object (input.primary) 1 raw)]
        [c (Container (& object) 1 0 length 0 -1)]
        [fixups (__tl_make-array i32 (/ (+ length 3) 4))]
        [s (Scopes 0 0 0 (ints.new) 0)]
        [seen (keys.with-capacity 4)]
        [out (projection)]
        (read-symbols!
          (& c)
          (& (graph.new))
          (& (layout.Plan (make-array layout.Span 11) 0 0 4096 0 0))
          (& (cvt.empty))
          0
          length
          (&mut fixups)
          (&mut s)
          (&mut seen)
          (&mut out))))))

(test
  short-codeview-symbols
  ;; S_GPROC32 too short for its address or its name, and S_GDATA32 too
  ;; short for its address, as the last record of the subsection.
  (for [case (iterator.range 0 3)]
    (match (short-symbol-status
      (if (= case 2)
        0x110d
        0x1110)
      (cond [(= case 0) 16] [(= case 1) 36] [else 4]))
      [(Ok) (test.assert-true false "short CodeView symbol accepted")]
      [(Err message)
        (test.assert-true
          (string.contains (& message) "invalid CodeView symbol record length")
          message)])))