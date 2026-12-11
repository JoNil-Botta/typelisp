;; Checked, bounded syntax for relocatable AMD64 COFF and Microsoft bigobj
;; objects (#7242). Every count, span and index is checked before it is read;
;; records keep their object-byte offsets as provenance. This module does not
;; resolve symbols, select COMDATs, decide liveness, apply relocations or
;; interpret guard/CRT tables. Short import objects share the first signature
;; and belong to linker_coff_import_reader.
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.byte_buf_core as bytes)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector i64 core) as ints)
(import (vector.vector CoffSection core) as section-vec)
(import (vector.vector CoffSymbol core) as symbol-vec)
(import (vector.vector CoffAuxRecord core) as aux-vec)
(import (vector.vector CoffRelocation core) as relocation-vec)

(defstruct CoffObjectLimits
  (max-input-bytes i64)
  (max-sections i64)
  (max-symbols i64)
  (max-relocations i64)
  (max-name-bytes i64))

(define (default-limits) : CoffObjectLimits
  (CoffObjectLimits 2147483647 1048576 4194304 16777216 4096))

(defenum CoffObjectErrorKind
  (InvalidLimits)
  (InputLimit)
  (SectionLimit)
  (SymbolLimit)
  (RelocationLimit)
  (NameLimit)
  (Truncated)
  (UnsupportedMachine)
  (UnsupportedVersion)
  (BadBigObjUuid)
  (ReservedField)
  (TableExtent)
  (SectionExtent)
  (RelocationExtent)
  (RelocationOverflow)
  (LineNumberExtent)
  (InvalidName)
  (UnterminatedName)
  (SectionIndex)
  (SymbolIndex)
  (AuxiliaryChain))

;; `field` is static text and `offset` an object byte; `section` is the
;; one-based section the failure belongs to, or 0. No hostile bytes are copied.
(defstruct CoffObjectError
  (kind CoffObjectErrorKind)
  (field String)
  (offset i64)
  (section i64))

(defenum CoffFormat
  (Ordinary)
  (BigObj))

;; `offset`/`size` are PointerToRawData/SizeOfRawData as written; the span is
;; checked only for initialized data. `relocations` is the first real row,
;; after an overflow marker, and `first-relocation` its record ordinal.
(defstruct CoffSection
  (name String)
  (header i64)
  (characteristics i64)
  (virtual-size i64)
  (virtual-address i64)
  (offset i64)
  (size i64)
  (relocations i64)
  (relocation-count i64)
  (first-relocation i64)
  (lines i64)
  (line-count i64))

;; `symbol` is a symbol-table slot (it may name an auxiliary slot; see
;; `primary-at`). Equations and addends belong to the relocation owner.
(defstruct CoffRelocation
  (at i64)
  (offset i64)
  (symbol i64)
  (kind i64))

;; `section` is signed for both formats: 0 undefined, -1 absolute, -2 debug,
;; otherwise one-based.
(defstruct CoffSymbol
  (name String)
  (at i64)
  (slot i64)
  (value i64)
  (section i64)
  (type i64)
  (storage i64)
  (aux-count i64)
  (first-aux i64))

;; `number` already includes the bigobj high half.
(defstruct CoffSectionDefinition
  (length i64)
  (relocations i64)
  (lines i64)
  (checksum i64)
  (number i64)
  (selection i64))

;; File-name, function and other auxiliary bytes stay in the object at the
;; record's offset; their consumers decode them.
(defenum CoffAux
  (SectionDefinition CoffSectionDefinition)
  (WeakExternal i64 i64)
  (File)
  (Opaque))

(defstruct CoffAuxRecord
  (primary i64)
  (slot i64)
  (at i64)
  (aux CoffAux))

;; `headers` is the file-header size; the section table follows it. `slots`
;; maps every symbol-table slot to its primary symbol ordinal, or to
;; `-1 - primary` for the auxiliary slots of that primary. `feat00` is the
;; value of the first absolute `@feat.00` symbol (ordinal `feat00-symbol`), or
;; -1 when there is none.
(defstruct CoffObject
  (format CoffFormat)
  (headers i64)
  (machine i64)
  (timestamp i64)
  (characteristics i64)
  (symbol-table i64)
  (symbol-width i64)
  (slot-count i64)
  (strings i64)
  (string-size i64)
  (sections section-vec.Vec)
  (symbols symbol-vec.Vec)
  (auxiliary aux-vec.Vec)
  (relocations relocation-vec.Vec)
  (slots ints.Vec)
  (feat00 i64)
  (feat00-symbol i64))

;; An object with no sections or symbols, for fixtures that need a record.
(define (empty-object) : CoffObject
  (CoffObject
    (Ordinary)
    20
    0x8664
    0
    0
    0
    18
    0
    0
    0
    (section-vec.new)
    (symbol-vec.new)
    (aux-vec.new)
    (relocation-vec.new)
    (ints.new)
    -1
    -1))

(defenum CoffInput
  (:must-use)
  (Object CoffObject)
  (ShortImport)
  (Failed CoffObjectError))

(defenum NameRead
  (Name String)
  (Bad CoffObjectError))

(define (error-message [kind : (& CoffObjectErrorKind)]) : String
  (match kind
    [(InvalidLimits) "invalid COFF reader limits"]
    [(InputLimit) "COFF object exceeds the input limit"]
    [(SectionLimit) "COFF object exceeds the section limit"]
    [(SymbolLimit) "unsupported COFF section or symbol count"]
    [(RelocationLimit) "COFF relocation budget exceeded"]
    [(NameLimit) "COFF name exceeds its limit"]
    [(Truncated) "truncated COFF header"]
    [(UnsupportedMachine) "not an AMD64 COFF object"]
    [(UnsupportedVersion) "unsupported COFF object version"]
    [(BadBigObjUuid) "bad bigobj class ID"]
    [(ReservedField) "nonzero reserved COFF header field"]
    [(TableExtent) "invalid AMD64 COFF tables"]
    [(SectionExtent) "unsupported COFF section or invalid extent"]
    [(RelocationExtent) "bad COFF relocation extent"]
    [(RelocationOverflow) "bad COFF relocation overflow marker"]
    [(LineNumberExtent) "bad COFF line-number extent"]
    [(InvalidName) "invalid COFF name"]
    [(UnterminatedName) "unterminated COFF name"]
    [(SectionIndex) "invalid COFF section index"]
    [(SymbolIndex) "invalid COFF symbol index"]
    [(AuxiliaryChain) "invalid COFF auxiliary record"]))

(define (describe [e : (& CoffObjectError)]) : String
  (cat.str-cat
    (error-message (& e.kind))
    " ("
    (string.copy (& e.field))
    (if (> e.section 0)
      (cat.str-cat " of section " (string.int->string e.section))
      "")
    ") at object byte "
    (string.int->string e.offset)))

(define (failed
  [kind : CoffObjectErrorKind]
  [field : String]
  [offset : i64]
  [section : i64]) : CoffInput
  (Failed (CoffObjectError kind field offset section)))

(define (bad
  [kind : CoffObjectErrorKind]
  [field : String]
  [offset : i64]
  [section : i64]) : NameRead
  (Bad (CoffObjectError kind field offset section)))

(define (limits-valid? [limits : (& CoffObjectLimits)]) : bool
  (and
    (>= limits.max-input-bytes 0)
    (<= limits.max-input-bytes 2147483647)
    (>= limits.max-sections 0)
    (<= limits.max-sections 2147483647)
    (>= limits.max-symbols 0)
    (<= limits.max-symbols 2147483647)
    (>= limits.max-relocations 0)
    (<= limits.max-relocations 2147483647)
    (>= limits.max-name-bytes 0)
    (<= limits.max-name-bytes 65536)))

;; The primary symbol ordinal of `slot`, or -1 for an auxiliary or absent slot.
(define (primary-at [o : (& CoffObject)] [slot : i64]) : i64
  (if (and (>= slot 0) (< slot o.slots.len))
    (let
      [p (array-ref o.slots.slots slot)]
      (if (>= p 0)
        p
        -1))
    -1))

;; The primary symbol that owns `slot`, auxiliary or not. `slot` must be a
;; checked symbol-table slot.
(define (slot-symbol [o : (& CoffObject)] [slot : i64]) : (& CoffSymbol)
  (let
    [p (array-ref o.slots.slots slot)]
    (&
      (array-ref
        o.symbols.slots
        (if (>= p 0)
          p
          (- -1 p))))))

;; The section definition after section symbol `symbol`, if it has one.
(define (section-definition [o : (& co CoffObject)] [symbol : i64]) : CoffSectionDefinition
  (let
    [sym : (& co CoffSymbol) (& (array-ref o.symbols.slots symbol))]
    (if (= sym.aux-count 0)
      (CoffSectionDefinition 0 0 0 0 0 -1)
      (match (array-ref o.auxiliary.slots sym.first-aux).aux
        [(SectionDefinition d) d]
        [_ (CoffSectionDefinition 0 0 0 0 0 -1)]))))

;; Bigobj UUID 5A4ABED1-C7A1-BADA-AF20-FAF66AA4DCB8 in file order.
(define (bigobj-uuid-byte [i : i64]) : i64
  (let
    [magic : (Array u8 16)
      (array
        0xc7
        0xa1
        0xba
        0xd1
        0xee
        0xba
        0xa9
        0x4b
        0xaf
        0x20
        0xfa
        0xf6
        0x6a
        0xa4
        0xdc
        0xb8)]
    (cast (array-ref magic i) : i64)))

(define (copy-name
  [data : (& d (__tl_dyn-array u8))]
  [start : i64]
  [size : i64]) : String
  (let
    [out : bytes.ByteBufBuilder (bytes.byte-buf-builder-with-capacity size)]
    (for [at (iterator.range start (+ start size))]
      (bytes.byte-buf-builder-push (&mut out) (array-ref data at)))
    (bytes.byte-buf-builder-to-string (& out))))

(define (inline-name [data : (& d (__tl_dyn-array u8))] [at : i64]) : String
  (let
    [end at]
    (while (and (< end (+ at 8)) (!= (le.byte-le-at data end) 0))
      (+= end 1))
    (copy-name data at (- end at))))

;; A NUL-terminated string-table entry at `offset` from the table start.
(define (table-name
  [data : (& d (__tl_dyn-array u8))]
  [strings : i64]
  [string-size : i64]
  [offset : i64]
  [limits : (& CoffObjectLimits)]
  [field : String]
  [at : i64]
  [section : i64]) : NameRead
  (when
    (or (= strings 0) (< offset 4) (>= offset string-size))
    (return (bad (InvalidName) field at section)))
  (let
    [start (+ strings offset)]
    [end (+ strings string-size)]
    [i start]
    (while (and (< i end) (!= (le.byte-le-at data i) 0))
      (when
        (>= (- i start) limits.max-name-bytes)
        (return (bad (NameLimit) field at section)))
      (+= i 1))
    (when (= i end) (return (bad (UnterminatedName) field at section)))
    (Name (copy-name data start (- i start)))))

(define (base64-digit [c : i64]) : i64
  (cond
    [(and (>= c 65) (<= c 90)) (- c 65)]
    [(and (>= c 97) (<= c 122)) (+ 26 (- c 97))]
    [(and (>= c 48) (<= c 57)) (+ 52 (- c 48))]
    [(= c 43) 62]
    [(= c 47) 63]
    [else -1]))

;; `/decimal` and LLVM's `//base64` long section names; otherwise inline.
(define (section-name
  [data : (& d (__tl_dyn-array u8))]
  [h : i64]
  [strings : i64]
  [string-size : i64]
  [limits : (& CoffObjectLimits)]
  [section : i64]) : NameRead
  (unless (= (le.byte-le-at data h) 47) (return (Name (inline-name data h))))
  (let
    [offset : i64 0]
    (if (= (le.byte-le-at data (+ h 1)) 47)
      (for [j (iterator.range (+ h 2) (+ h 8))]
        (let
          [d (base64-digit (le.byte-le-at data j))]
          (when (< d 0) (return (bad (InvalidName) "Name" h section)))
          (set! offset (+ (* offset 64) d))))
      (let
        [digits : i64 0]
        (for [j (iterator.range (+ h 1) (+ h 8))]
          (let
            [c (le.byte-le-at data j)]
            (when (= c 0) (break))
            (when
              (or (< c 48) (> c 57))
              (return (bad (InvalidName) "Name" h section)))
            (+= digits 1)
            (set! offset (+ (* offset 10) (- c 48)))))
        (when (= digits 0) (return (bad (InvalidName) "Name" h section)))))
    (table-name data strings string-size offset limits "Name" h section)))

(define (symbol-name
  [data : (& d (__tl_dyn-array u8))]
  [s : i64]
  [strings : i64]
  [string-size : i64]
  [limits : (& CoffObjectLimits)]) : NameRead
  (if (= (le.read-u32 data s) 0)
    (table-name
      data
      strings
      string-size
      (le.read-u32 data (+ s 4))
      limits
      "symbol Name"
      s
      0)
    (Name (inline-name data s))))

(define (signed [value : i64] [bits : i64]) : i64
  (if (>= value (shl 1 (- bits 1)))
    (- value (shl 1 bits))
    value))

;; An ordinary symbol's 16-bit SectionNumber is unsigned, so a /Gy or
;; -ffunction-sections object may name sections past 0x7FFF: 0xFFFF is
;; absolute (-1), 0xFFFE debug (-2), and 0xFF00-0xFFFD are reserved (-3,
;; which `read` rejects).
(define (ordinary-section-number [raw : i64]) : i64
  (cond [(= raw 0xffff) -1] [(= raw 0xfffe) -2] [(>= raw 0xff00) -3] [else raw]))

;; Reserved COMDAT selections (above 7), weak-external tags that name an
;; auxiliary slot, and associative parents that name their own section or
;; close a cycle are impossible. A negative `offset` means none was found.
(define (association-error
  [symbols : (& symbol-vec.Vec)]
  [auxiliary : (& a aux-vec.Vec)]
  [slots : (& ints.Vec)]
  [nsec : i64]) : CoffObjectError
  (let
    [parent (__tl_make-array i64 (+ nsec 1))]
    [where (__tl_make-array i64 (+ nsec 1))]
    [state (__tl_make-array i64 (+ nsec 1))]
    (for [i (iterator.range 0 auxiliary.len)]
      (let
        [r : (& a CoffAuxRecord) (& (array-ref auxiliary.slots i))]
        [section (array-ref symbols.slots r.primary).section]
        (match (& r.aux)
          [(SectionDefinition d)
            (when
              (> d.selection 7)
              (return
                (CoffObjectError
                  (ReservedField)
                  "Selection"
                  (+ r.at 14)
                  section)))
            (when
              (= d.selection 5)
              (when
                (= d.number section)
                (return
                  (CoffObjectError
                    (AuxiliaryChain)
                    "associated section"
                    (+ r.at 12)
                    section)))
              (set! (array-ref parent section) d.number)
              (set! (array-ref where section) (+ r.at 12)))]
          [(WeakExternal tag _)
            (when
              (< (array-ref slots.slots tag) 0)
              (return (CoffObjectError (SymbolIndex) "TagIndex" r.at section)))]
          [_ unit])))
    ;; 0 unvisited, 1 on the current parent chain, 2 known to end.
    (for [start (iterator.range 1 (+ nsec 1))]
      (let
        [at start]
        (while (and (> at 0) (= (array-ref state at) 0))
          (set! (array-ref state at) 1)
          (set! at (array-ref parent at)))
        (when
          (and (> at 0) (= (array-ref state at) 1))
          (return
            (CoffObjectError
              (AuxiliaryChain)
              "associated section"
              (array-ref where at)
              at)))
        (set! at start)
        (while (and (> at 0) (= (array-ref state at) 1))
          (set! (array-ref state at) 2)
          (set! at (array-ref parent at)))))
    (CoffObjectError (AuxiliaryChain) "" -1 0)))

;; Classifies `data` by its full signature and, for an ordinary or bigobj
;; AMD64 object, returns its checked records.
(define (read
  [data : (& d (__tl_dyn-array u8))]
  [limits : (& CoffObjectLimits)]) : CoffInput
  (let
    [n : i64 (array-length data)]
    (unless
      (limits-valid? limits)
      (return (failed (InvalidLimits) "limits" 0 0)))
    (when
      (> n limits.max-input-bytes)
      (return (failed (InputLimit) "object" 0 0)))
    (when (< n 20) (return (failed (Truncated) "header" n 0)))
    (let
      [sig1 (le.read-u16 data 0)]
      [big (= sig1 0)]
      (unless
        (or big (= sig1 0x8664))
        (return (failed (UnsupportedMachine) "Machine" 0 0)))
      (when
        big
        (unless
          (= (le.read-u16 data 2) 0xffff)
          (return (failed (UnsupportedMachine) "Machine" 0 0)))
        (let
          [version (le.read-u16 data 4)]
          (when (= version 0) (return (ShortImport)))
          (when
            (< version 2)
            (return (failed (UnsupportedVersion) "Version" 4 0)))
          (when (< n 56) (return (failed (Truncated) "bigobj header" n 0)))
          (for [i (iterator.range 0 16)]
            (unless
              (= (le.byte-le-at data (+ 12 i)) (bigobj-uuid-byte i))
              (return (failed (BadBigObjUuid) "ClassID" (+ 12 i) 0))))
          (unless
            (= (le.read-u16 data 6) 0x8664)
            (return (failed (UnsupportedMachine) "Machine" 6 0)))
          (for [at (array (cast 28 : i64) 32 36 40)]
            (unless
              (= (le.read-u32 data at) 0)
              (return (failed (ReservedField) "bigobj reserved" at 0))))))
      (when
        (and (not big) (!= (le.read-u16 data 16) 0))
        (return (failed (ReservedField) "SizeOfOptionalHeader" 16 0)))
      (let
        [header : i64
          (if big
            56
            20)]
        [width : i64
          (if big
            20
            18)]
        [nsec : i64
          (if big
            (le.read-u32 data 44)
            (le.read-u16 data 2))]
        [symtab : i64
          (le.read-u32
            data
            (if big
              48
              8))]
        [nsym : i64
          (le.read-u32
            data
            (if big
              52
              12))]
        [tables (+ header (* nsec 40))]
        [strings : i64 0]
        [string-size : i64 0]
        [name-budget : i64 (+ 65536 (* 4 n))]
        (when
          (> nsec limits.max-sections)
          (return
            (failed
              (SectionLimit)
              "NumberOfSections"
              (if big
                44
                2)
              0)))
        (when
          (> nsym limits.max-symbols)
          (return
            (failed
              (SymbolLimit)
              "NumberOfSymbols"
              (if big
                52
                12)
              0)))
        (unless
          (reader.range-present? n header (* nsec 40))
          (return (failed (TableExtent) "section table" header 0)))
        (if (= symtab 0)
          (unless
            (= nsym 0)
            (return (failed (TableExtent) "PointerToSymbolTable" header 0)))
          (begin
            (unless
              (and
                (>= symtab tables)
                (reader.range-present? n symtab (+ (* nsym width) 4)))
              (return (failed (TableExtent) "symbol table" symtab 0)))
            (set! strings (+ symtab (* nsym width)))
            ;; llvm-cvtres writes an empty string table's size as 0; LLVM's
            ;; reader, like lld-link, takes it as the 4-byte size field alone.
            (set! string-size (le.read-u32 data strings))
            (when (= string-size 0) (set! string-size 4))
            (unless
              (and
                (>= string-size 4)
                (reader.range-present? n strings string-size))
              (return (failed (TableExtent) "string table" strings 0)))))
        (let
          [sections (section-vec.with-capacity nsec)]
          [relocations (relocation-vec.new)]
          (for [i (iterator.range 0 nsec)]
            (let
              [h (+ header (* i 40))]
              [index (+ i 1)]
              [name
                (match (section-name data h strings string-size limits index)
                  [(Name text) text]
                  [(Bad e) (return (Failed e))])]
              [flags (le.read-u32 data (+ h 36))]
              [size (le.read-u32 data (+ h 16))]
              [offset (le.read-u32 data (+ h 20))]
              [rows (le.read-u32 data (+ h 24))]
              [lines (le.read-u32 data (+ h 28))]
              [count (le.read-u16 data (+ h 32))]
              [line-count (le.read-u16 data (+ h 34))]
              (set! name-budget (- name-budget (string.string-length (& name))))
              (when
                (< name-budget 0)
                (return (failed (NameLimit) "section names" h index)))
              (when
                (and
                  (= (bit-and flags 0x80) 0)
                  (> size 0)
                  (or
                    (< offset tables)
                    (not (reader.range-present? n offset size))))
                (return
                  (failed (SectionExtent) "PointerToRawData" (+ h 20) index)))
              (when
                (!= (bit-and flags 0x01000000) 0)
                (unless
                  (and
                    (= count 0xffff)
                    (reader.range-present? n rows 10)
                    (= (le.read-u32 data (+ rows 4)) 0)
                    (= (le.read-u16 data (+ rows 8)) 0)
                    (>= (- (le.read-u32 data rows) 1) 0xffff))
                  (return
                    (failed
                      (RelocationOverflow)
                      "relocation overflow"
                      rows
                      index)))
                (set! count (- (le.read-u32 data rows) 1))
                (+= rows 10))
              (when
                (> (+ relocations.len count) limits.max-relocations)
                (return
                  (failed
                    (RelocationLimit)
                    "NumberOfRelocations"
                    (+ h 32)
                    index)))
              (unless
                (or
                  (= count 0)
                  (and
                    (>= rows tables)
                    (reader.range-present? n rows (* count 10))))
                (return
                  (failed
                    (RelocationExtent)
                    "PointerToRelocations"
                    (+ h 24)
                    index)))
              (unless
                (or
                  (= line-count 0)
                  (reader.range-present? n lines (* line-count 6)))
                (return
                  (failed
                    (LineNumberExtent)
                    "PointerToLinenumbers"
                    (+ h 28)
                    index)))
              (let
                [first relocations.len]
                (for [r (iterator.range 0 count)]
                  (let
                    [row (+ rows (* r 10))]
                    [symbol (le.read-u32 data (+ row 4))]
                    (when
                      (>= symbol nsym)
                      (return
                        (failed
                          (SymbolIndex)
                          "relocation symbol"
                          (+ row 4)
                          index)))
                    (relocation-vec.push-ref!
                      (&mut relocations)
                      (CoffRelocation
                        row
                        (le.read-u32 data row)
                        symbol
                        (le.read-u16 data (+ row 8))))))
                (section-vec.push-ref!
                  (&mut sections)
                  (CoffSection
                    name
                    h
                    flags
                    (le.read-u32 data (+ h 8))
                    (le.read-u32 data (+ h 12))
                    offset
                    size
                    rows
                    count
                    first
                    lines
                    line-count)))))
          (let
            [symbols (symbol-vec.new)]
            [auxiliary (aux-vec.new)]
            [slots (ints.with-capacity nsym)]
            [feat00 : i64 -1]
            [feat00-symbol : i64 -1]
            [i : i64 0]
            (while (< i nsym)
              (let
                [s (+ symtab (* i width))]
                [name
                  (match (symbol-name data s strings string-size limits)
                    [(Name text) text]
                    [(Bad e) (return (Failed e))])]
                [section
                  (if big
                    (signed (le.read-u32 data (+ s 12)) 32)
                    (ordinary-section-number (le.read-u16 data (+ s 12))))]
                [type
                  (le.read-u16
                    data
                    (+
                      s
                      (if big
                        16
                        14)))]
                [storage
                  (le.byte-le-at
                    data
                    (+
                      s
                      (if big
                        18
                        16)))]
                [aux-at
                  (+
                    s
                    (if big
                      19
                      17))]
                [aux (le.byte-le-at data aux-at)]
                [ordinal symbols.len]
                (set!
                  name-budget
                  (- name-budget (string.string-length (& name))))
                (when
                  (< name-budget 0)
                  (return (failed (NameLimit) "symbol names" s 0)))
                (when
                  (or (< section -2) (> section nsec))
                  (return (failed (SectionIndex) "SectionNumber" (+ s 12) 0)))
                (when
                  (>= (+ i aux) nsym)
                  (return
                    (failed (AuxiliaryChain) "NumberOfAuxSymbols" aux-at 0)))
                (when
                  (and
                    (< feat00 0)
                    (= section -1)
                    (string.eq (& name) "@feat.00"))
                  (set! feat00 (le.read-u32 data (+ s 8)))
                  (set! feat00-symbol ordinal))
                (ints.push-ref! (&mut slots) ordinal)
                (for [k (iterator.range 1 (+ aux 1))]
                  (let
                    [at (+ s (* k width))]
                    [record
                      (cond
                        [(= storage 103) (File)]
                        [(and (= k 1) (= storage 3) (= type 0) (> section 0))
                          (let
                            [number
                              (bit-or
                                (le.read-u16 data (+ at 12))
                                (if big
                                  (shl (le.read-u16 data (+ at 16)) 16)
                                  0))]
                            [selection (le.byte-le-at data (+ at 14))]
                            (when
                              (and
                                (= selection 5)
                                (or (< number 1) (> number nsec)))
                              (return
                                (failed
                                  (SectionIndex)
                                  "associated section"
                                  (+ at 12)
                                  section)))
                            (SectionDefinition
                              (CoffSectionDefinition
                                (le.read-u32 data at)
                                (le.read-u16 data (+ at 4))
                                (le.read-u16 data (+ at 6))
                                (le.read-u32 data (+ at 8))
                                number
                                selection)))]
                        [(and (= k 1) (= storage 105))
                          (let
                            [tag (le.read-u32 data at)]
                            (when
                              (>= tag nsym)
                              (return (failed (SymbolIndex) "TagIndex" at 0)))
                            (WeakExternal tag (le.read-u32 data (+ at 4))))]
                        [else (Opaque)])]
                    (ints.push-ref! (&mut slots) (- -1 ordinal))
                    (aux-vec.push-ref!
                      (&mut auxiliary)
                      (CoffAuxRecord ordinal (+ i k) at record))))
                (symbol-vec.push-ref!
                  (&mut symbols)
                  (CoffSymbol
                    name
                    s
                    i
                    (le.read-u32 data (+ s 8))
                    section
                    type
                    storage
                    aux
                    (- auxiliary.len aux)))
                (+= i (+ aux 1))))
            (let
              [bad (association-error (& symbols) (& auxiliary) (& slots) nsec)]
              (when (>= bad.offset 0) (return (Failed bad))))
            (Object
              (CoffObject
                (if big
                  (BigObj)
                  (Ordinary))
                header
                0x8664
                (le.read-u32
                  data
                  (if big
                    8
                    4))
                (if big
                  0
                  (le.read-u16 data 18))
                symtab
                width
                nsym
                strings
                string-size
                sections
                symbols
                auxiliary
                relocations
                slots
                feat00
                feat00-symbol))))))))