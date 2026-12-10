;; Test-only projections of linker_pe_exports: the canonical table dump
;; shared by the policy tests, and an independent reader of a PE image's
;; export directory rendered as `llvm-readobj --coff-exports` prints it, for
;; the in-process comparison with checked-in LLVM views.
(import linker_pe_export_policy as policy)
(import linker_pe_exports as ex)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)

(define (target-text [t : (& ex.ExportTarget)]) : String
  (match t
    [(Local name) (cat.str-cat "local `" (string.copy name) "`")]
    [(Forward dll name ordinal)
      (cat.str-cat "forward `" (ex.forward-text dll name ordinal) "`")]))

;: One canonical line per export, origins optional: the fingerprint shared by
;: the directory, import-library, header and cache consumers.
(define (dump [table : (& t ex.ExportTable)] [origins? : bool]) : String
  (let
    [out (cat.str-cat "dll " (string.copy (& table.dll)) "\n")]
    (for [e (& table.exports)]
      (set!
        out
        (cat.str-cat
          out
          "@"
          (string.int->string e.row.ordinal)
          " "
          (string.copy (& e.row.public-name))
          (if (= (string.string-length (& e.row.emitted-name)) 0)
            " NONAME"
            "")
          (if e.row.private
            " PRIVATE"
            "")
          " "
          (ex.kind-text
            (if (= e.row.kind ex.unset)
              e.kind-constraint
              e.row.kind))
          " "
          (target-text (& e.target))
          "\n"))
      (when
        origins?
        (for [o (& e.origins)]
          (set! out (cat.str-cat out "  from " (ex.origin-text o) "\n")))))
    out))

(defstruct Section
  (rva i64)
  (size i64)
  (file i64)
  (raw i64)
  (flags i64))

(import (vector.vector Section core) as section_vec)

(defstruct Slot
  (rva i64)
  (forward String)
  (name String))

(import (vector.vector Slot core) as slot_vec)

;: The export directory as read back from an image.
(defstruct ExportView
  (present bool)
  (dll String)
  (base i64)
  (slots slot_vec.Vec)
  (sections section_vec.Vec))

(defenum ResultView
  (:must-use)
  (Ok ExportView)
  (Err String))

(define (u32-at [out : (& o (__tl_dyn-array u8))] [at : i64]) : i64
  (le.read-u32 out at))

(define (section-of
  [sections : (& s section_vec.Vec)]
  [rva : i64]
  [width : i64]) : i64
  (for [i (iterator.range 0 sections.len)]
    (let
      [s : (& s Section) (& (array-ref sections.slots i))]
      (when (and (>= rva s.rva) (<= (+ rva width) (+ s.rva s.size))) (return i))))
  -1)

;; The file offset of `[rva, rva + width)` inside raw section data, or -1.
(define (file-of [sections : (& s section_vec.Vec)] [rva : i64] [width : i64]) : i64
  (let
    [i (section-of sections rva width)]
    (if (< i 0)
      -1
      (let
        [s : (& s Section) (& (array-ref sections.slots i))]
        (if (<= (+ (- rva s.rva) width) s.raw)
          (+ s.file (- rva s.rva))
          -1)))))

(defenum ResultText
  (Ok String)
  (Err String))

;; A NUL-terminated string starting at `rva` that ends before `limit`.
(define (text-at
  [out : (& o (__tl_dyn-array u8))]
  [sections : (& s section_vec.Vec)]
  [rva : i64]
  [limit : i64]) : ResultText
  (let
    [at (file-of sections rva 1)]
    [n : i64 0]
    (when (< at 0) (return (Err "string outside the image")))
    (while (and
      (< (+ rva n) limit)
      (< (+ at n) (array-length out))
      (!= (array-ref out (+ at n)) (cast 0 : u8)))
      (+= n 1))
    (when
      (or (>= (+ rva n) limit) (>= (+ at n) (array-length out)))
      (return (Err "unterminated string")))
    (let
      [chars (__tl_make-array u8 n)]
      (for [i (iterator.range 0 n)]
        (set! (array-ref chars i) (array-ref out (+ at i))))
      (Ok (buf.to-string (buf.from-array chars))))))

(define (max-of [a : i64] [b : i64]) : i64
  (if (> a b)
    a
    b))

(define (within? [from : i64] [limit : i64] [at : i64] [width : i64]) : bool
  (and (>= at from) (<= (+ at width) limit)))

(define (overlaps? [a : i64] [a-size : i64] [b : i64] [b-size : i64]) : bool
  (and (> a-size 0) (> b-size 0) (< a (+ b b-size)) (< b (+ a a-size))))

;: Reparse data directory 0 of a PE32+ image without the linker's layout:
;: header fields, table and string spans, the sorted name table, unbiased
;: ordinals and forwarder containment.
(define (read-view [out : (& o (__tl_dyn-array u8))]) : ResultView
  (let
    [size (array-length out)]
    [sections (section_vec.new)]
    (when (< size 64) (return (Err "truncated DOS header")))
    (let
      [pe (u32-at out 60)]
      (when (> (+ pe 24) size) (return (Err "truncated PE header")))
      (unless (= (u32-at out pe) 0x4550) (return (Err "missing PE signature")))
      (let
        [count (le.read-u16 out (+ pe 6))]
        [optional-size (le.read-u16 out (+ pe 20))]
        [optional (+ pe 24)]
        [table (+ optional optional-size)]
        (when
          (or (< optional-size 120) (> (+ table (* 40 count)) size))
          (return (Err "truncated optional header or section table")))
        (unless
          (= (le.read-u16 out optional) 0x20b)
          (return (Err "not a PE32+ image")))
        (when
          (< (u32-at out (+ optional 108)) 1)
          (return (Err "no export data directory slot")))
        (for [i (iterator.range 0 count)]
          (let
            [at (+ table (* 40 i))]
            [file (u32-at out (+ at 20))]
            [raw (u32-at out (+ at 16))]
            (when
              (> (+ file raw) size)
              (return (Err "section raw data outside the file")))
            (section_vec.push-ref!
              (&mut sections)
              (Section
                (u32-at out (+ at 12))
                (u32-at out (+ at 8))
                file
                raw
                (u32-at out (+ at 36))))))
        (let
          [dir (u32-at out (+ optional 112))]
          [dir-size (u32-at out (+ optional 116))]
          [empty (ExportView false "" 0 (slot_vec.new) sections)]
          (when (and (= dir 0) (= dir-size 0)) (return (Ok empty)))
          (when
            (< dir-size 40)
            (return (Err "export directory smaller than its header")))
          (let
            [owner (section-of (& empty.sections) dir dir-size)]
            [header (file-of (& empty.sections) dir dir-size)]
            [limit (+ dir dir-size)]
            (when
              (< header 0)
              (return (Err "export directory outside initialized section data")))
            (let
              [flags (array-ref empty.sections.slots owner).flags]
              (unless
                (= (bit-and flags 0xe0000040) 0x40000040)
                (return
                  (Err
                    "export directory section is not read-only initialized data"))))
            (unless
              (and
                (= (u32-at out header) 0)
                (= (u32-at out (+ header 4)) 0)
                (= (u32-at out (+ header 8)) 0))
              (return
                (Err
                  "export directory reserved, timestamp or version field is nonzero")))
            (let
              [base (u32-at out (+ header 16))]
              [slots (u32-at out (+ header 20))]
              [names (u32-at out (+ header 24))]
              [eat (u32-at out (+ header 28))]
              [npt (u32-at out (+ header 32))]
              [ords (u32-at out (+ header 36))]
              [view
                (ExportView
                  true
                  (match (text-at
                    out
                    (& empty.sections)
                    (u32-at out (+ header 12))
                    limit)
                    [(Ok name) name]
                    [(Err why) (return (Err (cat.str-cat "DLL name: " why)))])
                  base
                  (slot_vec.new)
                  (section_vec.new))]
              (when
                (or (< base 1) (> slots 65535) (> slots (- 65536 base)))
                (return
                  (Err "ordinal base and address table count leave 1..65535")))
              (when
                (> names slots)
                (return (Err "more names than address table entries")))
              (let
                [tables (+ dir 40)]
                (unless
                  (within? tables limit eat (* 4 slots))
                  (return (Err "address table outside the export directory")))
                (when
                  (> names 0)
                  (unless
                    (and
                      (within? tables limit npt (* 4 names))
                      (within? tables limit ords (* 2 names))
                      (not (overlaps? npt (* 4 names) ords (* 2 names)))
                      (not (overlaps? npt (* 4 names) eat (* 4 slots)))
                      (not (overlaps? ords (* 2 names) eat (* 4 slots))))
                    (return
                      (Err
                        "name tables outside the export directory or overlapping"))))
                (when
                  (and (= names 0) (or (!= npt 0) (!= ords 0)))
                  (return (Err "name table RVA without names")))
                (let
                  [tables-end
                    (max-of
                      (+ eat (* 4 slots))
                      (if (> names 0)
                        (max-of (+ npt (* 4 names)) (+ ords (* 2 names)))
                        0))]
                  [eat-file (file-of (& empty.sections) eat (* 4 slots))]
                  (for [i (iterator.range 0 slots)]
                    (let
                      [rva (u32-at out (+ eat-file (* 4 i)))]
                      [forward ""]
                      (when
                        (and (>= rva dir) (< rva limit))
                        (when
                          (< rva tables-end)
                          (return
                            (Err "forwarder string overlaps the export tables")))
                        (match (text-at out (& empty.sections) rva limit)
                          [(Ok text)
                            (match (policy.forwarder (& text))
                              [(Ok _) unit]
                              [(Err why)
                                (return
                                  (Err
                                    (cat.str-cat "forwarder `" text "`: " why)))])
                            (set! forward text)]
                          [(Err why)
                            (return (Err (cat.str-cat "forwarder: " why)))]))
                      (when
                        (and (> rva 0) (= (string.string-length (& forward)) 0))
                        (when
                          (< (section-of (& empty.sections) rva 1) 0)
                          (return (Err "export address outside every section"))))
                      (slot_vec.push-ref!
                        (&mut view.slots)
                        (Slot rva forward ""))))
                  (when
                    (> names 0)
                    (let
                      [npt-file (file-of (& empty.sections) npt (* 4 names))]
                      [ord-file (file-of (& empty.sections) ords (* 2 names))]
                      [prior ""]
                      (for [k (iterator.range 0 names)]
                        (let
                          [name-rva (u32-at out (+ npt-file (* 4 k)))]
                          [index (le.read-u16 out (+ ord-file (* 2 k)))]
                          (when
                            (< name-rva tables-end)
                            (return
                              (Err "export name overlaps the export tables")))
                          (let
                            [name
                              (match (text-at
                                out
                                (& empty.sections)
                                name-rva
                                limit)
                                [(Ok text) text]
                                [(Err why)
                                  (return
                                    (Err (cat.str-cat "export name: " why)))])]
                            (when
                              (and
                                (> k 0)
                                (not
                                  (sort.string-less-borrowed?
                                    (& prior)
                                    (& name))))
                              (return
                                (Err
                                  "export names are not in strictly ascending byte order")))
                            (when
                              (>= index slots)
                              (return
                                (Err "name ordinal outside the address table")))
                            (when
                              (= (array-ref view.slots.slots index).rva 0)
                              (return
                                (Err "a name points at an empty address slot")))
                            (when
                              (>
                                (string.string-length
                                  (& (array-ref view.slots.slots index).name))
                                0)
                              (return (Err "two names share one ordinal")))
                            (set!
                              (array-ref view.slots.slots index).name
                              (string.copy (& name)))
                            (set! prior name)))))))
                (set! view.sections empty.sections)
                (Ok view)))))))))

;: Verify an image's export directory against what the link intended: every
;: export at its ordinal with its name, forwarder text or exact local RVA in a
;: section of the right kind, and nothing else.
(define (hex [value : i64]) : String
  (let
    [digits "0123456789ABCDEF"]
    [out ""]
    [v value]
    (when (= v 0) (return "0x0"))
    (while (> v 0)
      (set! out (cat.str-cat (string.substring (& digits) (% v 16) 1) out))
      (set! v (/ v 16)))
    (cat.str-cat "0x" out)))

;: The `llvm-readobj --coff-exports` view of an AMD64 image, without its
;: `File:` line: the in-process oracle comparison for checked-in goldens.
(define (readobj-dump [view : (& view ExportView)]) : String
  (let
    [out "Format: COFF-x86-64\nArch: x86_64\nAddressSize: 64bit\n"]
    (for [i (iterator.range 0 view.slots.len)]
      (let
        [s : (& view Slot) (& (array-ref view.slots.slots i))]
        (set!
          out
          (cat.str-cat
            out
            "Export {\n  Ordinal: "
            (string.int->string (+ view.base i))
            "\n  Name: "
            (string.copy (& s.name))
            "\n"
            (if (> (string.string-length (& s.forward)) 0)
              (cat.str-cat "  ForwardedTo: " (string.copy (& s.forward)) "\n")
              (cat.str-cat "  RVA: " (hex s.rva) "\n"))
            "}\n"))))
    out))