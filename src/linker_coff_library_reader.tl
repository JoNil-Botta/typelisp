;; Ordinary Microsoft AMD64 `.lib` inputs (#7244) over the checked archive core
;; (#7392) and its ordinary-dialect reader: both `/` linker members, the `//`
;; longnames member, physical member order and duplicate-name identity. Linker
;; indexes are only hints; a member loads at most once by its physical identity
;; and is classified from its own bytes. Symbol, COMDAT and import winners,
;; default libraries and liveness belong to the resolver (#7102).
(import compiler_archive as archives)
(import linker_archive_core as ar)
(import linker_ar_dialect_reader as index)
(import linker_coff_import_member_writer as imports)
(import linker_coff_import_reader as coff)
(import linker_coff_object_reader as cor)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(defenum CoffLibraryRead
  (:lifetimes input)
  (:must-use)
  (Library (index.ArArchive input))
  (Failed String))

;; A library whose first member is the `/` linker member. LLVM writes a
;; GNU-format archive (first index only) for COFF objects before LLVM 17; a
;; Microsoft archive's second `/` member must agree entry for entry with the
;; first. Every index name is 1..4096 bytes.
(define (read
  [path : (& str)]
  [raw : (& input str)]
  [identity : ar.ArchiveIdentity]) : (CoffLibraryRead input)
  (let
    [profile (index.profile (MicrosoftCoff))]
    (match (ar.scan raw identity (& profile) (archives.default-limits))
      [(ScanFailed error)
        (Failed (index.error-message path (& (index.container-error error))))]
      [(Scanned directory)
        (let
          [count (array-length directory.members)]
          [dialect : index.ArDialect
            (if (and
              (> count 1)
              (string.is-string-prefix-at
                raw
                (& archives.directory-name)
                (array-ref directory.members 1).id.header-offset))
              (MicrosoftCoff)
              (GnuSystemV))]
          (unless
            (and
              (> count 0)
              (string.is-string-prefix-at raw (& archives.directory-name) 8))
            (return
              (Failed
                (index.diagnostic
                  path
                  -1
                  -1
                  8
                  "COFF archive lacks a first linker member"))))
          (match (index.resolve directory dialect)
            [(ReadFailed error) (Failed (index.error-message path (& error)))]
            [(ReadArchive library)
              (when
                (>= library.second-index-member 0)
                (let
                  [check
                    (index.ArCheck
                      true
                      (index.ArError (IndexSize) identity 1 -1 0 (cast 0 : u64))
                      library.session.work-left
                      library.retained-left)]
                  [prefix : i64
                    (if (>= library.long-table-member 0)
                      3
                      2)]
                  (archives.strict-index!
                    (&mut check)
                    (& library.directory)
                    (& library.hints)
                    prefix
                    true
                    2
                    false)
                  (unless
                    check.ok
                    (return (Failed (index.error-message path (& check.error)))))))
              (for [i (iterator.range 0 (array-length library.hints))]
                (let
                  [hint (& (array-ref library.hints i))]
                  (when
                    (or (= hint.name-size 0) (> hint.name-size 4096))
                    (return
                      (Failed
                        (index.diagnostic
                          path
                          library.index-member
                          i
                          hint.name-offset
                          "invalid COFF archive index symbol length"))))))
              (Library library)]))])))

;; An import descriptor's DLL as written in its `.idata$6` and ASCII-folded,
;; the same key a short import of that DLL carries.
(defstruct CoffImportDll
  (spelling String)
  (key String))

;; One loaded member payload. Ordinary and bigobj objects share `Object`.
;; Microsoft and LLVM import libraries pair short imports with three
;; long-format objects: a DLL's import descriptor, the shared null descriptor
;; and the DLL's null thunk (named by the DLL stem). `Rejected` keeps a fixed
;; reason and a payload byte; no hostile byte is copied into it.
(defenum CoffMember
  (:must-use)
  (Object cor.CoffObject)
  (ShortImport coff.CoffImportRecord)
  (ImportDescriptor CoffImportDll)
  (NullImportDescriptor)
  (NullThunk String)
  (Rejected String i64))

;; The full signature decides the shape: bigobj and short imports share their
;; first four bytes, and only cor.read tells them apart.
(define (classify
  [raw : (& r (__tl_dyn-array u8))]
  [member : ar.ArchiveMemberId]) : CoffMember
  (match (cor.read raw (& (cor.default-limits)))
    [(Failed e) (Rejected (cor.describe (& e)) e.offset)]
    [(ShortImport)
      (match (coff.read raw member (& (coff.default-limits)))
        [(ShortImport record) (ShortImport record)]
        [(ReadFailed e) (Rejected (string.copy (& e.field)) e.offset)])]
    [(Object o)
      (let
        [first : i64 -1]
        (for [i (iterator.range 0 o.sections.len)]
          (when
            (and
              (< first 0)
              (string.is-string-prefix-at
                (& (array-ref o.sections.slots i).name)
                ".idata$"
                0))
            (set! first i)))
        (if (< first 0)
          (Object o)
          (long-import raw (& o) first)))]))

(define (near-miss) : String
  "unsupported long-format import member")

(define debug-flags : i64
  0x42100040)
(define descriptor-flags : i64
  0xc0300040)
(define name-flags : i64
  0xc0200040)
(define thunk-flags : i64
  0xc0400040)

;; Sections other than relocation-free `.debug$S` and symbols other than an
;; absolute `@comp.id`, in object order. Microsoft adds both; LLVM writes
;; neither. More than `room` entries is never an import shape.
(define (core-sections [o : (& co cor.CoffObject)] [room : i64]) : (__tl_dyn-array
    i64)
  (let
    [found : i64 0]
    [out (__tl_make-array i64 room)]
    (for [i (iterator.range 0 o.sections.len)]
      (let
        [s : (& co cor.CoffSection) (& (array-ref o.sections.slots i))]
        (unless
          (and
            (string.eq (& s.name) ".debug$S")
            (= s.characteristics debug-flags)
            (= s.relocation-count 0))
          (when (= found room) (return (__tl_make-array i64 0)))
          (set! (array-ref out found) i)
          (+= found 1))))
    (if (= found room)
      out
      (__tl_make-array i64 0))))

(define (core-symbols [o : (& co cor.CoffObject)] [room : i64]) : (__tl_dyn-array
    i64)
  (let
    [found : i64 0]
    [out (__tl_make-array i64 room)]
    (for [i (iterator.range 0 o.symbols.len)]
      (let
        [s : (& co cor.CoffSymbol) (& (array-ref o.symbols.slots i))]
        (unless
          (and
            (string.eq (& s.name) "@comp.id")
            (= s.section -1)
            (= s.storage 3)
            (= s.aux-count 0))
          (when (= found room) (return (__tl_make-array i64 0)))
          (set! (array-ref out found) i)
          (+= found 1))))
    (if (= found room)
      out
      (__tl_make-array i64 0))))

;; Section `i` has this name, flags and size, no relocations unless `relocs`,
;; and (when `zero`) only zero bytes.
(define (section-is?
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [i : i64]
  [name : (& str)]
  [flags : i64]
  [size : i64]
  [relocs : i64]
  [zero : bool]) : bool
  (let
    [s : (& co cor.CoffSection) (& (array-ref o.sections.slots i))]
    (unless
      (and
        (string.eq (& s.name) name)
        (= s.characteristics flags)
        (or (< size 0) (= s.size size))
        (= s.relocation-count relocs)
        (= s.line-count 0))
      (return false))
    (when
      zero
      (for [at (iterator.range s.offset (+ s.offset s.size))]
        (when (!= (array-ref raw at) (cast 0 : u8)) (return false))))
    true))

;; Symbol `i` has this name, one-based section, storage class and no
;; auxiliary records; `value` -1 accepts any value (section-class symbols
;; carry the producer's characteristics there).
(define (symbol-is?
  [o : (& co cor.CoffObject)]
  [i : i64]
  [name : (& str)]
  [section : i64]
  [value : i64]
  [storage : i64]) : bool
  (let
    [s : (& co cor.CoffSymbol) (& (array-ref o.symbols.slots i))]
    (and
      (string.eq (& s.name) name)
      (= s.section section)
      (or (< value 0) (= s.value value))
      (= s.storage storage)
      (= s.type 0)
      (= s.aux-count 0))))

(define thunk-suffix : String
  "_NULL_THUNK_DATA")

;; Symbol `i` is the external, value-0 `<DEL><stem>_NULL_THUNK_DATA` (the
;; leading byte is 0x7f, which keeps the name out of C identifiers).
(define (thunk-symbol?
  [o : (& co cor.CoffObject)]
  [i : i64]
  [stem : (& str)]
  [section : i64]) : bool
  (let
    [name (& (array-ref o.symbols.slots i).name)]
    [size (string.string-length stem)]
    (and
      (= (string.string-length name) (+ size 17))
      (= (cast (string.string-ref name 0) : i64) 127)
      (string.eq (string.substring-view name 1 size) stem)
      (string.is-string-prefix-at name (& thunk-suffix) (+ size 1))
      (symbol-is? o i name section 0 2))))

;; The `.idata$5`/`.idata$4` pair and its `<DEL><stem>_NULL_THUNK_DATA`.
(define (null-thunk
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [reject : CoffMember]) : CoffMember
  (let
    [sections (core-sections o 2)]
    [symbols (core-symbols o 1)]
    (unless
      (and (= (array-length sections) 2) (= (array-length symbols) 1))
      (return reject))
    (let
      [iat (array-ref sections 0)]
      [lookup (array-ref sections 1)]
      [name (& (array-ref o.symbols.slots (array-ref symbols 0)).name)]
      [size (string.string-length name)]
      [stem-size (- size 17)]
      (unless
        (and
          (section-is? raw o iat ".idata$5" thunk-flags 8 0 true)
          (section-is? raw o lookup ".idata$4" thunk-flags 8 0 true)
          (> stem-size 0))
        (return reject))
      (let
        [stem (string.substring name 1 stem-size)]
        (if (and
          (imports.coff-import-valid-dll-part? (& stem))
          (thunk-symbol? o (array-ref symbols 0) (& stem) (+ iat 1)))
          (NullThunk stem)
          reject)))))

;; The relocation rows of the descriptor at `table`: offsets 0, 12 and 16
;; name the lookup table, DLL name and IAT, each as an image-relative u32.
(define (descriptor-relocations?
  [o : (& co cor.CoffObject)]
  [table : i64]
  [symbols : (& s (__tl_dyn-array i64))]) : bool
  (let
    [s : (& co cor.CoffSection) (& (array-ref o.sections.slots table))]
    [seen : i64 0]
    (for [r (iterator.range s.first-relocation (+ s.first-relocation 3))]
      (let
        [row : (& co cor.CoffRelocation) (& (array-ref o.relocations.slots r))]
        [target (cor.primary-at o row.symbol)]
        [want : i64
          (cond
            [(= row.offset 0) (array-ref symbols 3)]
            [(= row.offset 12) (array-ref symbols 2)]
            [(= row.offset 16) (array-ref symbols 4)]
            [else -2])]
        [bit : i64 (cond [(= row.offset 0) 1] [(= row.offset 12) 2] [else 4])]
        (unless
          (and (= row.kind 3) (= target want) (= (bit-and seen bit) 0))
          (return false))
        (+= seen bit)))
    (= seen 7)))

;; `.idata$2` (a zeroed 20-byte descriptor), `.idata$6` (the NUL-terminated
;; DLL name, zero padded) and the seven symbols both producers write.
(define (descriptor
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [reject : CoffMember]) : CoffMember
  (let
    [sections (core-sections o 2)]
    [symbols (core-symbols o 7)]
    (unless
      (and (= (array-length sections) 2) (= (array-length symbols) 7))
      (return reject))
    (let
      [table (array-ref sections 0)]
      [names (array-ref sections 1)]
      [s : (& co cor.CoffSection) (& (array-ref o.sections.slots names))]
      [end : i64 s.offset]
      (unless
        (and
          (section-is? raw o table ".idata$2" descriptor-flags 20 3 true)
          (section-is? raw o names ".idata$6" name-flags -1 0 false)
          (> s.size 1))
        (return reject))
      (while (and
        (< end (+ s.offset s.size))
        (!= (array-ref raw end) (cast 0 : u8)))
        (+= end 1))
      (for [at (iterator.range end (+ s.offset s.size))]
        (when (!= (array-ref raw at) (cast 0 : u8)) (return reject)))
      (when (= end s.offset) (return reject))
      (let
        [spelling (coff.copy-text raw s.offset (- end s.offset) false)]
        [dot : i64 -1]
        (for [i (iterator.range 0 (string.string-length (& spelling)))]
          (when (= (string.string-ref (& spelling) i) '.') (set! dot i)))
        (let
          [stem
            (string.substring
              (& spelling)
              0
              (if (> dot 0)
                dot
                (string.string-length (& spelling))))]
          (if (and
            (imports.coff-import-valid-dll-part? (& spelling))
            (symbol-is?
              o
              (array-ref symbols 0)
              (& (cat.str-cat "__IMPORT_DESCRIPTOR_" (string.copy (& stem))))
              (+ table 1)
              0
              2)
            (symbol-is? o (array-ref symbols 1) ".idata$2" (+ table 1) -1 104)
            (symbol-is? o (array-ref symbols 2) ".idata$6" (+ names 1) 0 3)
            (symbol-is? o (array-ref symbols 3) ".idata$4" 0 -1 104)
            (symbol-is? o (array-ref symbols 4) ".idata$5" 0 -1 104)
            (symbol-is?
              o
              (array-ref symbols 5)
              "__NULL_IMPORT_DESCRIPTOR"
              0
              0
              2)
            (thunk-symbol? o (array-ref symbols 6) (& stem) 0)
            (descriptor-relocations? o table (& symbols)))
            (ImportDescriptor
              (CoffImportDll
                (string.copy (& spelling))
                (coff.copy-text raw s.offset (- end s.offset) true)))
            reject))))))

;; Exactly one of the three maintained shapes; anything else carrying an
;; `.idata$` section (including per-symbol long-format imports) is rejected at
;; the first such section header.
(define (long-import
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [first : i64]) : CoffMember
  (let
    [at (array-ref o.sections.slots first).header]
    [name (& (array-ref o.sections.slots first).name)]
    (cond
      [(string.eq name ".idata$2") (descriptor raw o (Rejected (near-miss) at))]
      [(string.eq name ".idata$5") (null-thunk raw o (Rejected (near-miss) at))]
      [(string.eq name ".idata$3")
        (let
          [sections (core-sections o 1)]
          [symbols (core-symbols o 1)]
          (if (and
            (= (array-length sections) 1)
            (= (array-length symbols) 1)
            (section-is?
              raw
              o
              (array-ref sections 0)
              ".idata$3"
              descriptor-flags
              20
              0
              true)
            (symbol-is?
              o
              (array-ref symbols 0)
              "__NULL_IMPORT_DESCRIPTOR"
              (+ (array-ref sections 0) 1)
              0
              2))
            (NullImportDescriptor)
            (Rejected (near-miss) at)))]
      [else (Rejected (near-miss) at)])))

;; The diagnostic a link reports when it would have to load a long-format
;; import member (`what`, for the DLL or stem `name` unless it is empty): the
;; internal PE linker builds import directories from short imports, so these
;; members are classified but never admitted.
(define (long-import-reason [what : (& str)] [name : (& str)]) : String
  (cat.str-cat
    (string.copy what)
    (if (= (string.string-length name) 0)
      ""
      (cat.str-cat " for " (string.copy name)))
    " cannot be loaded; the internal PE linker builds import descriptors from short imports"))