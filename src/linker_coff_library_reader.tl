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
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(defenum CoffLibraryRead
  (:lifetimes input)
  (:must-use)
  (Library (index.ArArchive input))
  (Failed String))

;; Why one read of a library failed. A retained or index limit is
;; `OverBudget`, which `read` may retry under the import-library budget.
(defenum Refusal
  (OverBudget String)
  (Rejected String))

;; One read of a library under `limits`.
(defenum Attempt
  (:lifetimes input)
  (:must-use)
  (Read (index.ArArchive input))
  (Refused Refusal))

(define (over-budget? [error : (& index.ArError)]) : bool
  (match (& error.kind)
    [(Container (RetainedLimit)) true]
    [(Container (IndexLimit)) true]
    [_ false]))

(define (refusal [path : (& str)] [error : (& index.ArError)]) : Refusal
  (if (over-budget? error)
    (OverBudget (index.error-message path error))
    (Rejected (index.error-message path error))))

(define (attempt
  [path : (& str)]
  [raw : (& input str)]
  [identity : ar.ArchiveIdentity]
  [limits : ar.ArchiveLimits]) : (Attempt input)
  (let
    [profile (index.profile (MicrosoftCoff))]
    (match (ar.scan raw identity (& profile) limits)
      [(ScanFailed error)
        (Refused (refusal path (& (index.container-error error))))]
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
              (Refused
                (Rejected
                  (index.diagnostic
                    path
                    -1
                    -1
                    8
                    "COFF archive lacks a first linker member")))))
          (match (index.resolve directory dialect)
            [(ReadFailed error) (Refused (refusal path (& error)))]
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
                    (return (Refused (refusal path (& check.error)))))))
              (for [i (iterator.range 0 (array-length library.hints))]
                (let
                  [hint (& (array-ref library.hints i))]
                  (when
                    (or (= hint.name-size 0) (> hint.name-size 4096))
                    (return
                      (Refused
                        (Rejected
                          (index.diagnostic
                            path
                            library.index-member
                            i
                            hint.name-offset
                            "invalid COFF archive index symbol length")))))))
              (Read library)]))])))

;; Every non-special member is a short import or one of an import library's
;; three support objects: what the import-library writer produces.
(define (import-only?
  [raw : (& input str)]
  [library : (& l (index.ArArchive input))]) : bool
  (let
    [support : i64 0]
    [members (& library.directory.members)]
    (for [i (iterator.range 0 (array-length members))]
      (let
        [m (& (array-ref members i))]
        (unless
          m.special
          (let
            [payload
              (buf.to-array
                (buf.from-bytes-range
                  (buf.str-as-bytes raw)
                  m.payload-offset
                  m.payload-size))]
            (match (classify (& payload) (ar.clone-archive-member-id (& m.id)))
              [(ShortImport _) unit]
              [(ImportDescriptor _) (+= support 1)]
              [(NullImportDescriptor) (+= support 1)]
              [(NullThunk _) (+= support 1)]
              [_ (return false)])))))
    (<= support 3)))

;; A library whose first member is the `/` linker member. LLVM writes a
;; GNU-format archive (first index only) for COFF objects before LLVM 17; a
;; Microsoft archive's second `/` member must agree entry for entry with the
;; first. Every index name is 1..4096 bytes. A library reads under the shared
;; archive limits. One past their retained or index budget reads under
;; `archives.import-library-limits` only when it is an import library, so the
;; reader admits what the import-library writer can produce while an ordinary
;; library keeps the shared budget.
(define (read
  [path : (& str)]
  [raw : (& input str)]
  [identity : ar.ArchiveIdentity]) : (CoffLibraryRead input)
  (match (attempt path raw identity (archives.default-limits))
    [(Read library) (Library library)]
    [(Refused (Rejected why)) (Failed why)]
    [(Refused (OverBudget why))
      (match (attempt path raw identity (archives.import-library-limits))
        [(Read library)
          (if (import-only? raw (& library))
            (Library library)
            (Failed why))]
        [(Refused _) (Failed why)])]))

;; One loaded member payload. Ordinary and bigobj objects share `Object`.
;; Microsoft and LLVM import libraries pair short imports with three
;; long-format objects: a DLL's import descriptor (named by the DLL as its
;; `.idata$6` writes it), the shared null descriptor and the DLL's null thunk
;; (named by the DLL stem). `Rejected` keeps a fixed
;; reason and a payload byte; no hostile byte is copied into it.
(defenum CoffMember
  (:must-use)
  (Object cor.CoffObject)
  (ShortImport coff.CoffImportRecord)
  (ImportDescriptor String)
  (NullImportDescriptor)
  (NullThunk String)
  ;; GNU dlltool members (#11108): a per-symbol import; a head (its symbol
  ;; and the DLL-name symbol it references); a tail (that symbol, the DLL
  ;; spelling and its ASCII-folded key).
  (GnuImport GnuImportMember)
  (GnuHead String String)
  (GnuTail String String String)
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

(define (rejected? [m : (& CoffMember)]) : bool
  (match m
    [(Rejected _ _) true]
    [_ false]))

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
            (ImportDescriptor (string.copy (& spelling)))
            reject))))))

;; GNU binutils dlltool (#11108) writes one object per import instead of a
;; short import: a `.text` jump thunk (code only), `.idata$5`/`.idata$4`
;; slots relocated to the `.idata$6` hint/name (or holding the ordinal with
;; bit 63 set) and an `.idata$7` reference to the library's head symbol. The
;; head's `.idata$2` descriptor names the DLL through a symbol that the
;; library's tail defines in `.idata$7`. A resolver follows head and tail
;; through the same archive's index to obtain the DLL.
(defstruct GnuImportMember
  (plan imports.CoffImportPlan)
  (head String))

(define gnu-sections : (Array String 7)
  (array ".text" ".data" ".bss" ".idata$7" ".idata$5" ".idata$4" ".idata$6"))

(define (in-raw? [raw : (& r (__tl_dyn-array u8))] [s : (& co cor.CoffSection)]) : bool
  (or
    (= s.size 0)
    (and (>= s.offset 0) (<= s.size (- (array-length raw) s.offset)))))

(define (zero-bytes?
  [raw : (& r (__tl_dyn-array u8))]
  [start : i64]
  [end : i64]) : bool
  (for [at (iterator.range start end)]
    (when (!= (array-ref raw at) (cast 0 : u8)) (return false)))
  true)

;; Section `i` has `size` bytes, no line numbers and exactly `count`
;; relocations; when `count` is 1 the row is `kind` at `offset` against
;; primary symbol `target` or `alternate`.
(define (gnu-section?
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [i : i64]
  [size : i64]
  [count : i64]
  [offset : i64]
  [kind : i64]
  [target : i64]
  [alternate : i64]) : bool
  (let
    [s : (& co cor.CoffSection) (& (array-ref o.sections.slots i))]
    (unless
      (and
        (string.eq (& s.name) (& (array-ref gnu-sections i)))
        (= s.size size)
        (= s.relocation-count count)
        (= s.line-count 0)
        (in-raw? raw s))
      (return false))
    (or
      (= count 0)
      (let
        [row : (& co cor.CoffRelocation)
          (& (array-ref o.relocations.slots s.first-relocation))]
        [to (cor.primary-at o row.symbol)]
        (and
          (= row.offset offset)
          (= row.kind kind)
          (or (= to target) (= to alternate)))))))

(define gnu-thunk : (Array i64 8)
  (array 0xff 0x25 0 0 0 0 0x90 0x90))

;; The import name and hint from `.idata$6` (section 6): a u16 hint, the
;; name, its NUL and at most one zero pad byte. Empty on any other shape.
(define (gnu-hint-name
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]) : String
  (let
    [s : (& co cor.CoffSection) (& (array-ref o.sections.slots 6))]
    [end : i64 (+ s.offset 2)]
    (while (and
      (< end (+ s.offset s.size))
      (!= (array-ref raw end) (cast 0 : u8)))
      (+= end 1))
    (if (and
      (> end (+ s.offset 2))
      (< end (+ s.offset s.size))
      (<= (- (+ s.offset s.size) end) 2)
      (zero-bytes? raw end (+ s.offset s.size)))
      (coff.copy-text raw (+ s.offset 2) (- end (+ s.offset 2)) false)
      "")))

(define (gnu-import
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [reject : CoffMember]) : CoffMember
  (unless (= o.sections.len 7) (return reject))
  (let
    [text : (& co cor.CoffSection) (& (array-ref o.sections.slots 0))]
    [code : bool (= text.size 8)]
    [imp : i64
      (if code
        8
        7)]
    [head : i64 (+ imp 1)]
    [named : bool (> (array-ref o.sections.slots 6).size 0)]
    [slot-relocs : i64
      (if named
        1
        0)]
    (unless (= o.symbols.len (+ head 1)) (return reject))
    (for [i (iterator.range 0 7)]
      (unless
        (symbol-is? o i (& (array-ref gnu-sections i)) (+ i 1) 0 3)
        (return reject)))
    (let
      [imp-name (& (array-ref o.symbols.slots imp).name)]
      [imp-size (string.string-length imp-name)]
      [public
        (if (> imp-size 6)
          (string.substring imp-name 6 (- imp-size 6))
          "")]
      (unless
        (and
          (string.is-string-prefix-at imp-name "__imp_" 0)
          (imports.coff-import-valid-name? (& public) true)
          (symbol-is? o imp imp-name 5 0 2)
          (or (not code) (symbol-is? o 7 (& public) 1 0 2))
          (> (string.string-length (& (array-ref o.symbols.slots head).name)) 0)
          (symbol-is? o head (& (array-ref o.symbols.slots head).name) 0 0 2)
          (gnu-section?
            raw
            o
            0
            (if code
              8
              0)
            (if code
              1
              0)
            2
            4
            4
            imp)
          (gnu-section? raw o 1 0 0 0 0 0 0)
          (gnu-section? raw o 2 0 0 0 0 0 0)
          (gnu-section? raw o 3 4 1 0 3 head head)
          (zero-bytes?
            raw
            (array-ref o.sections.slots 3).offset
            (+ (array-ref o.sections.slots 3).offset 4))
          (gnu-section? raw o 4 8 slot-relocs 0 3 6 6)
          (gnu-section? raw o 5 8 slot-relocs 0 3 6 6)
          (gnu-section? raw o 6 (array-ref o.sections.slots 6).size 0 0 0 0 0))
        (return reject))
      (when
        code
        (for [i (iterator.range 0 8)]
          (when
            (!=
              (cast (array-ref raw (+ text.offset i)) : i64)
              (array-ref gnu-thunk i))
            (return reject))))
      (let
        [iat (array-ref o.sections.slots 4).offset]
        [lookup (array-ref o.sections.slots 5).offset]
        [kind : i64
          (if code
            0
            1)]
        (if named
          (let
            [name (gnu-hint-name raw o)]
            [mode (imports.coff-import-name-mode (& public) (& name))]
            (if (and
              (zero-bytes? raw iat (+ iat 8))
              (zero-bytes? raw lookup (+ lookup 8))
              (> (string.string-length (& name)) 0)
              (> mode 0))
              (GnuImport
                (GnuImportMember
                  (imports.CoffImportPlan
                    public
                    name
                    0
                    (le.read-u16 raw (array-ref o.sections.slots 6).offset)
                    kind
                    mode)
                  (string.copy (& (array-ref o.symbols.slots head).name))))
              reject))
          (let
            [ordinal (le.read-u16 raw iat)]
            (if (and
              (> ordinal 0)
              (zero-bytes? raw (+ iat 2) (+ iat 7))
              (= (cast (array-ref raw (+ iat 7)) : i64) 0x80)
              (= (le.read-u32 raw iat) (le.read-u32 raw lookup))
              (= (le.read-u32 raw (+ iat 4)) (le.read-u32 raw (+ lookup 4))))
              (GnuImport
                (GnuImportMember
                  (imports.CoffImportPlan public "" ordinal 0 kind 0)
                  (string.copy (& (array-ref o.symbols.slots head).name))))
              reject)))))))

;; The one symbol of `storage` class 2 defined in (one-based) `section`, or
;; -1 when there is none, several, or another defined external symbol.
(define (only-definition [o : (& co cor.CoffObject)] [section : i64]) : i64
  (let
    [found : i64 -1]
    (for [i (iterator.range 0 o.symbols.len)]
      (let
        [s : (& co cor.CoffSymbol) (& (array-ref o.symbols.slots i))]
        (when
          (and (= s.storage 2) (!= s.section 0))
          (when (or (>= found 0) (!= s.section section)) (return -1))
          (set! found i))))
    found))

;; Every `.idata$` section other than `keep` is empty and relocation-free.
(define (idata-only?
  [o : (& co cor.CoffObject)]
  [keep : (& str)]
  [slots : bool]) : i64
  (let
    [found : i64 -1]
    (for [i (iterator.range 0 o.sections.len)]
      (let
        [s : (& co cor.CoffSection) (& (array-ref o.sections.slots i))]
        (when
          (string.is-string-prefix-at (& s.name) ".idata$" 0)
          (cond
            [(string.eq (& s.name) keep)
              (when (>= found 0) (return -2))
              (set! found i)]
            [(and
                slots
                (or
                  (string.eq (& s.name) ".idata$4")
                  (string.eq (& s.name) ".idata$5"))
                (= s.relocation-count 0)
                (or (= s.size 0) (= s.size 8)))
              unit]
            [(and (not slots) (= s.size 0) (= s.relocation-count 0)) unit]
            [else (return -2)]))))
    found))

;; dlltool's assembled head: a zeroed 20-byte `.idata$2` descriptor defining
;; the library's one external symbol at 0, with image-relative rows at 0, 12
;; and 16; the row at 12 names the undefined DLL-name symbol.
(define (gnu-head
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [reject : CoffMember]) : CoffMember
  (let
    [table (idata-only? o ".idata$2" false)]
    (unless (>= table 0) (return reject))
    (let
      [s : (& co cor.CoffSection) (& (array-ref o.sections.slots table))]
      [label (only-definition o (+ table 1))]
      [name : i64 -1]
      [seen : i64 0]
      (unless
        (and
          (= s.size 20)
          (= s.relocation-count 3)
          (= s.line-count 0)
          (in-raw? raw s)
          (zero-bytes? raw s.offset (+ s.offset 20))
          (>= label 0)
          (= (array-ref o.symbols.slots label).value 0)
          (= (array-ref o.symbols.slots label).aux-count 0))
        (return reject))
      (for [r (iterator.range s.first-relocation (+ s.first-relocation 3))]
        (let
          [row : (& co cor.CoffRelocation)
            (& (array-ref o.relocations.slots r))]
          [bit : i64
            (cond
              [(= row.offset 0) 1]
              [(= row.offset 12) 2]
              [(= row.offset 16) 4]
              [else 8])]
          (unless
            (and (= row.kind 3) (< bit 8) (= (bit-and seen bit) 0))
            (return reject))
          (+= seen bit)
          (when (= row.offset 12) (set! name (cor.primary-at o row.symbol)))))
      (if (and
        (>= name 0)
        (> (string.string-length (& (array-ref o.symbols.slots name).name)) 0)
        (symbol-is? o name (& (array-ref o.symbols.slots name).name) 0 0 2))
        (GnuHead
          (string.copy (& (array-ref o.symbols.slots label).name))
          (string.copy (& (array-ref o.symbols.slots name).name)))
        reject))))

;; dlltool's assembled tail: zeroed 8-byte `.idata$4`/`.idata$5` terminators
;; and the library's one external symbol in a relocation-free `.idata$7`,
;; naming the NUL-terminated DLL basename it starts.
(define (gnu-tail
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [reject : CoffMember]) : CoffMember
  (let
    [names (idata-only? o ".idata$7" true)]
    (unless (>= names 0) (return reject))
    (for [i (iterator.range 0 o.sections.len)]
      (let
        [s : (& co cor.CoffSection) (& (array-ref o.sections.slots i))]
        (unless
          (and
            (in-raw? raw s)
            (or
              (not (string.is-string-prefix-at (& s.name) ".idata$" 0))
              (= i names)
              (zero-bytes? raw s.offset (+ s.offset s.size))))
          (return reject))))
    (let
      [s : (& co cor.CoffSection) (& (array-ref o.sections.slots names))]
      [label (only-definition o (+ names 1))]
      (unless
        (and
          (= s.relocation-count 0)
          (= s.line-count 0)
          (>= label 0)
          (= (array-ref o.symbols.slots label).aux-count 0)
          (>= (array-ref o.symbols.slots label).value 0)
          (< (array-ref o.symbols.slots label).value s.size))
        (return reject))
      (let
        [start (+ s.offset (array-ref o.symbols.slots label).value)]
        [end start]
        (while (and
          (< end (+ s.offset s.size))
          (!= (array-ref raw end) (cast 0 : u8)))
          (+= end 1))
        (if (and (< end (+ s.offset s.size)) (> end start))
          (let
            [spelling (coff.copy-text raw start (- end start) false)]
            (if (imports.coff-import-valid-dll-part? (& spelling))
              (GnuTail
                (string.copy (& (array-ref o.symbols.slots label).name))
                spelling
                (coff.copy-text raw start (- end start) true))
              reject))
          reject)))))

;; Exactly one of the three maintained shapes or the three GNU dlltool shapes;
;; anything else carrying an `.idata$` section is rejected at the first such
;; section header.
(define (long-import
  [raw : (& r (__tl_dyn-array u8))]
  [o : (& co cor.CoffObject)]
  [first : i64]) : CoffMember
  (let
    [at (array-ref o.sections.slots first).header]
    [name (& (array-ref o.sections.slots first).name)]
    (cond
      [(string.eq name ".idata$2")
        (let
          [found (descriptor raw o (Rejected (near-miss) at))]
          (if (rejected? (& found))
            (gnu-head raw o (Rejected (near-miss) at))
            found))]
      [(string.eq name ".idata$5")
        (let
          [found (null-thunk raw o (Rejected (near-miss) at))]
          (if (rejected? (& found))
            (gnu-tail raw o (Rejected (near-miss) at))
            found))]
      [(string.eq name ".idata$4") (gnu-tail raw o (Rejected (near-miss) at))]
      [(string.eq name ".idata$7")
        (let
          [found (gnu-import raw o (Rejected (near-miss) at))]
          (if (rejected? (& found))
            (gnu-tail raw o (Rejected (near-miss) at))
            found))]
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