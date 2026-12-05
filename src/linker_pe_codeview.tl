;; Oracle reader for the compiler's ordinary AMD64 COFF C13 line stream.
;; The selected graph and retained COFF bytes come from the same admission.
(import linker_archive_core as ar)
(import linker_pe_input as input)
(import linker_pe_layout as layout)
(import linker_pe_resolve as resolve)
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
  (Err String))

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
            (unless
              (= (% size 8) 0)
              (return (Err (error-at c (+ at 4) "partial C13 checksum entry"))))
            (set! out.checksums start)
            (set! out.checksums-end end)]
          [(= (le.read-u32 raw at) 0xf2)
            (unless
              (>= size 12)
              (return (Err (error-at c (+ at 4) "short C13 line header"))))]
          [else (return (Err (error-at c at "unsupported C13 subsection")))])
        (set! at next)))
    (when
      (< out.strings 0)
      (return (Err (error-at c c.start "missing C13 string table"))))
    (Ok out)))

(define (file-entries! [c : (& (Container obj))] [t : (& Tables)]) : ResultFiles
  (let
    [raw (& c.object.raw)]
    [count (/ (- t.checksums-end t.checksums) 8)]
    [files (__tl_make-array FileEntry count)]
    ;; Entries may repeat a filename. Each string is scanned and later copied
    ;; once, through the first entry that names it, so both stay linear in
    ;; the string table.
    [first (__tl_make-array i64 (- t.strings-end t.strings))]
    (for [i (iterator.range 0 count)]
      (let
        [at (+ t.checksums (* 8 i))]
        [offset (le.read-u32 raw at)]
        [start (+ t.strings offset)]
        [end start]
        (unless
          (= (le.read-u32 raw (+ at 4)) 0)
          (return (Err (error-at c (+ at 4) "expected C13 checksum kind none"))))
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
            (set! (array-ref files i) (FileEntry start (- end start) -1 i))))))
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
            [index (/ checksum 8)]
            [count (le.read-u32 raw (+ block 4))]
            [length (le.read-u32 raw (+ block 8))]
            [rows (+ block 12)]
            [cols (+ rows (* count 8))]
            (unless
              (and (= (% checksum 8) 0) (< index (array-length files)))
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
  [out : (&mut Projection)]) : graph.Status
  (let
    [size (- c.end c.start)]
    [t (try (tables c))]
    [files (try (file-entries! c (& t)))]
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
    (while (< at c.end)
      (let
        [size (le.read-u32 raw (+ at 4))]
        [start (+ at 8)]
        (when
          (= (le.read-u32 raw at) 0xf2)
          (when
            (< t.checksums 0)
            (return (Err (error-at c at "missing C13 checksum table"))))
          (try
            (read-lines!
              c
              g
              p
              start
              (+ start size)
              (&mut fixups)
              (&mut files)
              out)))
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
        [raw (& object.raw)]
        [seen false]
        (for [j (iterator.range 0 (le.read-u16 raw 2))]
          (let
            [id (+ object.first-section j)]
            [sec : (& g graph.LinkSection) (& (array-ref g.sections.slots id))]
            (when
              (= sec.class input.codeview)
              (let
                [h (+ 20 (* 40 j))]
                [start (le.read-u32 raw (+ h 20))]
                [overflow
                  (!= (bit-and (le.read-u32 raw (+ h 36)) 0x01000000) 0)]
                [relocs (le.read-u32 raw (+ h 24))]
                [count
                  (if overflow
                    (le.read-u32 raw relocs)
                    (le.read-u16 raw (+ h 32)))]
                [last-reloc (+ relocs (* 10 (- count 1)))]
                (when
                  seen
                  (return
                    (Err
                      (input.debug-error
                        (& object.origin)
                        (+ j 1)
                        h
                        "duplicate .debug$S"))))
                (set! seen true)
                (try
                  (read-container!
                    (&
                      (Container
                        object
                        (+ j 1)
                        start
                        (+ start sec.size)
                        last-reloc
                        sec.first-edge))
                    g
                    p
                    (&mut out)))))))))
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
      (test.assert-i64-eq (array-length files) 3 "checksum entries")
      (test.assert-i64-eq (array-ref files 0).size 4 "named file")
      (test.assert-i64-eq (array-ref files 1).size 0 "compiler empty name")
      (test.assert-i64-eq (array-ref files 2).size 0 "leading empty name")]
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