;; Lay out the final assembler's sections and relocations in one TLCI code
;; region. The loader fills callback slots and rebases absolute data pointers.
(import compiler_owned_view as owned_view)
(import stdlib.iterator)
(import stdlib.byte_buf_core)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import compiler_backend_runtime_windows as runtime_windows)
(import compiler_linux_asm_reader as reader)
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_resolve as resolve)
(import compiler_linux_asm_symbols as sym)
(import compiler_object_layout as layout)
(import tlci_core)

(defstruct CompilerTlciNativeLayout
  (bytes (__tl_dyn-array u8))
  (size i64)
  (bss-size i64)
  (import-names (__tl_dyn-array String))
  (import-offsets (__tl_dyn-array i64))
  (import-count i64)
  (fixup-offsets (__tl_dyn-array i64))
  (fixup-count i64)
  (section-bases (__tl_dyn-array i64)))

(defenum ResultCompilerTlciNativeLayout
  (Ok CompilerTlciNativeLayout)
  (Err String))

(defstruct CompilerTlciNativeAssembly
  (image asm.Image)
  (values resolve.Values))

(defenum ResultCompilerTlciNativeAssembly
  (Ok CompilerTlciNativeAssembly)
  (Err String))

(define compiler-tlci-native-import-cap : i64
  256)

(define (compiler-tlci-native-prefix?
  [text : (& text str)]
  [prefix : (& prefix str)]) : bool
  (let
    [text-len : i64 (string.string-length text)]
    [prefix-len : i64 (string.string-length prefix)]
    (and
      (>= text-len prefix-len)
      (string.eq (string.substring text 0 prefix-len) prefix))))

(define (compiler-tlci-native-section-kind [name : (& str)]) : i64
  (cond
    [(or
        (string.eq name ".text")
        (compiler-tlci-native-prefix? name ".text.")
        (compiler-tlci-native-prefix? name ".text$"))
      0]
    [(or
        (string.eq name ".rodata")
        (compiler-tlci-native-prefix? name ".rodata.")
        (string.eq name ".rdata")
        (compiler-tlci-native-prefix? name ".rdata.")
        (compiler-tlci-native-prefix? name ".rdata$"))
      1]
    [(or
        (string.eq name ".data")
        (compiler-tlci-native-prefix? name ".data.")
        (compiler-tlci-native-prefix? name ".data$"))
      2]
    [(or
        (string.eq name ".bss")
        (compiler-tlci-native-prefix? name ".bss.")
        (compiler-tlci-native-prefix? name ".bss$"))
      3]
    [else -1]))

(define (compiler-tlci-native-assemble
  [source : (& str)]
  [windows-target : bool]) : ResultCompilerTlciNativeAssembly
  (let
    [parser
      (if windows-target
        (reader.new-windows-reader)
        (reader.new-reader))]
    (try (reader.parse-final! (&mut parser) source))
    ;; Win64 prologues call the runtime stack probe. In a mapped image the
    ;; probe lives in text so it needs no host callback slot.
    (when
      (and
        windows-target
        (>= (sym.lookup (& parser.image.table) "__chkstk") 0)
        (not (reader.defined? (& parser) "__chkstk")))
      (try
        (reader.parse-final!
          (&mut parser)
          (&
            (str_cat.str-cat
              "\n.text\n"
              (runtime_windows.compiler-backend-runtime-windows-stack-probe))))))
    ;; With no external linker, give global commons a concrete BSS position.
    ;; The reader already normalizes their size and alignment for ELF/COFF.
    (for [id (iterator.range 0 parser.image.table.entries.len)]
      (let
        [align (array-ref parser.image.table.entries.slots id).common-align]
        (when
          (and
            (> align 0)
            (not (array-ref parser.image.table.entries.slots id).is-alias))
          (let
            [size (array-ref parser.image.table.entries.slots id).size.constant]
            (try (asm.reserve-bss! (&mut parser.image) id size align))
            (set!
              (array-ref parser.image.table.entries.slots id).common-align
              0)))))
    (for [id (iterator.range 0 parser.image.items.len)]
      (try
        (asm.relax!
          (&mut (array-ref parser.image.items.slots id))
          id
          (& parser.image.table))))
    (let
      [values (try (resolve.resolve-all (& parser.image)))]
      (Ok (CompilerTlciNativeAssembly parser.image values)))))

;; Macro records name the Platform export. The address is in the relaxed text,
;; which may span multiple function sections.
(define (compiler-tlci-native-entry-offset
  [assembly : (& a CompilerTlciNativeAssembly)]
  [result : (& CompilerTlciNativeLayout)]
  [name : (& str)]) : i64
  (let
    [image : (& a asm.Image) (& assembly.image)]
    [values : (& a resolve.Values) (& assembly.values)]
    [id (sym.lookup (& image.table) name)]
    (when (< id 0) (return -1))
    (let
      [value : (& a resolve.Value) (& (array-ref values.items id))]
      (if (and
        (>= value.section 0)
        (=
          0
          (compiler-tlci-native-section-kind
            (& (array-ref image.items.slots value.section).name))))
        (+ (array-ref result.section-bases value.section) value.offset)
        -1))))

(defstruct CompilerTlciNativeImports
  (names (__tl_dyn-array String))
  (offsets (__tl_dyn-array i64))
  (count i64)
  (base i64))

(define (compiler-tlci-native-import-slot!
  [imports : (&mut CompilerTlciNativeImports)]
  [name : (& str)]) : tlci_core.ResultTlciI64
  (for [i (iterator.range 0 imports.count)]
    (when
      (string.eq (& (array-ref imports.names i)) name)
      (return (Ok (array-ref imports.offsets i)))))
  (when
    (>= imports.count compiler-tlci-native-import-cap)
    (return (Err "tlci native image: too many imported symbols")))
  (let
    [offset (+ imports.base (* imports.count 8))]
    (set! (array-ref imports.names imports.count) (string.copy name))
    (set! (array-ref imports.offsets imports.count) offset)
    (+= imports.count 1)
    (Ok offset)))

(define (compiler-tlci-native-relocation-target!
  [image : (& img asm.Image)]
  [values : (& vals resolve.Values)]
  [imports : (&mut CompilerTlciNativeImports)]
  [bases : (& (__tl_dyn-array i64))]
  [reloc : (& asm.Rela)]) : tlci_core.ResultTlciI64
  (let
    [id
      (match reloc.target
        [(Named id) id]
        [(SectionAddress section)
          (let
            [base (array-ref bases section)]
            (if (>= base 0)
              (return (Ok base))
              (return (Err "tlci native image: unloaded relocation section"))))]
        [(AbsoluteZero)
          (return (Err "tlci native image: relocation has no image base"))])]
    [value : (& vals resolve.Value) (& (array-ref values.items id))]
    [name : (& img str) (& (array-ref image.table.entries.slots id).name)]
    (cond
      [(>= value.section 0)
        (let
          [base (array-ref bases value.section)]
          (if (>= base 0)
            (Ok (+ base value.offset))
            (Err
              (str_cat.str-cat
                "tlci native image: unloaded symbol "
                (string.copy name)))))]
      [(and (= value.section resolve.undefined) reloc.branch)
        (Err
          (str_cat.str-cat
            "tlci native image: direct extern call "
            (string.copy name)))]
      ;; Canonical codegen emits ordinary RIP-relative loads of the external
      ;; pointer cells. Assign those cells to TLCI's loader-bound slots.
      [(= value.section resolve.undefined)
        (compiler-tlci-native-import-slot! imports name)]
      [else
        (Err
          (str_cat.str-cat
            "tlci native image: unresolved symbol "
            (string.copy name)))])))

;; Keep the loader's contiguous order: text, read-only data, writable data,
;; callback slots, and BSS. Apply assembler relocations using these section
;; bases instead of serializing an object and reading it back. Materialization
;; appends final relocation records, so each relaxed image is laid out once.
(define (compiler-tlci-native-layout-image
  [image : (&mut img asm.Image)]
  [values : (&mut resolve.Values)]) : ResultCompilerTlciNativeLayout
  (let
    [n image.items.len]
    [bases (__tl_make-array i64 n)]
    [kinds (__tl_make-array i64 n)]
    [end : i64 0]
    [code-end : i64 0]
    [got-base : i64 0]
    (for [i (iterator.range 0 n)]
      (set! (array-ref bases i) -1)
      (set!
        (array-ref kinds i)
        (compiler-tlci-native-section-kind
          (& (array-ref image.items.slots i).name))))
    (for [kind (iterator.range 0 4)]
      (when
        (= kind 3)
        (set! got-base (layout.compiler-object-layout-align-offset end 8))
        (set! end (+ got-base (* compiler-tlci-native-import-cap 8))))
      (set! end (layout.compiler-object-layout-align-offset end 16))
      (when (= kind 3) (set! code-end end))
      (for [id (iterator.range 0 n)]
        (when
          (= (array-ref kinds id) kind)
          (let
            [section : (& img asm.Section) (& (array-ref image.items.slots id))]
            [base
              (layout.compiler-object-layout-align-offset end section.alignment)]
            ;; The loader guarantees page alignment for the base address.
            (when
              (and (= kind 3) (> section.alignment 4096))
              (return
                (Err "tlci native image: BSS alignment exceeds page size")))
            (when
              (or
                (> base layout.compiler-object-max-file-size)
                (> section.size (- layout.compiler-object-max-file-size base)))
              (return (Err "tlci native image: section exceeds size limit")))
            (set! (array-ref bases id) base)
            (set! end (+ base section.size))))))
    (let
      [out (byte_buf_core.byte-buf-builder-with-capacity end)]
      [imports
        (CompilerTlciNativeImports
          (__tl_make-array String compiler-tlci-native-import-cap)
          (__tl_make-array i64 compiler-tlci-native-import-cap)
          0
          got-base)]
      [fixup-cap : i64 0]
      (for [kind (iterator.range 0 3)]
        (for [id (iterator.range 0 n)]
          (when
            (= kind (array-ref kinds id))
            (layout.compiler-object-layout-render-padding-to!
              (&mut out)
              (array-ref bases id))
            (let
              [raw
                (asm.materialize!
                  (&mut (array-ref image.items.slots id))
                  id
                  (& image.table))]
              (try (resolve.apply-fields! image id values (&mut raw)))
              (byte_buf_core.byte-buf-builder-append-array-range
                (&mut out)
                (& raw.slots)
                0
                raw.len)
              (let
                [section : (& img asm.Section)
                  (& (array-ref image.items.slots id))]
                (for [r (& section.relocations)]
                  (when (= r.ty 1) (+= fixup-cap 1))))))))
      (layout.compiler-object-layout-render-padding-to! (&mut out) end)
      (let
        [fixups (__tl_make-array i64 fixup-cap)]
        [count : i64 0]
        (for [kind (iterator.range 0 3)]
          (for [id (iterator.range 0 n)]
            (when
              (= kind (array-ref kinds id))
              (let
                [base (array-ref bases id)]
                [section : (& img asm.Section)
                  (& (array-ref image.items.slots id))]
                (for [r (& section.relocations)]
                  (let
                    [at (+ base r.offset)]
                    ;; Both targets use type 1 for absolute 64-bit addresses.
                    ;; COFF REL32 (4) stores its addend relative to the end of
                    ;; the field. ELF PC32 (2) and PLT32 (4) use the field start.
                    [relative (or (= r.ty 4) (and (not image.coff) (= r.ty 2)))]
                    [absolute (and (= r.ty 1) (!= kind 0) (= (% at 8) 0))]
                    (unless
                      (or relative absolute)
                      (return (Err "tlci native image: unsupported relocation")))
                    (let
                      [target
                        (try
                          (compiler-tlci-native-relocation-target!
                            image
                            values
                            (&mut imports)
                            (& bases)
                            r))]
                      [value (+ target r.addend)]
                      (if relative
                        (try
                          (resolve.patch!
                            (&mut out)
                            at
                            4
                            (-
                              (- value at)
                              (if image.coff
                                4
                                0))
                            true))
                        (begin
                          (try (resolve.patch! (&mut out) at 8 value false))
                          (set! (array-ref fixups count) at)
                          (+= count 1))))))))))
        (Ok
          (CompilerTlciNativeLayout
            (byte_buf_core.byte-buf-builder-to-array (& out))
            code-end
            (- end code-end)
            imports.names
            imports.offsets
            imports.count
            fixups
            count
            bases))))))

;; Primitives-only packaging boundary: callers (the producer, tools) pass
;; metadata as canonical text and plain arrays, and every tlci_core nominal
;; stays inside this module's single import instance.
(defenum ResultCompilerTlciNativeBytes
  (Ok (__tl_dyn-array u8))
  (Err String))

(define (compiler-tlci-native-package
  [metadata-text : String]
  [build-hash : String]
  [host-platform : i64]
  [rodata : (__tl_dyn-array u8)]
  [code : (__tl_dyn-array u8)]
  [imports : (__tl_dyn-array u8)]
  [fixup-offsets : (__tl_dyn-array i64)]
  [fixup-count : i64]
  [identities : (__tl_dyn-array String)]
  [entry-offsets : (__tl_dyn-array i64)]
  [macro-count : i64]) : ResultCompilerTlciNativeBytes
  (match (tlci_core.tlci-metadata-parse (& metadata-text))
    [(Err message)
      (Err (str_cat.str-cat "package metadata rejected: " message))]
    [(Ok metadata)
      (Ok
        (try
          (tlci_core.tlci-emit-native-package-image
            (& metadata)
            build-hash
            host-platform
            (&
              (tlci_core.TlciNativePackageInput
                rodata
                code
                imports
                fixup-offsets
                fixup-count
                identities
                entry-offsets
                macro-count)))))]))

;; Emit the layout's base fixups as a tlci fixups section: one u64 slot offset
;; per absolute pointer slot, which the loader rebases by the map base.
(define (compiler-tlci-native-emit-fixups
  [layout : (& layout CompilerTlciNativeLayout)]) : (__tl_dyn-array u8)
  (let
    [count : i64 layout.fixup-count]
    [out : (__tl_dyn-array u8)
      (__tl_make-array u8 (* count tlci_core.tlci-section-fixup-record-size))]
    (for [index (iterator.range 0 count)]
      (tlci_core.tlci-set-u64!
        (&mut out)
        (* index tlci_core.tlci-section-fixup-record-size)
        (array-ref layout.fixup-offsets index)))
    out))

;; Reverse the compiler's assembly-safe spelling for the callback-name
;; alphabet. Callback names contain lowercase ASCII, hyphens, `?`, and `->`;
;; they never contain source underscores, so this transform is unambiguous.
(define (compiler-tlci-native-host-import-unmangle [encoded : (& encoded str)]) : String
  (let
    [index : i64 0]
    [len : i64 (string.string-length encoded)]
    [out : String ""]
    (while (< index len)
      (cond
        [(and
          (<= (+ index 9) len)
          (string.eq (string.substring encoded index 9) "_question"))
          (set! out (str_cat.str-cat out "?"))
          (+= index 9)]
        [(and
          (<= (+ index 3) len)
          (string.eq (string.substring encoded index 3) "_gt"))
          (set! out (str_cat.str-cat out ">"))
          (+= index 3)]
        [(= (string.string-ref encoded index) '_')
          (set! out (str_cat.str-cat out "-"))
          (+= index 1)]
        [else
          (set! out (str_cat.str-cat out (string.substring encoded index 1)))
          (+= index 1)]))
    out))

;; Map a canonical extern symbol to the source-level name resolved by the
;; built-in linker. Unknown externs stay closed at package time.
(define (compiler-tlci-native-host-import-name [symbol : (& symbol str)]) : String
  (let
    [prefix : String "_tl_comptime_host_"]
    (if (and
      (compiler-tlci-native-prefix? symbol prefix)
      (> (string.string-length symbol) (string.string-length prefix)))
      (let
        [suffix : String
          (string.substring
            symbol
            (string.string-length prefix)
            (- (string.string-length symbol) (string.string-length prefix)))]
        (compiler-tlci-native-host-import-unmangle (& suffix)))
      "")))

;; Emit count + fixed records + packed names. Records contain a GOT slot and
;; section-relative name slice; the loader resolves the name before W^X.
(defenum ResultCompilerTlciNativeImports
  (Ok (__tl_dyn-array u8))
  (Err String))

(define (compiler-tlci-native-emit-imports
  [layout : (& layout CompilerTlciNativeLayout)]) : ResultCompilerTlciNativeImports
  (let
    [count : i64 layout.import-count]
    [names : (__tl_dyn-array String) (__tl_make-array String count)]
    [index : i64 0]
    [names-len : i64 0]
    [error : String ""]
    (while (and (= (string.string-length error) 0) (< index count))
      (let
        [import-name : String
          (owned_view.compiler-owned-array-element-shared-view
            layout.import-names
            index)]
        [name : String (compiler-tlci-native-host-import-name import-name)]
        (if (= (string.string-length name) 0)
          (set!
            error
            (str_cat.str-cat-scoped
              "tlci native image: unknown host import "
              import-name))
          (begin
            (+= names-len (string.string-length name))
            (set! (array-ref names index) name)
            (+= index 1)))))
    (if (= (string.string-length error) 0)
      (if (= count 0)
        (Ok (__tl_make-array u8 0))
        (let
          [records-end : i64
            (+
              tlci_core.tlci-section-import-header-size
              (* count tlci_core.tlci-section-import-record-size))]
          [out : (__tl_dyn-array u8)
            (__tl_make-array u8 (+ records-end names-len))]
          [name-offset : i64 records-end]
          (tlci_core.tlci-set-u64! (&mut out) 0 count)
          (set! index 0)
          (while (< index count)
            (let
              [record : i64
                (+
                  tlci_core.tlci-section-import-header-size
                  (* index tlci_core.tlci-section-import-record-size))]
              [name : String
                (owned_view.compiler-owned-array-element-shared-view
                  names
                  index)]
              [name-len : i64 (string.string-length name)]
              (tlci_core.tlci-set-u64!
                (&mut out)
                record
                (array-ref layout.import-offsets index))
              (tlci_core.tlci-set-u64! (&mut out) (+ record 8) name-offset)
              (tlci_core.tlci-set-u64! (&mut out) (+ record 16) name-len)
              (tlci_core.tlci-put-string! (&mut out) name-offset name)
              (+= name-offset name-len)
              (+= index 1)))
          (Ok out)))
      (Err error))))