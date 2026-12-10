;; compiler_object.tl - Section roles and specs, and structured data records.
(import stdlib.iterator)
(import stdlib.string)
(import compiler_owned_view as owned_view)

;; Lowering asks the target for one of these four semantic roles.
(defenum CompilerObjectSectionKind
  (Text)
  (Data)
  (Rodata)
  (Bss))

;; IDs are assigned by the image producer. Sorting a section never changes
;; the ID recorded by a symbol or a relocation.
(defstruct CompilerObjectSectionId
  (value i64))

(defenum CompilerObjectSectionFormat
  (Elf i64 i64)
  (Coff i64))

(defenum CompilerObjectSectionStorage
  (Initialized)
  (ZeroFill i64))

(defstruct CompilerObjectSectionSpec
  (id CompilerObjectSectionId)
  (order i64)
  (name String)
  (align i64)
  (storage CompilerObjectSectionStorage)
  (format CompilerObjectSectionFormat))

(define text-id : CompilerObjectSectionId
  (CompilerObjectSectionId 0))
(define data-id : CompilerObjectSectionId
  (CompilerObjectSectionId 1))
(define rodata-id : CompilerObjectSectionId
  (CompilerObjectSectionId 2))
(define bss-id : CompilerObjectSectionId
  (CompilerObjectSectionId 3))

(define (compiler-object-role-id [role : CompilerObjectSectionKind]) : CompilerObjectSectionId
  (match role
    [(Text) text-id]
    [(Data) data-id]
    [(Rodata) rodata-id]
    [(Bss) bss-id]))

;; `String` records have an object-format backing contract distinct from the
;; language-level String/Str contract: their physical payload is the explicit
;; string bytes followed by exactly one zero byte.  The byte is part of object
;; layout only and does not make one-past-length reads or C-string conversion
;; valid in source programs.
(defenum CompilerObjectDataRecord
  (Label String)
  (Align i64)
  (Bytes String)
  (String String)
  (F64 u64)
  (F32 u64)
  (I64 i64)
  (Zero i64)
  (SymbolAddress String)
  (SymbolRva32 String))

;; Canonical physical end offset for data records.  Serializers retain their
;; target-specific section validation, but must use this walk for record extent
;; so labels, symbols, and relocation sites cannot drift between sinks.
(define (compiler-object-data-record-end-offset
  [record : (& CompilerObjectDataRecord)]
  [offset : i64]) : i64
  (match record
    [(Label _) offset]
    [(Align align)
      (if (<= align 1)
        offset
        (let
          [rem : i64 (% offset align)]
          (if (= rem 0)
            offset
            (+ offset (- align rem)))))]
    [(Bytes bytes) (+ offset (string.string-length bytes))]
    [(String text) (+ offset (+ (string.string-length text) 1))]
    [(or (F64 _) (I64 _) (SymbolAddress _)) (+ offset 8)]
    [(Zero count) (+ offset count)]
    [(or (F32 _) (SymbolRva32 _)) (+ offset 4)]))

(defstruct CompilerObjectDataRecordList
  (slots (__tl_dyn-array CompilerObjectDataRecord))
  (len i64))

(defstruct CompilerObjectDataRecordBuilder
  (slots (__tl_dyn-array CompilerObjectDataRecord))
  (count i64))

(define (compiler-object-builder-capacity [capacity : i64]) : i64
  (if (< capacity 1)
    1
    capacity))

(define (compiler-object-data-record-builder-with-capacity [capacity : i64]) : CompilerObjectDataRecordBuilder
  (CompilerObjectDataRecordBuilder
    (__tl_make-array
      CompilerObjectDataRecord
      (compiler-object-builder-capacity capacity))
    0))

(define (compiler-object-data-record-builder-copy-range!
  [dst : (&mut dst (__tl_dyn-array CompilerObjectDataRecord))]
  [src : (__tl_dyn-array CompilerObjectDataRecord)]
  [count : i64]) : unit
  (for [index (iterator.range 0 count)]
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))))

(define (compiler-object-data-record-builder-grow
  [builder : CompilerObjectDataRecordBuilder]) : CompilerObjectDataRecordBuilder
  (let
    [count : i64 builder.count]
    [slots : (__tl_dyn-array CompilerObjectDataRecord) builder.slots]
    [bigger : (__tl_dyn-array CompilerObjectDataRecord)
      (__tl_make-array CompilerObjectDataRecord (* (array-length slots) 2))]
    (compiler-object-data-record-builder-copy-range! (&mut bigger) slots count)
    (CompilerObjectDataRecordBuilder bigger count)))

(define (compiler-object-data-record-builder-push
  [builder : CompilerObjectDataRecordBuilder]
  [record : CompilerObjectDataRecord]) : CompilerObjectDataRecordBuilder
  (if (< builder.count (array-length builder.slots))
    (let
      [slots : (__tl_dyn-array CompilerObjectDataRecord) builder.slots]
      [count : i64 builder.count]
      (set! (array-ref slots count) record)
      (CompilerObjectDataRecordBuilder slots (+ count 1)))
    (compiler-object-data-record-builder-push
      (compiler-object-data-record-builder-grow builder)
      record)))

(define (compiler-object-data-record-builder-finish
  [builder : CompilerObjectDataRecordBuilder]) : CompilerObjectDataRecordList
  (CompilerObjectDataRecordList builder.slots builder.count))

(define (compiler-object-data-record-list-count
  [records : (& records CompilerObjectDataRecordList)]) : i64
  records.len)

(define (compiler-object-data-record-list-ref
  [records : (& records CompilerObjectDataRecordList)]
  [index : i64]) : CompilerObjectDataRecord
  (owned_view.compiler-owned-reference-shared-view
    (& (array-ref records.slots index))))