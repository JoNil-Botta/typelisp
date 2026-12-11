;; Admit checked AMD64 COFF/bigobj records (linker_coff_object_reader) into the
;; link graph. Symbol-table slots include auxiliary records and must be
;; translated before creating graph edges.
(import linker_coff_object_reader as cor)
(import linker_archive_core as ar)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_explain as explain)
(import stdlib.byte_reader as reader)
(import stdlib.byte_buf_core as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import linker_coff_directive_reader as dr)
(import linker_coff_resolve_core as rc)

(define code : i64
  1)
(define rodata : i64
  2)
(define data : i64
  3)
(define bss : i64
  4)
(define pdata : i64
  5)
(define xdata : i64
  6)
(define resource : i64
  7)
(define tls : i64
  8)
(define callbacks : i64
  9)
(define idata : i64
  10)

;; Base relocations: planned after layout, never contributed by an input.
(define reloc : i64
  11)
(define codeview : i64
  -2)

;; Metadata that never contributes to the image: CodeView types, linker
;; directives, and LLVM's advisory address-significance table (no ICF).
(define codeview-types : i64
  -3)
(define directives : i64
  -4)
(define advisory : i64
  -5)

(define (metadata? [class : i64]) : bool
  (< class -1))

(define max-bytes : i64
  536870912)

(define (code-flags? [flags : i64]) : bool
  (= (bit-and flags 0xe00000e0) 0x60000020))

(defstruct ObjectOrigin
  (member ar.ArchiveMemberId)
  (payload-offset i64))

(define (primary) : ObjectOrigin
  (ObjectOrigin (ar.ArchiveMemberId (ar.ArchiveIdentity 0 0) -1 -1) 0))

(define (object-label [origin : (& ObjectOrigin)] [at : i64]) : String
  (if (< origin.member.ordinal 0)
    "primary object"
    (cat.str-cat
      "archive "
      (string.int->string (cast origin.member.archive.input : i64))
      " member "
      (string.int->string origin.member.ordinal)
      " (header byte "
      (string.int->string origin.member.header-offset)
      ", archive byte "
      (string.int->string (+ origin.payload-offset at))
      ")")))

(define (debug-error
  [origin : (& ObjectOrigin)]
  [section : i64]
  [at : i64]
  [message : String]) : String
  (cat.str-cat
    "CodeView "
    (object-label origin at)
    " section "
    (string.int->string section)
    " object byte "
    (string.int->string at)
    ": "
    message))

;; Directives feed the link-wide policy, which applies them once the inputs
;; they concern are known. The internal linker searches no default library and
;; forwards nothing to another linker; an option it cannot honour is rejected
;; with its provenance.
(define (directives!
  [g : (&mut graph.Graph)]
  [policy : (&mut rc.Policy)]
  [raw : (& r (__tl_dyn-array u8))]
  [origin : (& ObjectOrigin)]
  [index : i64]
  [h : (& co cor.CoffSection)]) : graph.Status
  (let
    [section
      (dr.CoffDirectiveSection
        (object-label origin h.offset)
        index
        ".drectve"
        h.characteristics
        h.relocation-count
        h.line-count)]
    [at (- g.sections.len 1)]
    [records
      (match (dr.read-directives
        (& section)
        raw
        h.offset
        h.size
        (& (dr.default-limits)))
        [(Ok records) records]
        [(Err error) (return (Err error.message))])]
    (for [i (iterator.range 0 records.len)]
      (let
        [r : (& records dr.CoffDirectiveRecord) (& (array-ref records.slots i))]
        (match (& r.directive)
          [(DefaultLib name)
            (unless
              (rc.default-library? policy name)
              (return
                (Err
                  (dr.directive-error
                    (& section)
                    (dr.CoffDirectiveErrorKind.UnsupportedOption)
                    r.start
                    r.end
                    (cat.str-cat
                      (string.copy (& r.spelling))
                      " names a library that is not on the link; add it as a native library or compile with /Zl")).message)))]
          [(NoDefaultLibAll) (rc.suppress! policy "")]
          [(NoDefaultLib name) (rc.suppress! policy name)]
          [(Include name) (rc.include! policy name at)]
          [(AlternateName from to) (try (rc.alternate! policy g from to at))]
          [(FailIfMismatch key value)
            (try (rc.mismatch! policy g key value at))]
          [(Export _) (rc.export! policy (dr.clone-coff-directive-record r))]
          [_
            (return
              (Err
                (dr.directive-error
                  (& section)
                  (dr.CoffDirectiveErrorKind.UnsupportedOption)
                  r.start
                  r.end
                  (cat.str-cat
                    (string.copy (& r.spelling))
                    " is not supported by the internal PE linker")).message))])))
    (Ok)))

(define (relocation-error
  [origin : (& ObjectOrigin)]
  [inspect? : bool]
  [section : i64]
  [at : i64]
  [message : String]) : String
  (if inspect?
    (debug-error origin section at message)
    message))

;; Whether `name`'s first `base-len` bytes are exactly `want`. Compared in
;; place: a `substring-view` header would outlive the link in the process-wide
;; view arena, once per section of every linked object.
(define (section-base? [name : (& n str)] [base-len : i64] [want : (& w str)]) : bool
  (and
    (= base-len (string.string-length want))
    (string.is-string-prefix-at name want 0)))

(define (section-class [name : (& n str)] [flags : i64]) : i64
  (let
    [end (string.index-of-byte name 0 (cast 36 : u8))]
    [base-len : i64
      (if (< end 0)
        (string.string-length name)
        end)]
    [protection (bit-and flags 0xe00000e0)]
    [metadata (bit-and flags (bit-not (cast 0x00f00000 : i64)))]
    ;; A release link may extract a debug-built archive member. CodeView
    ;; describes code but does not contribute to the image; /Gy places a
    ;; function's symbols and lines in an associative COMDAT `.debug$S`.
    (when
      (= (bit-and metadata (bit-not (cast 0x01001000 : i64))) 0x42000040)
      (cond
        [(string.eq name ".debug$S") (return codeview)]
        [(string.eq name ".debug$T") (return codeview-types)]
        [else unit]))
    (when
      (and (string.eq name ".drectve") (= metadata 0x00000a00))
      (return directives))
    (when
      (and (string.eq name ".llvm_addrsig") (= metadata 0x00000800))
      (return advisory))
    (when (!= (bit-and flags (bit-not (cast 0xe1f010e0 : i64))) 0) (return -1))
    (cond
      [(and (code-flags? flags) (section-base? name base-len ".text")) code]
      [(and
          (= protection 0x40000040)
          (or
            (section-base? name base-len ".rdata")
            (section-base? name base-len ".rodata")))
        rodata]
      [(and
          (= protection 0xc0000040)
          (or
            (section-base? name base-len ".data")
            (section-base? name base-len ".rodata")))
        data]
      [(and (= protection 0xc0000080) (section-base? name base-len ".bss")) bss]
      [(and (= protection 0x40000040) (section-base? name base-len ".pdata"))
        pdata]
      [(and (= protection 0x40000040) (section-base? name base-len ".xdata"))
        xdata]
      [(and (= protection 0x40000040) (section-base? name base-len ".rsrc"))
        resource]
      [(and
          (or
            (= protection 0xc0000080)
            (= protection 0xc0000040)
            (= protection 0x40000040))
          (section-base? name base-len ".tls"))
        tls]
      [(and
          (or (= protection 0xc0000040) (= protection 0x40000040))
          (string.is-string-prefix-at name ".CRT$XL" 0))
        callbacks]
      [else -1])))

(defstruct Section
  (flags i64)
  (kind i64)
  (parent i64)
  (discard bool)
  (definition bool))

(define (width [kind : i64]) : i64
  (cond
    [(= kind 1) 8]
    [(= kind 10) 2]
    [(or (and (>= kind 2) (<= kind 9)) (= kind 11)) 4]
    [else 0]))

;; IMAGE_SYM_CLASS_FILE in IMAGE_SYM_DEBUG; its auxiliary records hold the name.
(define (file-symbol? [sym : (& co cor.CoffSymbol)]) : bool
  (and (= sym.storage 103) (= sym.section -2)))

;; IMAGE_SYM_CLASS_WEAK_EXTERNAL: an undefined name with a fallback tag.
(define (weak-external? [sym : (& co cor.CoffSymbol)]) : bool
  (= sym.storage 105))

(define (append! [out : (&mut buf.ByteBufBuilder)] [text : String]) : unit
  (buf.byte-buf-builder-append-string out text))

;; EXACT_MATCH section `sec`'s relocations in record order, each target as a
;; global name, an offset in the section itself, or another section's name
;; and offset. Malformed rows are rejected when the relocations are admitted.
(define (relocation-text [o : (& co cor.CoffObject)] [sec : i64]) : String
  (let
    [record : (& co cor.CoffSection) (& (array-ref o.sections.slots sec))]
    [out (buf.byte-buf-builder-with-capacity 64)]
    (for [r (iterator.range 0 record.relocation-count)]
      (let
        [row (+ record.first-relocation r)]
        (when (>= row o.relocations.len) (break))
        (let
          [rel : (& co cor.CoffRelocation)
            (& (array-ref o.relocations.slots row))]
          (append! (&mut out) (string.int->string rel.offset))
          (append! (&mut out) ":")
          (append! (&mut out) (string.int->string rel.kind))
          (if (or (< rel.symbol 0) (>= rel.symbol o.slot-count))
            (append! (&mut out) "!")
            (let
              [t : (& co cor.CoffSymbol) (cor.slot-symbol o rel.symbol)]
              (cond
                [(or (= t.storage 2) (= t.storage 105))
                  (append! (&mut out) "=")
                  (append! (&mut out) (string.copy (& t.name)))]
                [(= t.section (+ sec 1)) (append! (&mut out) ".")]
                [(and (> t.section 0) (<= t.section o.sections.len))
                  (append! (&mut out) "@")
                  (append!
                    (&mut out)
                    (string.copy
                      (& (array-ref o.sections.slots (- t.section 1)).name)))]
                [else (append! (&mut out) "#")])
              (append! (&mut out) "+")
              (append! (&mut out) (string.int->string t.value))))
          (append! (&mut out) ";"))))
    (buf.byte-buf-builder-to-string (& out))))

(define (object!
  [g : (&mut graph.Graph)]
  [policy : (&mut rc.Policy)]
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [origin : (& ObjectOrigin)]
  [inspect? : bool]) : graph.Status
  (let
    [n o.sections.len]
    [symtab o.symbol-table]
    [count o.slot-count]
    [base g.sections.len]
    [sections (__tl_make-array Section n)]
    [payload-budget symtab]
    [reloc-budget symtab]
    (when
      (or (= count 0) (> (+ n base) 1048576))
      (return (Err "unsupported COFF section or symbol count")))
    (for [i (iterator.range 0 n)]
      (let
        [record : (& co cor.CoffSection) (& (array-ref o.sections.slots i))]
        [h record.header]
        [flags record.characteristics]
        [align-code (bit-and 15 (shr flags 20))]
        [name (string.copy (& record.name))]
        [class (section-class (& name) flags)]
        [size record.size]
        [offset record.offset]
        [uninitialized (= (bit-and flags 0x80) 0x80)]
        ;; Nothing in an internal PE link walks the CRT initializer and
        ;; terminator tables, so admitting them would drop their calls.
        (when
          (and
            (= class -1)
            (string.is-string-prefix-at (& name) ".CRT$X" 0)
            (not (string.is-string-prefix-at (& name) ".CRT$XL" 0)))
          (return
            (Err
              (cat.str-cat
                "unsupported COFF section "
                name
                ": the internal PE linker links no CRT startup that runs C/C++ initializer or terminator tables"))))
        (when
          (or
            (= class -1)
            (> size max-bytes)
            (> align-code 13)
            (and uninitialized (!= offset 0))
            (and (not uninitialized) (= size 0) (> offset symtab))
            (and (not uninitialized) (> size payload-budget))
            (and
              (not uninitialized)
              (> size 0)
              (or
                (< offset (+ o.headers (* n 40)))
                (not (reader.range-present? symtab offset size)))))
          (return
            (Err
              (relocation-error
                origin
                (and inspect? (string.eq (& name) ".debug$S"))
                (+ i 1)
                h
                "unsupported COFF section or invalid extent"))))
        (unless uninitialized (set! payload-budget (- payload-budget size)))
        (let
          [payload
            (__tl_make-array
              u8
              (if uninitialized
                0
                size))]
          (unless
            uninitialized
            (buf.byte-buf-builder-copy-array-range-into
              (&mut payload)
              0
              raw
              offset
              size))
          (let
            [section
              (graph.LinkSection
                name
                class
                (if (= align-code 0)
                  16
                  (shl 1 (- align-code 1)))
                size
                payload
                -1
                -1
                0)]
            ;; Metadata describes or directs the link but never contributes.
            (if (metadata? class)
              (graph.add-metadata-section! g section)
              (graph.add-section! g section))))
        (when
          (= class directives)
          (try (directives! g policy raw origin (+ i 1) record)))
        (set! (array-ref sections i).flags flags)))
    ;; Record selection before admitting any symbols so a duplicate associative
    ;; child cannot become the winner just because it precedes its parent.
    (for [j (iterator.range 0 o.symbols.len)]
      (let
        [sym : (& co cor.CoffSymbol) (& (array-ref o.symbols.slots j))]
        [sec (- sym.section 1)]
        [storage sym.storage]
        [aux sym.aux-count]
        (when
          (and (> aux 1) (not (file-symbol? sym)))
          (return (Err "invalid COFF auxiliary record")))
        (when
          (and (= aux 1) (not (file-symbol? sym)) (not (weak-external? sym)))
          (unless
            (and
              (= storage 3)
              (>= sec 0)
              (< sec n)
              (not (array-ref sections sec).definition))
            (return (Err "unsupported COFF auxiliary symbol")))
          (let
            [definition (cor.section-definition o j)]
            [kind definition.selection]
            [comdat (!= 0 (bit-and (array-ref sections sec).flags 0x1000))]
            ;; A static symbol's auxiliary record that is not a section
            ;; definition (a function definition, for example).
            (when (< kind 0) (return (Err "unsupported COFF auxiliary symbol")))
            (set! (array-ref sections sec).definition true)
            (set! (array-ref sections sec).kind kind)
            (unless
              (= comdat (!= kind 0))
              (return (Err "COFF COMDAT flag mismatch")))
            (cond
              [(= kind rc.associative)
                (let
                  [owner (- definition.number 1)]
                  (when
                    (or (< owner 0) (>= owner n) (= owner sec))
                    (return (Err "invalid associative COMDAT owner")))
                  (set! (array-ref sections sec).parent owner))]
              [(= kind rc.newest)
                (return
                  (Err
                    (cat.str-cat
                      "unsupported COMDAT selection NEWEST (7) for section "
                      (explain.quoted (& (array-ref o.sections.slots sec).name))
                      " in "
                      (object-label
                        origin
                        (array-ref o.sections.slots sec).header)
                      ": no reproducible link.exe or lld-link contract defines it")))]
              [(rc.keyed? kind)
                ;; The key is the first symbol after the section's own,
                ;; external or static (a /Gy static function). A static
                ;; key is local to its object, as its symbol is, so no
                ;; other object's section can share its selection.
                (let
                  [k : (& co cor.CoffSymbol)
                    (&
                      (array-ref
                        o.symbols.slots
                        (if (< (+ j 1) o.symbols.len)
                          (+ j 1)
                          j)))]
                  [class k.storage]
                  (unless
                    (and
                      (< (+ j 1) o.symbols.len)
                      (or (= class 2) (= class 3))
                      (= k.section (+ sec 1)))
                    (return (Err "missing COMDAT key")))
                  (when
                    (string.eq (& k.name) "")
                    (return (Err "empty COMDAT key")))
                  (when
                    (= class 2)
                    (match (rc.choose!
                      policy
                      g
                      (& k.name)
                      (+ base sec)
                      kind
                      (if (= kind rc.exact-match)
                        (relocation-text o sec)
                        ""))
                      [(Lead) unit]
                      [(Lose kept)
                        (explain.note!
                          (&mut g.explain)
                          explain.symbol-comdat-loser
                          (& k.name)
                          kept
                          (+ base sec))
                        (set! (array-ref sections sec).discard true)]
                      [(Replace prior)
                        (explain.note!
                          (&mut g.explain)
                          explain.symbol-comdat-loser
                          (& k.name)
                          (+ base sec)
                          prior)
                        (try (rc.displace! policy g prior))]
                      [(Conflict first why)
                        (explain.note!
                          (&mut g.explain)
                          explain.symbol-duplicate
                          (& k.name)
                          first
                          (+ base sec))
                        (return
                          (Err
                            (graph.fail!
                              g
                              (graph.DuplicateSymbol)
                              (cat.str-cat
                                "duplicate symbol: "
                                (explain.quoted (& k.name))
                                " ("
                                why
                                ")"
                                (explain.duplicate-note
                                  (& g.explain)
                                  first
                                  (+ base sec))))))])))]
              [(!= kind 0) (return (Err "unsupported COMDAT selection"))]
              [else unit])))))
    (for [i (iterator.range 0 n)]
      (let
        [kind (array-ref sections i).kind]
        (when
          (and (!= (bit-and (array-ref sections i).flags 0x1000) 0) (= kind 0))
          (return (Err "missing COMDAT section definition")))
        (when
          (= kind rc.associative)
          (let
            [p (array-ref sections i).parent]
            [root p]
            [steps : i64 0]
            ;; The reader proved every chain acyclic; it ends at its root.
            (while (= (array-ref sections root).kind rc.associative)
              (set! root (array-ref sections root).parent)
              (+= steps 1)
              (when
                (> steps n)
                (return (Err "invalid associative COMDAT chain"))))
            (unless
              (rc.keyed? (array-ref sections root).kind)
              (return (Err "invalid associative COMDAT chain")))
            (set!
              (array-ref sections i).discard
              (array-ref sections root).discard)
            (rc.associate! policy (+ base root) (+ base i))
            ;; The child follows its owner, transitively up to the root; the
            ;; chain is one COMDAT group. Associative CodeView is metadata:
            ;; it is retained through its owner and never marks anything.
            (if (metadata? (array-ref g.sections.slots (+ base i)).class)
              (try (graph.link! g (+ base p) (+ base i) (gc.DebugDependency)))
              (begin
                (try (graph.link! g (+ base p) (+ base i) (gc.Associative)))
                (try (graph.link! g (+ base i) (+ base p) (gc.GroupMember)))))))
        (when
          (array-ref sections i).discard
          (set! (array-ref g.sections.slots (+ base i)).class -1)
          (graph.discard! g (+ base i) (gc.ComdatLoser)))
        (when
          (and
            (rc.keyed? kind)
            (not (array-ref sections i).discard)
            (= (array-ref g.sections.slots (+ base i)).class code))
          (graph.foldable! g (+ base i)))
        ;; Non-COMDAT sections of an extracted object and prevailing callback
        ;; slots are roots. Associative slots follow their owner.
        (when
          (and
            (or
              (= kind 0)
              (and
                (!= kind 5)
                (= (array-ref g.sections.slots (+ base i)).class callbacks)))
            (not (metadata? (array-ref g.sections.slots (+ base i)).class)))
          (graph.root!
            g
            (+ base i)
            (if (= (array-ref g.sections.slots (+ base i)).class callbacks)
              (gc.TlsCallback)
              (gc.Forced))))))
    (let
      [mapping (__tl_make-array i64 count)]
      (for [j (iterator.range 0 o.symbols.len)]
        (let
          [sym : (& co cor.CoffSymbol) (& (array-ref o.symbols.slots j))]
          [sec sym.section]
          [storage sym.storage]
          [value sym.value]
          [name (string.copy (& sym.name))]
          [weak (weak-external? sym)]
          [common (and (= sec 0) (> value 0) (not weak))]
          [id
            (cond
              [(file-symbol? sym) graph.absent]
              [(= sec 0) graph.undefined]
              [(= sec -1) graph.absolute]
              [(> sec 0) (+ base (- sec 1))]
              [else graph.absent])]
          ;; A source-file name names nothing a relocation may reach.
          (when (file-symbol? sym) (continue))
          (when
            (or
              (string.eq (& name) "")
              (= id graph.absent)
              (and (!= storage 2) (!= storage 3) (not weak))
              (and (= sec 0) (!= storage 2) (not weak))
              (and weak (or (!= sec 0) (!= value 0) (!= sym.aux-count 1)))
              (and common (> value max-bytes))
              (and (>= id 0) (> value (array-ref g.sections.slots id).size)))
            (return (Err "unsupported COFF symbol")))
          (when
            common
            (let
              [alignment : i64 1]
              (while (and (< alignment value) (< alignment 32))
                (set! alignment (* alignment 2)))
              (set! id g.sections.len)
              (graph.add-section!
                g
                (graph.LinkSection
                  ".bss"
                  bss
                  alignment
                  value
                  (__tl_make-array u8 0)
                  -1
                  -1
                  0))))
          (set! (array-ref mapping sym.slot) (+ g.symbols.len 1))
          (when weak (rc.weak-reference! policy g (& name)))
          (try
            (graph.add-symbol!
              g
              (graph.LinkSymbol
                name
                (if (and
                  (> sec 0)
                  (= storage 2)
                  (array-ref sections (- sec 1)).discard)
                  graph.undefined
                  id)
                (if common
                  0
                  value)
                (or (= storage 2) weak)
                weak
                false
                common
                0
                0
                (if common
                  value
                  0))))))
      ;; Tags may follow their weak externals, so aliases bind once every
      ;; symbol has its graph identity. lld-link accepts each search mode on
      ;; AMD64, and so binds all four alike; see linker_coff_resolve_core.
      (for [j (iterator.range 0 o.symbols.len)]
        (let
          [sym : (& co cor.CoffSymbol) (& (array-ref o.symbols.slots j))]
          (when
            (weak-external? sym)
            (match (array-ref o.auxiliary.slots sym.first-aux).aux
              [(WeakExternal tag search)
                (let
                  [target (array-ref mapping tag)]
                  (when
                    (or (< search 1) (> search 4) (= target 0))
                    (return (Err "unsupported COFF weak external")))
                  (try (rc.weak-alias! policy g (& sym.name) (- target 1) base)))]
              [_ (return (Err "unsupported COFF weak external"))]))))
      (for [j (iterator.range 0 n)]
        (let
          [record : (& co cor.CoffSection) (& (array-ref o.sections.slots j))]
          [h record.header]
          [p record.relocations]
          [nr record.relocation-count]
          [section (+ base j)]
          [debug?
            (and
              inspect?
              (= (array-ref g.sections.slots section).class codeview))]
          [length (array-length (array-ref g.sections.slots section).bytes)]
          (when
            (> (* nr 10) reloc-budget)
            (return
              (Err
                (relocation-error
                  origin
                  debug?
                  (+ j 1)
                  (+ h 32)
                  "COFF relocation budget exceeded"))))
          (set! reloc-budget (- reloc-budget (* nr 10)))
          (unless
            (reader.range-present? symtab p (* nr 10))
            (return
              (Err
                (relocation-error
                  origin
                  debug?
                  (+ j 1)
                  (+ h 24)
                  "bad COFF relocation extent"))))
          (let
            [used
              (__tl_make-array
                u8
                (if (= nr 0)
                  0
                  (/ (+ length 7) 8)))]
            (for [r (iterator.range 0 nr)]
              (let
                [rel : (& co cor.CoffRelocation)
                  (&
                    (array-ref
                      o.relocations.slots
                      (+ record.first-relocation r)))]
                [row rel.at]
                [off rel.offset]
                [idx rel.symbol]
                [kind rel.kind]
                [w (width kind)]
                [invalid
                  (cond
                    [(= w 0) (+ row 8)]
                    [(not (reader.range-present? length off w)) row]
                    [(or (>= idx count) (= (array-ref mapping idx) 0))
                      (+ row 4)]
                    [else -1])]
                (when
                  (>= invalid 0)
                  (return
                    (Err
                      (relocation-error
                        origin
                        debug?
                        (+ j 1)
                        invalid
                        "invalid AMD64 relocation"))))
                (for [k (iterator.range off (+ off w))]
                  (let
                    [byte (/ k 8)]
                    [mask (cast (shl 1 (% k 8)) : u8)]
                    (when
                      (!= (bit-and (array-ref used byte) mask) (cast 0 : u8))
                      (return
                        (Err
                          (relocation-error
                            origin
                            debug?
                            (+ j 1)
                            row
                            "overlapping AMD64 relocation sites"))))
                    (set!
                      (array-ref used byte)
                      (bit-or (array-ref used byte) mask))))
                ;; CodeView depends on the code it describes, never the reverse.
                (let
                  [owner
                    (array-ref g.symbols.slots (- (array-ref mapping idx) 1)).section]
                  (when
                    (and
                      (= (array-ref g.sections.slots section).class codeview)
                      (>= owner 0))
                    (try (graph.link! g owner section (gc.DebugDependency)))))
                (graph.add-edge!
                  g
                  section
                  (graph.LinkEdge (- (array-ref mapping idx) 1) off kind 0 -1))))))))
    (Ok)))