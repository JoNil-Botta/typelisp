;; Test/oracle-only stable projection of linker_coff_object_reader records.
;; Validated names cannot contain tabs or newlines, and no line carries a file
;; offset, so an ordinary object and its bigobj form project identically.
;; tools/pe-static-oracle compares these lines with llvm-readobj.
(import linker_coff_object_reader as cor)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.text_buf as text)

(define (error-text [kind : (& cor.CoffObjectErrorKind)]) : String
  (match kind
    [(InvalidLimits) "invalid-limits"]
    [(InputLimit) "input-limit"]
    [(SectionLimit) "section-limit"]
    [(SymbolLimit) "symbol-limit"]
    [(RelocationLimit) "relocation-limit"]
    [(NameLimit) "name-limit"]
    [(Truncated) "truncated"]
    [(UnsupportedMachine) "unsupported-machine"]
    [(UnsupportedVersion) "unsupported-version"]
    [(BadBigObjUuid) "bad-bigobj-uuid"]
    [(ReservedField) "reserved-field"]
    [(TableExtent) "table-extent"]
    [(SectionExtent) "section-extent"]
    [(RelocationExtent) "relocation-extent"]
    [(RelocationOverflow) "relocation-overflow"]
    [(LineNumberExtent) "line-number-extent"]
    [(InvalidName) "invalid-name"]
    [(UnterminatedName) "unterminated-name"]
    [(SectionIndex) "section-index"]
    [(SymbolIndex) "symbol-index"]
    [(AuxiliaryChain) "auxiliary-chain"]))

(define (shape [o : (& o cor.CoffObject)]) : String
  (let
    [out : text.TextBuf (text.empty)]
    (for [i (iterator.range 0 o.sections.len)]
      (let
        [s : (& o cor.CoffSection) (& (array-ref o.sections.slots i))]
        (text.append!
          out
          (format.format
            "S\t{}\t{}\t{}\t{}\t{}\n"
            s.name
            s.characteristics
            s.size
            s.relocation-count
            s.line-count))
        (for [r
          (iterator.range
            s.first-relocation
            (+ s.first-relocation s.relocation-count))]
          (let
            [rel : (& o cor.CoffRelocation)
              (& (array-ref o.relocations.slots r))]
            (text.append!
              out
              (format.format "R\t{}\t{}\t{}\n" rel.offset rel.symbol rel.kind))))))
    (for [i (iterator.range 0 o.symbols.len)]
      (let
        [s : (& o cor.CoffSymbol) (& (array-ref o.symbols.slots i))]
        (text.append!
          out
          (format.format
            "Y\t{}\t{}\t{}\t{}\t{}\t{}\t{}\n"
            s.name
            s.slot
            s.value
            s.section
            s.type
            s.storage
            s.aux-count))
        (for [k (iterator.range s.first-aux (+ s.first-aux s.aux-count))]
          (text.append!
            out
            (match (array-ref o.auxiliary.slots k).aux
              [(SectionDefinition d)
                (format.format
                  "A\tsection\t{}\t{}\t{}\t{}\t{}\t{}\n"
                  d.length
                  d.relocations
                  d.lines
                  d.checksum
                  d.number
                  d.selection)]
              [(WeakExternal tag flags)
                (format.format "A\tweak\t{}\t{}\n" tag flags)]
              [(File) "A\tfile\n"]
              [(Opaque) "A\topaque\n"])))))
    (for [i (iterator.range 0 o.slots.len)]
      (text.append! out (format.format "M\t{}\t{}\n" i (cor.primary-at o i))))
    (text.append! out (format.format "F\t{}\t{}\n" o.feat00 o.feat00-symbol))
    (text.render out)))

;; `ok` plus the records, or the stable failure kind, byte and section.
(define (outcome [result : (& r cor.CoffInput)]) : String
  (match result
    [(Object o) (cat.str-cat "ok\n" (shape o))]
    [(ShortImport) "short-import"]
    [(Failed e)
      (format.format "{}@{}#{}" (error-text (& e.kind)) e.offset e.section)]))