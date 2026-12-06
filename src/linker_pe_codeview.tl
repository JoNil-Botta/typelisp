;; Oracle reader for the compiler's ordinary AMD64 COFF C13 line stream.
;; The selected graph and retained COFF bytes come from the same admission.
(import linker_archive_core as ar)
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
(import stdlib.vector)
(import (vector.vector String core) as paths)
(import (vector.vector Contribution core) as contributions)
(import (vector.vector Line core) as lines)
(cfg test (import stdlib.string))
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

(defstruct Projection
  (files paths.Vec)
  (contributions contributions.Vec)
  (lines lines.Vec))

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
          [(skipped? (le.read-u32 raw at)) unit]
          [else (return (Err (error-at c at "unsupported C13 subsection")))])
        (set! at next)))
    (Ok out)))

;; C compilers emit symbol records and inlinee lines beside the line table.
;; The PDB does not describe them yet; their fixups are consumed unread.
(define (skipped? [kind : i64]) : bool
  (or (= kind 0xf1) (= kind 0xf6)))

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

(define (read-container!
  [c : (& (Container obj))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [t : (& Tables)]
  [files : (&mut files (__tl_dyn-array FileEntry))]
  [out : (&mut Projection)]) : graph.Status
  (let
    [size (- c.end c.start)]
    [fixups (__tl_make-array i32 (/ (+ size 3) 4))]
    [skip (__tl_make-array bool (/ (+ size 3) 4))]
    [edge c.first-edge]
    [at (+ c.start 4)]
    [raw (& c.object.raw)]
    ;; `tables` checked the subsection chain.
    (while (< at c.end)
      (let
        [start (+ at 8)]
        [end (+ start (le.read-u32 raw (+ at 4)))]
        (when
          (skipped? (le.read-u32 raw at))
          (for [word
            (iterator.range (/ (- start c.start) 4) (/ (+ (- end c.start) 3) 4))]
            (set! (array-ref skip word) true)))
        (set! at (+ start (align4 (- end start))))))
    ;; Reuse the checked edge chain, in reverse physical relocation order.
    (while (>= edge 0)
      (let
        [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        (unless
          (array-ref skip (/ e.offset 4))
          (unless
            (= (% e.offset 4) 0)
            (return
              (Err (error-at c (record-byte c edge) "unaligned C13 fixup"))))
          (set! (array-ref fixups (/ e.offset 4)) (cast (+ edge 1) : i32)))
        (set! edge e.next)))
    (set! at (+ c.start 4))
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
        (set! at (+ start (align4 size)))))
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
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [out : (&mut Projection)]) : graph.Status
  (let
    [sections (le.read-u16 (& object.raw) 2)]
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
              (& t)
              (&mut files)
              out)))))
    (Ok)))

(define (project
  [inspect : (& inspect resolve.Inspection)]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]) : ResultProjection
  (let
    ;; Rows, contributions, scanned C13 bytes and copied paths are linear in
    ;; the admitted inputs, which `input.max-bytes` bounds. The PDB's format
    ;; limits are checked when its streams are sized.
    [out (Projection (paths.new) (contributions.new) (lines.new))]
    (for [i (iterator.range 0 inspect.objects.len)]
      (let
        [object : (& inspect resolve.Object)
          (& (array-ref inspect.objects.slots i))]
        (match (project-object! object g p (&mut out))
          [(Ok) unit]
          [(Err why)
            (return (Err (resolve.debug-failure inspect (& object.origin) why)))])))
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