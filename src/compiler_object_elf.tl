;; compiler_object_elf.tl - ELF64 headers and serialization for assembled objects.
(import stdlib.iterator)
(import stdlib.byte_buf_core)
(import stdlib.string)
(import stdlib.clone)
(import compiler_str_cat as str_cat)
(import compiler_object as cobj)
(import compiler_object_layout as layout)

(defenum ResultCompilerObjectElf
  (:must-use)
  (Ok String)
  (Err String))

(clone.gen-clone ResultCompilerObjectElf)

(define compiler-object-elf-header-size : i64
  64)
(define compiler-object-elf-section-header-size : i64
  64)
(define compiler-object-elf-symbol-size : i64
  24)
(define compiler-object-elf-relocation-size : i64
  24)
(define compiler-object-elf-sht-nobits : i64
  8)

(define (compiler-object-elf-push-shstrtab-name!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [name : (& str)]) : unit
  (layout.compiler-object-layout-push-string-bytes! out name)
  (layout.compiler-object-layout-push-u8! out 0))

(defstruct ElfSectionHeader
  (name i64)
  (ty i64)
  (flags i64)
  (offset i64)
  (size i64)
  (link i64)
  (info i64)
  (align i64)
  (entry-size i64))

(defenum ResultElfSectionHeader
  (:must-use)
  (Ok ElfSectionHeader)
  (Err String))

;; Project logical input-section descriptors from either producer. Link and
;; entry size apply to SHF_LINK_ORDER and SHF_MERGE respectively. SHT_GROUP
;; membership is encoded by a separate group payload in the physical plan.
(define (project-input-section
  [spec : (& cobj.CompilerObjectSectionSpec)]
  [name-index : i64]
  [offset : i64]
  [size : i64]
  [link : i64]
  [entry-size : i64]) : ResultElfSectionHeader
  (match spec.format
    [(Elf ty flags)
      (let
        [nobits
          (match spec.storage
            [(ZeroFill _) true]
            [(Initialized) false])]
        (unless
          (and
            (>= spec.id.value 0)
            (layout.compiler-object-layout-name-valid? spec.name)
            (layout.compiler-object-layout-valid-align? spec.align)
            (<= spec.align layout.compiler-object-max-file-size)
            (>= size 0)
            (<= size layout.compiler-object-max-file-size)
            (=
              ty
              (if nobits
                8
                1))
            (= (bit-and flags 0x6b7) flags)
            (= (!= (bit-and flags 128) 0) (> link 0))
            (= (!= (bit-and flags 16) 0) (> entry-size 0))
            (or (= (bit-and flags 32) 0) (> entry-size 0))
            (or (= entry-size 0) (= (% size entry-size) 0))
            (or (not nobits) (= (bit-and flags 4) 0)))
          (return
            (Err
              (str_cat.str-cat
                "elf: invalid section descriptor for "
                (string.copy spec.name)))))
        (Ok
          (ElfSectionHeader
            name-index
            ty
            flags
            offset
            size
            link
            0
            spec.align
            entry-size)))]
    [_ (Err "elf: expected ELF section format")]))

(defstruct ElfProjection
  (rows (__tl_dyn-array ElfSectionHeader))
  (names String)
  (headers i64)
  (symtab i64))

(define (compiler-object-elf-push-header!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [plan : (& ElfProjection)]) : unit
  (layout.compiler-object-layout-push-u8! out 0x7f)
  (layout.compiler-object-layout-push-u8! out 0x45)
  (layout.compiler-object-layout-push-u8! out 0x4c)
  (layout.compiler-object-layout-push-u8! out 0x46)
  (layout.compiler-object-layout-push-u8! out 2)
  (layout.compiler-object-layout-push-u8! out 1)
  (layout.compiler-object-layout-push-u8! out 1)
  (layout.compiler-object-layout-push-u8! out 0)
  (layout.compiler-object-layout-push-u8! out 0)
  (layout.compiler-object-layout-push-zeroes! out 7)
  (layout.compiler-object-layout-push-u16! out 1)
  (layout.compiler-object-layout-push-u16! out 62)
  (layout.compiler-object-layout-push-u32! out 1)
  (layout.compiler-object-layout-push-u64! out 0)
  (layout.compiler-object-layout-push-u64! out 0)
  (layout.compiler-object-layout-push-u64! out plan.headers)
  (layout.compiler-object-layout-push-u32! out 0)
  (layout.compiler-object-layout-push-u16! out compiler-object-elf-header-size)
  (layout.compiler-object-layout-push-u16! out 0)
  (layout.compiler-object-layout-push-u16! out 0)
  (layout.compiler-object-layout-push-u16!
    out
    compiler-object-elf-section-header-size)
  (layout.compiler-object-layout-push-u16! out (array-length plan.rows))
  (layout.compiler-object-layout-push-u16! out (+ plan.symtab 2)))

(define (push-rela!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [offset : i64]
  [target : i64]
  [kind : i64]
  [addend : i64]) : unit
  (layout.compiler-object-layout-push-u64! out offset)
  (layout.compiler-object-layout-push-u64! out (bit-or (shl target 32) kind))
  (layout.compiler-object-layout-push-u64! out addend))

(define (push-symbol!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [name : i64]
  [info : i64]
  [other : i64]
  [section : i64]
  [value : i64]
  [size : i64]) : unit
  (layout.compiler-object-layout-push-u32! out name)
  (layout.compiler-object-layout-push-u8! out info)
  (layout.compiler-object-layout-push-u8! out other)
  (layout.compiler-object-layout-push-u16! out section)
  (layout.compiler-object-layout-push-u64! out value)
  (layout.compiler-object-layout-push-u64! out size))

(define (compiler-object-elf-push-section-header!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [name-offset : i64]
  [section-type : i64]
  [flags : i64]
  [addr : i64]
  [offset : i64]
  [size : i64]
  [link : i64]
  [info : i64]
  [align : i64]
  [entry-size : i64]) : unit
  (layout.compiler-object-layout-push-u32! out name-offset)
  (layout.compiler-object-layout-push-u32! out section-type)
  (layout.compiler-object-layout-push-u64! out flags)
  (layout.compiler-object-layout-push-u64! out addr)
  (layout.compiler-object-layout-push-u64! out offset)
  (layout.compiler-object-layout-push-u64! out size)
  (layout.compiler-object-layout-push-u32! out link)
  (layout.compiler-object-layout-push-u32! out info)
  (layout.compiler-object-layout-push-u64! out align)
  (layout.compiler-object-layout-push-u64! out entry-size))

(define (serialize
  [plan : (& p ElfProjection)]
  [contents : (& (__tl_dyn-array byte_buf_core.ByteBufBuilder))]) : ResultCompilerObjectElf
  (let
    [out
      (byte_buf_core.byte-buf-builder-with-capacity
        (+
          plan.headers
          (* (array-length plan.rows) compiler-object-elf-section-header-size)))]
    (compiler-object-elf-push-header! (&mut out) plan)
    (for [i (iterator.range 1 (array-length plan.rows))]
      (let
        [h : (& p ElfSectionHeader) (& (array-ref plan.rows i))]
        (when
          (and (!= h.ty compiler-object-elf-sht-nobits) (> h.size 0))
          (layout.compiler-object-layout-render-padding-to! (&mut out) h.offset)
          (if (= i (+ plan.symtab 2))
            (layout.compiler-object-layout-push-string-bytes!
              (&mut out)
              (string.copy (& plan.names)))
            (byte_buf_core.byte-buf-builder-append-array-range
              (&mut out)
              (& (array-ref contents i).slots)
              0
              (array-ref contents i).len))
          (unless
            (= out.len (+ h.offset h.size))
            (return (Err "elf: section size differs from projection"))))))
    (layout.compiler-object-layout-render-padding-to! (&mut out) plan.headers)
    (for [i (iterator.range 0 (array-length plan.rows))]
      (let
        [h : (& p ElfSectionHeader) (& (array-ref plan.rows i))]
        (compiler-object-elf-push-section-header!
          (&mut out)
          h.name
          h.ty
          h.flags
          0
          h.offset
          h.size
          h.link
          h.info
          h.align
          h.entry-size)))
    (Ok (layout.compiler-object-layout-bytes-string (& out)))))

;; The writer bounds files below 4 GiB, so section file offsets fit u32.
(define (compiler-object-elf-section-field
  [object : (& str)]
  [index : i64]
  [field : i64]) : i64
  (layout.compiler-object-layout-u32-at
    object
    (+
      (layout.compiler-object-layout-u32-at object 40)
      (+ (* index compiler-object-elf-section-header-size) field))))