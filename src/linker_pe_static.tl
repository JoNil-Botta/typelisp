;; The driver owns staging, cache generation, replacement and rollback.
(import compiler_runtime_bindings as runtime)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_pe_input as input)
(import linker_pe_resolve as resolve)
(import linker_ar_dialect_reader as ar)
(import linker_pe_imports as imp)
(import linker_pe_exports as ex)
(import linker_pe_export_policy as policy)
(import linker_pe_layout as layout)
(import linker_pe_base_reloc as reloc)
(import linker_pe_icf as icf)
(import linker_pe_unwind as unwind)
(import linker_pe_verify as verify)
(import linker_pe_resources as resources)
(import linker_pe_manifest as mf)
(import linker_pe_codeview as cv)
(import linker_pe_pdb as pdb)
(import linker_pe_codeview_types as cvt)
(import linker_pdb_msf as msf)
(import linker_pe_rsds as rsds)
(import linker_explain as explain)
(import linker_explain_render as explain_render)
(import stdlib.str_cat_runtime as cat)
(import stdlib.process)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.byte_buf as buf)
(import stdlib.byte_buf_core as bytes)
(import stdlib.byte_le as le)
(import stdlib.string)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.vector)
(import linker_coff_directive_reader as drectve)
(import (vector.vector drectve.CoffDirectiveRecord core) as records)
(cfg test (import stdlib.test))
(cfg test (import linker_archive_core as archive))
(cfg test (import (vector.vector cv.Contribution core) as contributions))
(cfg test (import (vector.vector cv.Module core) as compilands))

;; `end-owner` is the `.tls` contribution holding a consumed directory's
;; EndAddressOfRawData target, or -1.
(defstruct Tls
  (directory i64)
  (index i64)
  (skip-sentinel bool)
  (synthesize bool)
  (end-owner i64))

(defenum ResultTls
  (Ok Tls)
  (Err String))

(defstruct SelectedLayout
  (graph graph.Graph)
  (plan layout.Plan))

(defenum Selection
  (Omitted)
  (Selected (Box SelectedLayout)))

(defstruct VerifiedImage
  (bytes buf.ByteBuf)
  (entry i64)
  (tls layout.TlsClaim)
  (thunk i64)
  (relocations reloc.Table)
  (selection Selection)
  ;; The claimed data directories; a later writer claims its slot here.
  (directories layout.Directories))

(defenum ResultImage
  (Ok VerifiedImage)
  (Err String))

;; The section a symbol's winner is defined in, or -1.
(define (section-of [g : (& g graph.Graph)] [symbol : i64]) : i64
  (let
    [id (graph.winner g symbol)]
    (if (< id 0)
      -1
      (array-ref g.symbols.slots id).section)))

(define (class-of [g : (& g graph.Graph)] [section : i64]) : i64
  (if (and (>= section 0) (graph.live? g section))
    (array-ref g.sections.slots section).class
    -1))

;; Each 8-byte row of a live non-sentinel `.CRT$XL*` contribution is one
;; callback the loader calls in array order: exactly one ADDR64 with no
;; addend to a function in live code. Equal targets stay separate rows.
(define (callback-rows! [g : (& g graph.Graph)] [section : i64]) : graph.Status
  (let
    [s : (& g graph.LinkSection) (& (array-ref g.sections.slots section))]
    [seen (__tl_make-array bool (/ s.size 8))]
    [edge s.first-edge]
    (while (>= edge 0)
      (let
        [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        (unless
          (and
            (= e.kind 1)
            (= (% e.offset 8) 0)
            (>= e.offset 0)
            (< e.offset s.size)
            (not (array-ref seen (/ e.offset 8))))
          (return (tls-row-failure s e.offset "is not one ADDR64 relocation")))
        (unless
          (= (class-of g (section-of g e.symbol)) input.code)
          (return
            (tls-row-failure
              s
              e.offset
              "does not target a function in live code")))
        (set! (array-ref seen (/ e.offset 8)) true)
        (set! edge e.next)))
    (for [row (iterator.range 0 (/ s.size 8))]
      (unless
        (array-ref seen row)
        (return (tls-row-failure s (* 8 row) "has no callback relocation")))
      (unless
        (= (le.read-u64 (& s.bytes) (* 8 row)) 0)
        (return (tls-row-failure s (* 8 row) "has a nonzero addend"))))
    (Ok)))

(define (tls-row-failure
  [s : (& graph.LinkSection)]
  [offset : i64]
  [why : (& str)]) : graph.Status
  (Err
    (format.format
      "TLS callback row {}+{:#x} {}"
      (string.copy (& s.name))
      offset
      (string.copy why))))

(define (tls-directory-failure [field : (& str)]) : ResultTls
  (Err
    (format.format "invalid TLS directory _tls_used: {}" (string.copy field))))

;; A consumed `_tls_used` follows the MSVC tlssup convention: one 40-byte
;; PE32+ record in live read-only data whose StartAddressOfRawData and
;; EndAddressOfRawData relocate into `.tls`, AddressOfIndex into
;; `_tls_index`, and AddressOfCallBacks into the callback array or is null.
;; SizeOfZeroFill is 0 and Characteristics has no bits outside the alignment
;; nibble, which the layout fills in.
(define (input-directory!
  [g : (& g graph.Graph)]
  [dir : i64]
  [idx : i64]
  [start? : bool]) : ResultTls
  (let
    [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots dir))]
    [targets : (Array i64 4) (array -1 -1 -1 -1)]
    (unless
      (= (class-of g sym.section) input.rodata)
      (return (tls-directory-failure "not in live read-only data")))
    (let
      [s : (& g graph.LinkSection) (& (array-ref g.sections.slots sym.section))]
      [at sym.value]
      [edge s.first-edge]
      (unless
        (and (>= at 0) (<= (+ at 40) (array-length s.bytes)))
        (return (tls-directory-failure "not a 40-byte record")))
      (while (>= edge 0)
        (let
          [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
          [field (/ (- e.offset at) 8)]
          (when
            (and (>= e.offset at) (< e.offset (+ at 40)))
            (unless
              (and
                (= e.kind 1)
                (= (% (- e.offset at) 8) 0)
                (< field 4)
                (< (array-ref targets field) 0))
              (return
                (tls-directory-failure "relocation is not one ADDR64 per field")))
            (set! (array-ref targets field) e.symbol))
          (set! edge e.next)))
      (unless
        (and
          (>= (array-ref targets 0) 0)
          (>= (array-ref targets 1) 0)
          (= (class-of g (section-of g (array-ref targets 0))) input.tls)
          (= (class-of g (section-of g (array-ref targets 1))) input.tls))
        (return
          (tls-directory-failure "raw data bounds do not relocate into .tls")))
      (unless
        (and
          (>= (array-ref targets 2) 0)
          (= (graph.winner g (array-ref targets 2)) idx))
        (return (tls-directory-failure "AddressOfIndex is not _tls_index")))
      (unless
        (if (< (array-ref targets 3) 0)
          (= (le.read-u64 (& s.bytes) (+ at 24)) 0)
          (= (class-of g (section-of g (array-ref targets 3))) input.callbacks))
        (return
          (tls-directory-failure "AddressOfCallBacks is not the callback array")))
      (unless
        (= (le.read-u32 (& s.bytes) (+ at 32)) 0)
        (return (tls-directory-failure "nonzero SizeOfZeroFill")))
      (unless
        (= (bit-and (le.read-u32 (& s.bytes) (+ at 36)) 0xff0fffff) 0)
        (return (tls-directory-failure "reserved Characteristics bits")))
      (Ok (Tls dir idx start? false (section-of g (array-ref targets 1)))))))

(define (prepare-tls! [g : (&mut g graph.Graph)]) : ResultTls
  (let
    [template? false]
    [has-callbacks? false]
    [start? false]
    [end? false]
    [dir (graph.global g "_tls_used")]
    [idx (graph.global g "_tls_index")]
    (for [i (iterator.range 1 g.sections.len)]
      (let
        [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (graph.section-live? g s)
          (when (and (= s.class input.tls) (> s.size 0)) (set! template? true))
          (when
            (= s.class input.callbacks)
            (unless
              (= (% s.size 8) 0)
              (return (Err "partial TLS callback pointer")))
            (set! has-callbacks? true)
            (unless
              (or
                (string.eq (& s.name) ".CRT$XLA")
                (string.eq (& s.name) ".CRT$XLZ"))
              (try (callback-rows! g i)))
            (when
              (string.eq (& s.name) ".CRT$XLA")
              (when
                (or
                  start?
                  (!= s.size 8)
                  (!= (le.read-u64 (& s.bytes) 0) 0)
                  (>= s.first-edge 0))
                (return (Err "invalid TLS callback start sentinel")))
              (set! start? true))
            (when
              (string.eq (& s.name) ".CRT$XLZ")
              (when
                (or
                  end?
                  (!= s.size 8)
                  (!= (le.read-u64 (& s.bytes) 0) 0)
                  (>= s.first-edge 0))
                (return (Err "invalid TLS callback end sentinel")))
              (set! end? true))))))
    (unless
      template?
      (when
        (or has-callbacks? (>= dir 0) (>= idx 0))
        (return (Err "TLS metadata without template")))
      (return (Ok (Tls -1 -1 false false -1))))
    (when
      (and has-callbacks? (not end?))
      (imp.section! g ".CRT$XLZ" input.callbacks 8 8 (gc.TlsCallback)))
    (when
      (< idx 0)
      (let
        [section g.sections.len]
        (imp.section! g ".data" input.data 4 4 (gc.Tls))
        (set! idx g.symbols.len)
        (try (imp.symbol! g "_tls_index" section 0 true))))
    (if (>= dir 0)
      (input-directory! g dir idx start?)
      (let
        [section g.sections.len]
        [symbol g.symbols.len]
        (imp.section! g ".rdata" input.rodata 8 40 (gc.Tls))
        (try (imp.symbol! g "_tls_used" section 0 true))
        (Ok (Tls symbol idx start? true -1))))))

;; A consumed directory's relocated EndAddressOfRawData, as an RVA. Only the
;; end marker's contribution may reach past it, so no template byte is lost.
(defenum ResultEnd
  (Ok i64)
  (Err String))

(define (template-end
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [tls : (& Tls)]) : ResultEnd
  (let
    [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots tls.directory))]
    [r : (& p layout.Span) (& (array-ref p.sections input.tls))]
    [end
      (-
        (le.read-u64
          (& (array-ref g.sections.slots sym.section).bytes)
          (+ sym.value 8))
        layout.base-va)]
    (unless
      (and (> end r.rva) (<= end (+ r.rva r.size)))
      (return
        (Err
          "invalid TLS directory _tls_used: EndAddressOfRawData outside .tls")))
    (for [i (iterator.range 1 g.sections.len)]
      (let
        [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (and
            (graph.section-live? g s)
            (= s.class input.tls)
            (!= i tls.end-owner)
            (> s.size 0)
            (> (+ r.rva s.offset s.size) end))
          (return
            (Err
              (format.format
                "TLS template contribution {} ends past EndAddressOfRawData"
                (string.copy (& s.name))))))))
    (Ok end)))

;; `rebase` is the output profile's typed rebasing decision. The EXE profile
;; stays fixed-base until #7037 selects dynamic base for it.
(define (image!
  [g : (&mut g graph.Graph)]
  [s : (& imp.State)]
  [inspect? : bool]
  [rebase : reloc.Rebase]) : ResultImage
  (let
    [exports (ex.empty)]
    (image-with-exports! g s inspect? rebase (&mut exports) false)))

;; `exports` fills data directory 0, of a DLL or, as lld-link writes it, of an
;; executable whose inputs export symbols.
(define (image-with-exports!
  [g : (&mut g graph.Graph)]
  [s : (& imp.State)]
  [inspect? : bool]
  [rebase : reloc.Rebase]
  [exports : (&mut ex.ExportTable)]
  [dll? : bool]) : ResultImage
  (let
    [_ (try (resources.merge! g))]
    [imports (try (imp.layout! g s))]
    [tls (try (prepare-tls! g))]
    [_ (try (unwind.check g))]
    [_ (try (ex.bind! g exports))]
    ;; Every base relocation site exists before layout, so the `.reloc`
    ;; header is reserved before any file offset is fixed.
    [reserve?
      (match (& rebase)
        [(Dynamic) (or tls.synthesize (layout.rebased-sites? g))]
        [(Fixed) false])]
    [p (try (layout.plan! g reserve?))]
    [entry
      (layout.rva g (& p) (graph.global g (& runtime.windows-process-entry)))]
    [claim (layout.TlsClaim 0 0 0 0 0)]
    [sites (reloc.new)]
    (try (layout.relocate! g (& p) (&mut sites)))
    (when
      (>= tls.directory 0)
      (let
        [r : (& p layout.Span) (& (array-ref p.sections input.tls))]
        [cb : (& p layout.Span) (& (array-ref p.sections input.callbacks))]
        [id (array-ref g.symbols.slots tls.index).section]
        [align r.alignment]
        [bits : i64 1]
        [end (+ r.rva r.size)]
        (unless
          (and (>= id 0) (graph.live? g id))
          (return (Err "invalid TLS index symbol")))
        (while (> align 1)
          (set! align (/ align 2))
          (+= bits 1))
        (when
          (>= tls.end-owner 0)
          (set! end (try (template-end g (& p) (& tls)))))
        (set!
          claim
          (layout.TlsClaim
            (layout.rva g (& p) tls.directory)
            (layout.rva g (& p) tls.index)
            (shl bits 20)
            (if (> cb.size 0)
              (+
                layout.base-va
                cb.rva
                (if tls.skip-sentinel
                  8
                  0))
              0)
            end)))
      ;; The synthesized directory's raw-data bounds, index address and any
      ;; callback array are virtual addresses.
      (when
        tls.synthesize
        (for [field (iterator.range 0 4)]
          (when
            (or (< field 3) (!= claim.first-callback 0))
            (reloc.register!
              (&mut sites)
              (reloc.Site (+ claim.address (* 8 field)) reloc.dir64 8 -1 9))))))
    (let
      [relocations
        (match (reloc.plan
          rebase
          (& sites)
          (& (layout.extents (& p.sections)))
          reloc.max-sites)
          [(Ok table) table]
          [(Err why) (return (Err why))])]
      (try (layout.place-reloc! (&mut p) reserve? (reloc.size (& relocations))))
      (let
        [out (__tl_make-array u8 p.file-size)]
        [dirs (layout.directories)]
        [image-exports
          (ex.image-exports g exports (& (layout.class-rvas (& p))) dll?)]
        (for [i (iterator.range 1 g.sections.len)]
          (let
            [sec : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
            (when
              (and (graph.section-live? g sec) (> (array-length sec.bytes) 0))
              (bytes.byte-buf-builder-copy-array-range-into
                (&mut out)
                (+ (array-ref p.sections sec.class).file sec.offset)
                (& sec.bytes)
                0
                sec.size))))
        ;; The raw template spans the whole `.tls` section, zero tail included,
        ;; and SizeOfZeroFill stays 0 as MSVC and lld emit it: the section's raw
        ;; size covers its virtual size, so the zero bytes are in the file.
        (when
          tls.synthesize
          (let
            [r : (& p layout.Span) (& (array-ref p.sections input.tls))]
            [at
              (verify.file-at
                (& (array-ref p.sections input.rodata))
                claim.address)]
            (le.set-u64! (&mut out) at (+ layout.base-va r.rva))
            (le.set-u64! (&mut out) (+ at 8) (+ layout.base-va claim.end))
            (le.set-u64! (&mut out) (+ at 16) (+ layout.base-va claim.index))
            (le.set-u64! (&mut out) (+ at 24) claim.first-callback)))
        ;; Like lld, the layout owns the template alignment nibble, also of a
        ;; consumed directory.
        (when
          (> claim.address 0)
          (le.set-u32!
            (&mut out)
            (+
              (verify.file-at
                (& (array-ref p.sections input.rodata))
                claim.address)
              36)
            claim.alignment))
        (bytes.byte-buf-builder-copy-array-range-into
          (&mut out)
          (array-ref p.sections input.reloc).file
          (& relocations.bytes)
          0
          (reloc.size (& relocations)))
        (try
          (layout.claim!
            (&mut dirs)
            layout.export-slot
            image-exports.rva
            image-exports.size))
        (when
          (> imports.descriptors 0)
          (let
            [id (array-ref p.sections input.idata).rva]
            (try
              (layout.claim!
                (&mut dirs)
                layout.import-slot
                id
                imports.descriptors))
            (try
              (layout.claim!
                (&mut dirs)
                layout.iat-slot
                (+ id imports.iat)
                imports.iat-size))))
        (try
          (layout.claim-span!
            (&mut dirs)
            layout.resource-slot
            (& p)
            input.resource))
        (try
          (layout.claim-span!
            (&mut dirs)
            layout.exception-slot
            (& p)
            input.pdata))
        (try (layout.claim-span! (&mut dirs) reloc.directory (& p) input.reloc))
        (when
          (> claim.address 0)
          (try (layout.claim! (&mut dirs) layout.tls-slot claim.address 40)))
        (layout.headers!
          (&mut out)
          (& p)
          entry
          (& dirs)
          (& relocations.rebase)
          (& image-exports))
        (verify.sort-functions!
          (&mut out)
          (array-ref p.sections input.pdata).file
          (array-ref p.sections input.pdata).size)
        (let
          [thunk
            (if (< imports.thunks 0)
              0
              (+
                (array-ref p.sections input.code).rva
                (array-ref g.sections.slots imports.thunks).offset))]
          (try
            (verify.verify
              (& out)
              s
              entry
              (& claim)
              thunk
              (& relocations)
              (& image-exports)))
          (Ok
            (VerifiedImage
              (buf.from-array out)
              entry
              claim
              thunk
              relocations
              (if inspect?
                (Selected
                  (box (SelectedLayout (replace! (deref g) (graph.new)) p)))
                (Omitted))
              dirs)))))))

(defenum ResultGraph
  (Ok graph.Graph)
  (Err String))

(define (resolve-graph!
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [s : (&mut imp.State)]
  [inspect : (&mut resolve.Inspection)]
  [g : (&mut graph.Graph)]) : graph.Status
  (let
    [exports (ex.empty)]
    (resolve-graph-with-exports!
      object
      libraries
      manifest
      s
      inspect
      g
      (policy.sources "")
      false
      (&mut exports))))

;; Mark from the entry point. Then normalize `sources` with every /EXPORT
;; admitted so far, root each local target and mark again, until no member
;; those targets loaded brings another /EXPORT; then attach the directory to
;; the selected targets. An executable with no export source keeps the empty
;; table.
(define (select!
  [g : (&mut graph.Graph)]
  [libs : (&mut resolve.Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut resolve.Inspection)]
  [sources : (&mut policy.ExportSources)]
  [dll? : bool]
  [table : (&mut ex.ExportTable)]) : graph.Status
  (try (resolve.select! g libs s inspect))
  (let
    [pending true]
    (while pending
      (for [i (iterator.range 0 libs.policy.exports.len)]
        (records.push-ref!
          (&mut sources.directives)
          (drectve.clone-coff-directive-record
            (& (array-ref libs.policy.exports.slots i)))))
      (set! libs.policy.exports (records.new))
      (when
        (or
          dll?
          (> (+ sources.directives.len sources.package.len) 0)
          sources.has-def)
        (match (policy.normalize sources (& (policy.default-limits)))
          [(Ok t) (set! (deref table) t)]
          [(Err diags) (return (Err (ex.messages (& diags))))])
        (for [i (iterator.range 0 table.exports.len)]
          (let
            [name
              (match (& (array-ref table.exports.slots i).target)
                [(Local name) (string.copy name)]
                [_ ""])]
            (when
              (> (string.string-length (& name)) 0)
              (try (resolve.root! g libs s inspect (& name) (gc.Exported))))))
        (try (resolve.mark! g libs s inspect)))
      (set! pending (> libs.policy.exports.len 0))))
  (try (ex.attach! g table))
  (try (graph.flush-roots! g))
  (resolve.mark! g libs s inspect))

(define (resolve-graph-with-exports!
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [s : (&mut imp.State)]
  [inspect : (&mut resolve.Inspection)]
  [g : (&mut graph.Graph)]
  [sources : policy.ExportSources]
  [dll? : bool]
  [exports : (&mut ex.ExportTable)]) : graph.Status
  (let
    [libs (resolve.new)]
    (graph.add-section!
      g
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    ;; Section 0 only reserves the index; like an ELF non-allocated section
    ;; it can never enter the image, with or without GC.
    (graph.discard! g 0 (gc.NotAllocated))
    (for [i (iterator.range 0 (process.args-count libraries))]
      (let
        [path (process.args-ref libraries i)]
        (when
          (> (fs.file-size-status (& path)) (- input.max-bytes libs.bytes))
          (return
            (Err
              (ar.diagnostic
                (& path)
                -1
                -1
                0
                "COFF archive exceeds input limit"))))
        ;; Like link.exe, a compiled `.res` input is known by its header.
        (match (io.try-read-file (& path))
          [(ErrIoBytes error) (return (Err (io.error-message error)))]
          [(OkIoBytes contents)
            (if (resources.res? (& contents))
              ;; A `.res` file counts against the archives' input budget.
              (let
                [raw (buf.to-array contents)]
                (+= libs.bytes (array-length raw))
                (resources.admit-res! g (& path) raw))
              (try
                (resolve.add-archive!
                  (&mut libs)
                  (& path)
                  (buf.to-string contents))))])))
    (try (mf.add! g manifest dll?))
    (when
      (> (fs.file-size-status object) input.max-bytes)
      (return (Err "COFF object exceeds input limit")))
    (match (io.try-read-file object)
      [(ErrIoBytes error) (return (Err (io.error-message error)))]
      [(OkIoBytes contents)
        (try
          (resolve.admit!
            g
            (&mut libs.policy)
            inspect
            (input.primary)
            (buf.to-array contents)))])
    (match (select! g (&mut libs) s inspect (&mut sources) dll? exports)
      [(Err why)
        (let
          [missing (ex.missing g exports)]
          (return
            (Err
              ;; Only an undefined symbol is an export's to name; capacity
              ;; and invariant failures keep their own text.
              (match (& g.failure)
                [(UndefinedSymbol)
                  (if (> (string.string-length (& missing)) 0)
                    missing
                    why)]
                [_ why]))))]
      [(Ok) unit])
    (try (graph.gc-status (gc.finish! (&mut g.gc))))
    ;; Fold before the ledger renders, so an explanation names each fold. A
    ;; debug link keeps every function: link.exe /DEBUG implies /OPT:NOICF.
    (if inspect.enabled
      (Ok)
      (icf.fold! g))))

(define (resolve-graph
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [s : (&mut imp.State)]
  [inspect : (&mut resolve.Inspection)]) : ResultGraph
  (let
    [g (graph.new)]
    (try (resolve-graph! object libraries manifest s inspect (&mut g)))
    (Ok g)))

(define (resolve-image
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [s : (&mut imp.State)]
  [inspect : (&mut resolve.Inspection)]) : ResultImage
  (let
    [g (try (resolve-graph object libraries manifest s inspect))]
    (image! (&mut g) s inspect.enabled (reloc.Fixed))))

(defenum ResultLink
  (Linked VerifiedImage)
  (NeedsHost String)
  (Failed graph.Failure))

;; An unresolved import marks the state for a host linker. Any input a user's
;; native library brings may still link through the host linker, as it did
;; before the internal linker took it.
(define (link-failure
  [s : (& imp.State)]
  [natives : i64]
  [failure : graph.Failure]) : ResultLink
  (if (or s.needs-host (> natives 0))
    (NeedsHost failure.message)
    (Failed failure)))

;; The rendered ledger of a resolution, ending with why it stopped if it did.
(define (explanation [g : (& graph.Graph)] [status : (& graph.Status)]) : String
  (cat.str-cat
    (explain_render.render g explain_render.default-max-rows)
    (match status
      [(Ok) ""]
      [(Err why)
        (cat.str-cat "resolution stopped: " (string.copy (& why)) "\n")])))

;; An explanation rendered while a debug link resolves.
(defstruct Rendered
  (text String))

;; A link's result and, when it was asked for, its explanation.
(defstruct Explained
  (result ResultLink)
  (explanation String))

(define (link
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [natives : i64]
  [explain? : bool]
  [name : (& str)]) : Explained
  (let
    [exports (ex.empty)]
    (link-with-exports
      object
      libraries
      manifest
      natives
      explain?
      (reloc.Fixed)
      (policy.sources (string.copy name))
      false
      (&mut exports))))

;; The release link of an image named by `sources.dll`: a DLL, or an
;; executable whose `/EXPORT` directives give it an export table, as lld-link
;; does. The directives every selected input brings merge into `sources`;
;; `exports` receives the normalized table bound to its targets, ready for
;; the import library.
(define (link-with-exports
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [natives : i64]
  [explain? : bool]
  [rebase : reloc.Rebase]
  [sources : policy.ExportSources]
  [dll? : bool]
  [exports : (&mut ex.ExportTable)]) : Explained
  (let
    [s (imp.new)]
    [g (graph.new)]
    [inspect (resolve.inspection false)]
    [_ (explain.set-enabled! (&mut g.explain) explain?)]
    [resolved
      (resolve-graph-with-exports!
        object
        libraries
        manifest
        (&mut s)
        (&mut inspect)
        (&mut g)
        sources
        dll?
        exports)]
    (match (& resolved)
      [(Err message)
        (return
          (Explained
            (link-failure
              (& s)
              natives
              (graph.failed (& g) (string.copy message)))
            (if explain?
              (explanation (& g) (& resolved))
              "")))]
      [(Ok) unit])
    ;; The ledger renders after layout, so the import, TLS and debug
    ;; directory roots the image adds keep their reasons in it, as in ELF.
    (let
      [result : ResultLink
        (match (image-with-exports!
          (&mut g)
          (& s)
          inspect.enabled
          rebase
          exports
          dll?)
          [(Ok image) (Linked image)]
          [(Err message)
            (link-failure (& s) natives (graph.failed (& g) message))])]
      (Explained
        result
        (if explain?
          (explanation (& g) (& resolved))
          "")))))

(defenum DebugDirectory
  (NoDirectory)
  (CodeView rsds.Request))

(defstruct DebugInfo
  (lines cv.Projection)
  (pdb buf.ByteBuf))

(defenum ResultDebugInfo
  (Ok DebugInfo)
  (Err msf.Failure))

;; Pack the selected image's C13 lines, symbols and merged CodeView types into a PDB. A reserved CodeView
;; directory receives the matching RSDS record in the image bytes.
(define (debug-info!
  [image : (&mut VerifiedImage)]
  [inspect : (& resolve.Inspection)]
  [request : (& DebugDirectory)]) : ResultDebugInfo
  (match (& image.selection)
    [(Selected selected)
      (let
        [types
          (match (cvt.merge inspect (& (deref selected).graph))
            [(Ok types) types]
            [(Err failure) (return (Err failure))])]
        [lines
          (match (cv.project
            inspect
            (& (deref selected).graph)
            (& (deref selected).plan)
            (& types))
            [(Ok lines) lines]
            [(Err failure) (return (Err failure))])]
        [raw
          (buf.from-array
            (try
              (pdb.build
                (& lines)
                (& types)
                (& image.bytes.slots)
                (& (deref selected).graph)
                (& (deref selected).plan))))]
        (match request
          [(NoDirectory) unit]
          [(CodeView record)
            (match (rsds.bind!
              (&mut image.bytes.slots)
              (& (deref selected).graph)
              (& (deref selected).plan)
              record
              (& raw.slots)
              (&mut image.directories))
              [(Ok) unit]
              [(Err message) (return (Err (msf.failed message)))])])
        (Ok (DebugInfo lines raw)))]
    [(Omitted) (Err (msf.failed "missing PE debug selection"))]))

(defstruct DebugImage
  (image VerifiedImage)
  (pdb buf.ByteBuf))

(defenum ResultDebugImage
  (Ok DebugImage)
  (Err graph.Failure))

(define (pdb-failure [failure : msf.Failure]) : graph.Failure
  (graph.Failure
    (if failure.capacity
      (graph.Capacity)
      (graph.Invariant))
    failure.message))

(define (render!
  [rendered : (&mut Rendered)]
  [explain? : bool]
  [g : (& graph.Graph)]
  [resolved : (& graph.Status)]) : unit
  (when explain? (set! (deref rendered).text (explanation g resolved))))

(define (resolve-debug-image
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [s : (&mut imp.State)]
  [name : (& str)]
  [pdb-name : (& str)]
  [explain? : bool]
  [rendered : (&mut Rendered)]) : ResultDebugImage
  (let
    [inspect (resolve.inspection true)]
    [g (graph.new)]
    [exports (ex.empty)]
    [_ (explain.set-enabled! (&mut g.explain) explain?)]
    [resolved
      (resolve-graph-with-exports!
        object
        libraries
        manifest
        s
        (&mut inspect)
        (&mut g)
        (policy.sources (string.copy name))
        false
        (&mut exports))]
    ;; Public --debug never gains a host fallback from a graph limit. A
    ;; resolution failure keeps the kind its decision site recorded; no PE
    ;; graph site records `Capacity`, which `debug-failure` reserves for PDB
    ;; limits, so it stays a hard failure here unless a user's native library
    ;; is on the link.
    (match (& resolved)
      [(Err message)
        (render! rendered explain? (& g) (& resolved))
        (return (Err (graph.failed (& g) (string.copy message))))]
      [(Ok) unit])
    (let
      [request
        (match (rsds.reserve! (&mut g) pdb-name)
          [(Ok record) (CodeView record)]
          [(Err message)
            (render! rendered explain? (& g) (& resolved))
            (return (Err (graph.failed (& g) message)))])]
      [image
        (match (image-with-exports!
          (&mut g)
          s
          true
          (reloc.Fixed)
          (&mut exports)
          false)
          [(Ok image) image]
          [(Err message)
            (render! rendered explain? (& g) (& resolved))
            (return (Err (graph.failed (& g) message)))])]
      ;; As in `link`, the ledger renders after layout, from the graph the
      ;; selection now owns, so it keeps the import and TLS roots.
      [_
        (match (& image.selection)
          [(Selected selected)
            (render! rendered explain? (& (deref selected).graph) (& resolved))]
          [(Omitted) unit])]
      [info
        (match (debug-info! (&mut image) (& inspect) (& request))
          [(Ok info) info]
          [(Err failure) (return (Err (pdb-failure failure)))])]
      (Ok (DebugImage image info.pdb)))))

(defenum ResultDebugLink
  (Linked DebugImage)
  (NeedsHost String)
  (Failed graph.Failure))

(defstruct ExplainedDebug
  (result ResultDebugLink)
  (explanation String))

;; A host linker can still link past a PDB format limit, as it can resolve an
;; unsupported import or take any input of a user's native library.
(define (debug-failure
  [s : (& imp.State)]
  [natives : i64]
  [failure : graph.Failure]) : ResultDebugLink
  (if (or
    s.needs-host
    (> natives 0)
    (match (& failure.kind)
      [(graph.Capacity) true]
      [_ false]))
    (NeedsHost failure.message)
    (Failed failure)))

;; The image's RSDS record names `pdb-name`, which the caller places beside
;; the image named `name`.
(define (link-debug
  [object : (& str)]
  [libraries : (& process.ProcessStringList)]
  [manifest : (& mf.Request)]
  [natives : i64]
  [name : (& str)]
  [pdb-name : (& str)]
  [explain? : bool]) : ExplainedDebug
  (let
    [s (imp.new)]
    [rendered (Rendered "")]
    [result
      (match (resolve-debug-image
        object
        libraries
        manifest
        (&mut s)
        name
        pdb-name
        explain?
        (&mut rendered))
        [(Ok pair) (ResultDebugLink.Linked pair)]
        [(Err failure) (debug-failure (& s) natives failure)])]
    (ExplainedDebug result rendered.text)))

(test
  pdb-capacity-needs-host
  ;; One compiland per archive member: one more module than u16 stream
  ;; indices can name reaches the PDB builder's stream check.
  (let
    [modules (- msf.max-streams (- pdb.first-module-stream 1))]
    [debug (cv.projection)]
    [state (imp.new)]
    (for [i (iterator.range 0 modules)]
      (contributions.push-ref!
        (&mut debug.contributions)
        (cv.Contribution
          (input.ObjectOrigin
            (archive.ArchiveMemberId (archive.ArchiveIdentity 0 0) i 0)
            0)
          0
          0
          0
          0
          0
          0
          1
          0
          1
          0
          0))
      (compilands.push-ref!
        (&mut debug.modules)
        (cv.Module
          (input.ObjectOrigin
            (archive.ArchiveMemberId (archive.ArchiveIdentity 0 0) i 0)
            0)
          i
          (+ i 1)
          0
          0)))
    (match (pdb.build
      (& debug)
      (& (cvt.empty))
      (& (__tl_make-array u8 0))
      (& (graph.new))
      (& (layout.empty-plan)))
      [(Ok _) (test.assert-true false "over-limit PDB accepted")]
      [(Err failure)
        (match (debug-failure (& state) 0 (pdb-failure failure))
          [(NeedsHost message)
            (test.assert-string-eq
              (& message)
              "PDB modules exceed u16 stream indices"
              "capacity message")]
          [_ (test.assert-true false "PDB capacity did not select the host")])])
    (match (debug-failure (& state) 0 (pdb-failure (msf.failed "invalid C13")))
      [(Failed _) unit]
      [_ (test.assert-true false "malformed debug input selected the host")])))