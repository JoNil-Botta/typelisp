;; Exercise raw COFF inputs that public source builds cannot express, and
;; independently corrupt verified output while retaining the original claims.
(import linker_pe_static as linker)
(import linker_pe_manifest as mf)
(import linker_pe_exports as ex)
(import linker_pe_export_policy as policy)
(import linker_pe_verify as verify)
(import linker_pe_layout as layout)
(import linker_pe_imports as imp)
(import linker_pe_base_reloc as reloc)
(import linker_pe_resolve as resolve)
(import linker_pe_codeview as cv)
(import linker_pe_codeview_types as cvt)
(import msf_checks)
(import linker_pe_rsds as rsds)
(import pair_files)
(import linker_pe_pair as pe_pair)
(import linker_static_graph as graph)
(import compiler_archive as archives)
(import linker_archive_core as ar)
(import linker_coff_object_reader as cor)
(import linker_coff_object_reader_test_dump as dump)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.process)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.iterator)
(import stdlib.json)

(define (rejected?
  [out : (&mut (__tl_dyn-array u8))]
  [s : (& imp.State)]
  [verified : (& linker.VerifiedImage)]
  [field : i64]
  [value : i64]) : bool
  (let
    [old (le.read-u32 out field)]
    (le.set-u32! out field value)
    (let
      [rejected
        (match (verify.verify
          out
          s
          verified.entry
          (& verified.tls)
          verified.thunk
          (& verified.relocations)
          (& (ex.none)))
          [(Err _) true]
          [(Ok) false])]
      (le.set-u32! out field old)
      rejected)))

(define (mutations [object : (& str)]) : graph.Status
  (let
    [s (imp.new)]
    [verified
      (try
        (linker.resolve-image
          object
          (& (process.args-empty))
          (& (mf.default))
          (&mut s)
          (&mut (resolve.inspection false))))]
    [raw (buf.to-array (buf.from-bytes (buf.as-bytes (& verified.bytes))))]
    [o layout.optional]
    (unless
      (and
        (rejected? (&mut raw) (& s) (& verified) (+ o 68) 0x01400003)
        (rejected? (&mut raw) (& s) (& verified) (+ layout.table 36) 0xe0000020)
        (rejected? (&mut raw) (& s) (& verified) (+ layout.table 24) 1)
        (rejected? (&mut raw) (& s) (& verified) (+ o 52) 1)
        (rejected? (&mut raw) (& s) (& verified) (+ o 16) 0)
        (rejected? (&mut raw) (& s) (& verified) (+ o 112 40) 4096))
      (return (Err "false PE mitigation or header claim accepted")))
    (for [i (iterator.range 0 (le.read-u16 (& raw) (+ layout.pe 6)))]
      (let
        [at (+ layout.table (* i 40))]
        [file (le.read-u32 (& raw) (+ at 20))]
        (cond
          [(verify.text? (& raw) at ".pdata")
            (unless
              (rejected? (&mut raw) (& s) (& verified) file 0)
              (return (Err "bad runtime function accepted")))]
          [(verify.text? (& raw) at ".xdata")
            (unless
              (rejected? (&mut raw) (& s) (& verified) file 0xff)
              (return (Err "bad unwind record accepted")))]
          [(verify.text? (& raw) at ".idata")
            (unless
              (rejected? (&mut raw) (& s) (& verified) file 0)
              (return (Err "bad import descriptor accepted")))]
          [(verify.text? (& raw) at ".rsrc")
            (let
              [entry (+ file 72)]
              (unless
                (rejected? (&mut raw) (& s) (& verified) (+ file 20) 0)
                (return (Err "bad resource tree accepted")))
              (unless
                (rejected? (&mut raw) (& s) (& verified) entry 0)
                (return (Err "resource payload outside .rsrc accepted")))
              (unless
                (rejected? (&mut raw) (& s) (& verified) (+ entry 4) 0x100000)
                (return (Err "resource payload past .rsrc accepted"))))]
          [(and (verify.text? (& raw) at ".rdata") (> verified.tls.address 0))
            (let
              [dir
                (+
                  file
                  (- verified.tls.address (le.read-u32 (& raw) (+ at 12))))]
              (unless
                (rejected? (&mut raw) (& s) (& verified) (+ dir 16) 0)
                (return (Err "bad TLS index accepted"))))]
          [else unit])))
    (Ok)))

(define (reject-index-tail [raw : (& str)]) : graph.Status
  (match (resolve.index! (&mut (resolve.new)) "padding.lib" raw)
    [(Err e)
      (if (and
        (string.is-string-prefix-at (& e) "padding.lib member 1 at byte " 0)
        (string.contains (& e) "invalid archive index padding"))
        (Ok)
        (Err e))]
    [(Ok) (Err "invalid COFF archive index padding accepted")]))

(define (check-member-order
  [path : (& str)]
  [raw : (& str)]
  [index-start : i64]) : graph.Status
  (let
    [bytes (buf.to-array (buf.from-string (string.copy raw)))]
    [first (+ index-start 4)]
    [second (+ first 4)]
    [count-at (+ second 4)]
    [count (le.read-u32 (& bytes) count-at)]
    [first-offset (le.read-u32 (& bytes) first)]
    (unless
      (= (le.read-u32 (& bytes) index-start) 2)
      (return (Err "LLVM COFF fixture needs two ordinary members")))
    ;; Preserve the symbol map while permuting the linker member's offset table,
    ;; as Microsoft's SDK import libraries do.
    (le.set-u32! (&mut bytes) first (le.read-u32 (& bytes) second))
    (le.set-u32! (&mut bytes) second first-offset)
    (for [i (iterator.range 0 count)]
      (let
        [at (+ (+ count-at 4) (* 2 i))]
        [ordinal (le.read-u16 (& bytes) at)]
        (le.set-u16! (&mut bytes) at (- 3 ordinal))))
    (resolve.index!
      (&mut (resolve.new))
      path
      (& (buf.to-string (buf.from-array bytes))))))

(define (archive-padding [path : (& str)]) : graph.Status
  (let
    [raw (buf.to-string (io.read-file (string.copy path)))]
    [limits (archives.default-limits)]
    [profile (archives.profile true)]
    (match (ar.scan (& raw) (ar.ArchiveIdentity 0 0) (& profile) limits)
      [(ScanFailed _) (Err "LLVM COFF archive fixture failed to scan")]
      [(Scanned directory)
        (unless
          (>= (array-length directory.members) 2)
          (return (Err "LLVM COFF fixture needs two linker members")))
        (let
          [second (& (array-ref directory.members 1))]
          [size-at (+ second.id.header-offset 48)]
          [pad (- (+ second.payload-offset second.payload-size) 1)]
          (unless
            (and
              (= (% second.payload-size 2) 0)
              (>= second.payload-size 13)
              (string.is-string-prefix-at (& raw) "unused_slot" (- pad 12))
              (= (string.string-ref (& raw) (- pad 1)) '\0')
              (= (string.string-ref (& raw) pad) '\0'))
            (return
              (Err "LLVM COFF fixture needs a padded second linker member")))
          (let
            [size (string.int->string (- second.payload-size 1))]
            [size-spaces
              (string.substring
                "          "
                0
                (- 10 (string.string-length (& size))))]
            [suffix
              (string.substring
                (& raw)
                (+ pad 1)
                (- (string.string-length (& raw)) (+ pad 1)))]
            [canonical
              (str_cat.str-cat
                (string.substring (& raw) 0 size-at)
                size
                size-spaces
                (string.substring (& raw) (+ size-at 10) (- pad (+ size-at 10)))
                "\n"
                (string.copy (& suffix)))]
            [nonzero
              (str_cat.str-cat (string.substring (& raw) 0 pad) "X" suffix)]
            ;; An empty second index uses eight bytes, so it needs no NUL padding.
            [empty
              (str_cat.str-cat
                "!<arch>\n/                                               4         `\n"
                (buf.to-string (buf.from-array (__tl_make-array u8 4))))]
            (try (resolve.index! (&mut (resolve.new)) path (& canonical)))
            (try (check-member-order path (& raw) second.payload-offset))
            (try (reject-index-tail (& nonzero)))
            (try
              (reject-index-tail
                (&
                  (str_cat.str-cat
                    (string.copy (& empty))
                    "/                                               9         `\n"
                    (buf.to-string (buf.from-array (__tl_make-array u8 9)))
                    "\n"))))
            (reject-index-tail
              (&
                (str_cat.str-cat
                  empty
                  "/                                               10        `\n"
                  (buf.to-string (buf.from-array (__tl_make-array u8 10))))))))])))

(define (write-image [image : (& linker.VerifiedImage)] [path : (& str)]) : graph.Status
  (match (io.try-write-file path (buf.as-bytes (& image.bytes)))
    [(ErrIoUnit e) (Err (io.error-message e))]
    [(OkIoUnit) (Ok)]))

(define (dump-lines [out : (& out cv.Projection)] [g : (& g graph.Graph)]) : unit
  (for [i (iterator.range 0 out.files.len)]
    (io.print
      "file\t{}\t{}\n"
      i
      (json.escape-string (& (array-ref out.files.slots i)))))
  (for [i (iterator.range 0 out.contributions.len)]
    (let
      [c : (& out cv.Contribution) (& (array-ref out.contributions.slots i))]
      [m : (& out ar.ArchiveMemberId) (& c.origin.member)]
      (io.print
        "contribution\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\n"
        i
        (cast m.archive.input : i64)
        m.ordinal
        m.header-offset
        c.debug-section
        c.object-byte
        c.symbol-slot
        c.owner-section
        c.owner-offset
        c.section-number
        c.section-offset
        c.size
        (json.escape-string (& (array-ref g.symbols.slots c.symbol).name)))
      (for [j (iterator.range c.first-line (+ c.first-line c.line-count))]
        (let
          [row : (& out cv.Line) (& (array-ref out.lines.slots j))]
          (io.print
            "line\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\n"
            i
            row.file
            row.checksum-offset
            row.start
            row.end
            row.line-start
            row.line-end
            (if row.statement
              1
              0)
            (if row.columns
              1
              0)
            row.column-start
            row.column-end))))))

(define (codeview-lines [make-pdb : bool] [pair : bool]) : graph.Status
  (let
    [first-lib : i64
      (if make-pdb
        5
        4)]
    [inspect (resolve.inspection true)]
    [state (imp.new)]
    [libs (process.args-empty)]
    [i (- (io.arg-count) 1)]
    (when
      (< (io.arg-count) first-lib)
      (return
        (Err
          "usage: --codeview-lines OBJECT IMAGE [ARCHIVE ...] or --pdb OBJECT IMAGE PDB [ARCHIVE ...] or --rsds OBJECT NEW_DIRECTORY PDB_BASENAME [ARCHIVE ...]")))
    (while (>= i first-lib)
      (set! libs (process.args-cons (string.copy (io.arg i)) libs))
      (-= i 1))
    (let
      [g
        (try
          (linker.resolve-graph
            (io.arg 2)
            (& libs)
            (& (mf.default))
            (&mut state)
            (&mut inspect)))]
      [request : linker.DebugDirectory
        (if pair
          (linker.DebugDirectory.CodeView
            (try (rsds.reserve! (&mut g) (io.arg 4))))
          linker.DebugDirectory.NoDirectory)]
      [image (try (linker.image! (&mut g) (& state) true (reloc.Fixed)))]
      (unless
        make-pdb
        (match (& image.selection)
          [(Selected selected)
            (let
              [types
                (match (cvt.merge (& inspect) (& (deref selected).graph))
                  [(Ok types) types]
                  [(Err failure) (return (Err failure.message))])]
              [out
                (match (cv.project
                  (& inspect)
                  (& (deref selected).graph)
                  (& (deref selected).plan)
                  (& types))
                  [(Ok out) out]
                  [(Err failure) (return (Err failure.message))])]
              (try (write-image (& image) (io.arg 3)))
              (dump-lines (& out) (& (deref selected).graph))
              (return (Ok)))]
          [(Omitted) (return (Err "missing PE oracle selection"))]))
      (let
        [info
          (match (linker.debug-info! (&mut image) (& inspect) (& request))
            [(Ok info) info]
            [(Err failure) (return (Err failure.message))])]
        (match (& request)
          [(NoDirectory)
            (match (io.try-write-file (io.arg 4) (buf.as-bytes (& info.pdb)))
              [(ErrIoUnit e) (return (Err (io.error-message e)))]
              [(OkIoUnit) unit])
            (try (write-image (& image) (io.arg 3)))]
          [(CodeView record)
            (try
              (pair_files.publish
                (io.arg 3)
                (& record.basename)
                (& image.bytes)
                (& info.pdb)))])
        (match (& image.selection)
          [(Selected selected)
            (dump-lines (& info.lines) (& (deref selected).graph))
            (Ok)]
          [(Omitted) (Err "missing PE oracle selection")])))))

;; The reader's stable record projection for one object, compared with
;; llvm-readobj by scripts/verify-coff-object-dump.sh.
(define (coff-dump [path : (& str)]) : graph.Status
  (match (io.try-read-file path)
    [(ErrIoBytes error) (Err (io.error-message error))]
    [(OkIoBytes contents)
      (let
        [data (buf.to-array contents)]
        [text (dump.outcome (& (cor.read (& data) (& (cor.default-limits)))))]
        (io.stdout-write (buf.str-as-bytes (& text)))
        (Ok))]))

;; Link OBJECT into IMAGE with the archives and `.res` files after them, from
;; argument `first` on.
(define (link-main [first : i64] [manifest : mf.Request]) : graph.Status
  (let
    [libs (process.args-empty)]
    [i (- (io.arg-count) 1)]
    (while (>= i (+ first 2))
      (set! libs (process.args-cons (string.copy (io.arg i)) libs))
      (-= i 1))
    (match (linker.link
      (io.arg first)
      (& libs)
      (& manifest)
      0
      false
      (& (fs.basename (io.arg (+ first 1))))).result
      [(Failed e) (graph.Status.Err e.message)]
      [(NeedsHost e) (graph.Status.Err e)]
      [(Linked image) (write-image (& image) (io.arg (+ first 1)))])))

(define (main) : i64
  (match (cond
    [(string.eq (io.arg 1) "--mutations") (mutations (io.arg 2))]
    [(string.eq (io.arg 1) "--archive-padding") (archive-padding (io.arg 2))]
    [(string.eq (io.arg 1) "--coff-dump") (coff-dump (io.arg 2))]
    [(string.eq (io.arg 1) "--codeview-lines") (codeview-lines false false)]
    [(string.eq (io.arg 1) "--rsds") (codeview-lines true true)]
    [(string.eq (io.arg 1) "--check-pair")
      (if (= (io.arg-count) 4)
        (pe_pair.check (io.arg 2) (io.arg 3))
        (graph.Status.Err "expected image and PDB paths"))]
    [(string.eq (io.arg 1) "--pdb") (codeview-lines true false)]
    [(string.eq (io.arg 1) "--msf-checks") (msf_checks.run)]
    ;; A dynamic-base executable, so the Windows loader rebases its image, or
    ;; a DLL exporting what its inputs' directives name.
    [(or (string.eq (io.arg 1) "--dynamic") (string.eq (io.arg 1) "--dll"))
      (let
        [libs (process.args-empty)]
        (when
          (> (io.arg-count) 4)
          (set! libs (process.args-cons (string.copy (io.arg 4)) libs)))
        (match (linker.link-with-exports
          (io.arg 2)
          (& libs)
          (& (mf.default))
          0
          false
          (reloc.Dynamic)
          (policy.sources (fs.basename (io.arg 3)))
          (string.eq (io.arg 1) "--dll")
          (&mut (ex.empty))).result
          [(Failed e) (graph.Status.Err e.message)]
          [(NeedsHost e) (graph.Status.Err e)]
          [(Linked image) (write-image (& image) (io.arg 3))]))]
    [(string.eq (io.arg 1) "--no-manifest") (link-main 2 (mf.none))]
    ;; A supplied manifest file, then the ordinary operands.
    [(string.eq (io.arg 1) "--manifest")
      (match (io.try-read-file (io.arg 2))
        [(ErrIoBytes error) (graph.Status.Err (io.error-message error))]
        [(OkIoBytes contents)
          (link-main 3 (mf.supplied (buf.to-string contents) (io.arg 2)))])]
    [else (link-main 1 (mf.default))])
    [(Ok) 0]
    [(Err e)
      (io.stderr-write-line (buf.str-as-bytes (& e)))
      1]))