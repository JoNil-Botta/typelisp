;; compiler_x64_mir_object.tl - Direct binary object unit and static data sink
;; for Linux ELF64 and Windows COFF64 assembly without .ascii/.byte/.quad text
;; serialization round-trips.
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_backend_state as be_state)
(import compiler_diagnostic)
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_reader as reader)
(import compiler_linux_asm_symbols as sym)
(import compiler_object_archive as archive)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.vector)

;; Target-neutral section identity for direct static data units.
(defenum MirSectionSpec
  (Data)
  (Rodata)
  (ElfSectionedRodata String)
  (ElfSectionedData String)
  (ElfSectionedBss String)
  (CoffComdatRdata String)
  (CoffComdatData String)
  (CoffComdatBss String)
  (NoSection))

;; Compact data emission operations stored in one flat vector per object unit.
(defenum MirDataItem
  (Align i64)
  (Label String)
  (Alias String String i64)
  (Global String)
  (Local String)
  (Hidden String)
  (TypeObject String)
  (SizeConst String i64)
  (Common String i64 i64)
  (Bytes i64 i64)
  (Zero i64)
  (WordConst i64 i64)
  (WordSymbol String i64 i64))

(import (vector.vector MirDataItem core) as data_items)

;; optional-tier:
;;   0 = root data (globals, bytes, floats, sign bits; always emitted)
;;   1 = optional string descriptor (pruned in closed-ELF if unreferenced)
;;   2 = optional string literal bytes (pruned in closed-ELF if unreferenced)
(defstruct MirDataUnit
  (section MirSectionSpec)
  (optional-tier i64)
  (item-start i64)
  (item-len i64))

(import (vector.vector MirDataUnit core) as data_units)

(defstruct MirDataSinkData
  (home-arena i64)
  (coff bool)
  (prune-optional-literals bool)
  (has-default-data-global bool)
  (raw-bytes buf.ByteBufBuilder)
  (items data_items.Vec)
  (units data_units.Vec))

(defstruct MirDataSinkHandle
  (address i64))

(defstruct MirObjectUnit
  (coff bool)
  (prune-optional-literals bool)
  (legacy-asm String)
  (raw-bytes buf.ByteBufBuilder)
  (items data_items.Vec)
  (units data_units.Vec))

(defenum ResultMirObjectUnit
  (:must-use)
  (Ok MirObjectUnit)
  (Err (Box compiler_diagnostic.CompilerDiagnostic)))

(defenum ResultMirObjectEmit
  (:must-use)
  (Ok MirObjectUnit)
  (Err String))

(defenum ResultMirObjectWrite
  (:must-use)
  (Ok)
  (Err String))

(define (clone-result-mir-object-write [value : (& ResultMirObjectWrite)]) : ResultMirObjectWrite
  (match value
    [(Ok) (Ok)]
    [(Err message) (Err (string.copy message))]))

(define (mir-data-sink-ptr [handle : MirDataSinkHandle]) : (MutPtr
    MirDataSinkData)
  (unsafe
    (int->ptr (cast handle.address : u64) : (MutPtr MirDataSinkData))))

(define (mir-data-sink-from-address [address : i64]) : MirDataSinkHandle
  (MirDataSinkHandle address))

(define (mir-data-sink-new [coff : bool] [prune-optional-literals : bool]) : MirDataSinkHandle
  (let
    [home : i64 (arena.raw-handle (arena.current))]
    [cell : (__tl_dyn-array MirDataSinkData)
      (__tl_make-array MirDataSinkData 1)]
    (set!
      (array-ref cell 0)
      (MirDataSinkData
        home
        coff
        prune-optional-literals
        false
        (buf.byte-buf-builder-with-capacity 4096)
        (data_items.new)
        (data_units.new)))
    (MirDataSinkHandle
      (cast
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data cell) : (Ptr MirDataSinkData))))
        : i64))))

(define (mir-data-sink-new-for-backend-state
  [backend-state : be_state.CompilerBackendState]
  [target : be_state.CompilerBackendTarget]) : MirDataSinkHandle
  (mir-data-sink-new
    (be_state.compiler-backend-target-coff? target)
    (and
      (be_state.compiler-backend-state-closed-executable? backend-state)
      (be_state.compiler-backend-target-elf? target)
      (not (be_state.compiler-backend-state-archive-runtime? backend-state)))))

(define (mir-data-sink-attach!
  [backend-state : be_state.CompilerBackendState]
  [target : be_state.CompilerBackendTarget]) : MirDataSinkHandle
  (let
    [sink : MirDataSinkHandle
      (mir-data-sink-new-for-backend-state backend-state target)]
    (be_state.compiler-backend-state-set-mir-data-sink-address!
      backend-state
      sink.address)
    sink))

(define (mir-data-sink-detach-and-finish
  [backend-state : be_state.CompilerBackendState]
  [sink : MirDataSinkHandle]
  [emitted : be_state.ResultCompilerBackendBuffer]) : ResultMirObjectUnit
  (be_state.compiler-backend-state-set-mir-data-sink-address! backend-state 0)
  (match emitted
    [(Ok legacy-buf) (Ok (mir-data-sink-finish sink legacy-buf))]
    [(Err diagnostic) (Err diagnostic)]))

(define (mir-data-sink-home-arena [ptr : (MutPtr MirDataSinkData)]) : arena.Arena
  (unsafe
    (arena.from-raw-handle (deref ptr).home-arena)))

(define (mir-data-sink-raw-len [handle : MirDataSinkHandle]) : i64
  (unsafe
    (deref (mir-data-sink-ptr handle)).raw-bytes.len))

(define (mir-data-sink-append-raw-str-range!
  [handle : MirDataSinkHandle]
  [text : (& str)]
  [start : i64]
  [count : i64]) : i64
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [raw : buf.ByteBufBuilder (deref ptr).raw-bytes]
          [offset : i64 raw.len]
          (when
            (> count 0)
            (buf.byte-buf-builder-reserve (&mut raw) count)
            (string.str-copy-bytes-into
              (ptr-offset (string-data text) start)
              (ptr-cast (__tl_array-data raw.slots) : (MutPtr u8))
              offset
              count)
            (set! raw.len (+ offset count))
            (set! (deref ptr).raw-bytes raw))
          offset)))))

(define (mir-data-sink-append-raw-str!
  [handle : MirDataSinkHandle]
  [text : (& str)]) : i64
  (mir-data-sink-append-raw-str-range!
    handle
    text
    0
    (string.string-length text)))

(define (mir-data-sink-begin-unit [handle : MirDataSinkHandle]) : i64
  (unsafe
    (deref (mir-data-sink-ptr handle)).items.len))

(define (mir-data-sink-push-item-in-home!
  [ptr : (MutPtr MirDataSinkData)]
  [item : MirDataItem]) : unit
  (unsafe
    (let
      [items : data_items.Vec (deref ptr).items]
      (data_items.push-ref! (&mut items) item)
      (set! (deref ptr).items items))))

(define (mir-data-sink-push-align!
  [handle : MirDataSinkHandle]
  [alignment : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena home (mir-data-sink-push-item-in-home! ptr (Align alignment)))))

(define (mir-data-sink-push-label!
  [handle : MirDataSinkHandle]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (Label (string.copy name))))))

(define (mir-data-sink-push-alias!
  [handle : MirDataSinkHandle]
  [alias-name : (& str)]
  [base-name : (& str)]
  [offset : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home!
        ptr
        (Alias (string.copy alias-name) (string.copy base-name) offset)))))

(define (mir-data-sink-push-global!
  [handle : MirDataSinkHandle]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (Global (string.copy name))))))

(define (mir-data-sink-push-local!
  [handle : MirDataSinkHandle]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (Local (string.copy name))))))

(define (mir-data-sink-push-hidden!
  [handle : MirDataSinkHandle]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (Hidden (string.copy name))))))

(define (mir-data-sink-push-type-object!
  [handle : MirDataSinkHandle]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (TypeObject (string.copy name))))))

(define (mir-data-sink-push-size-const!
  [handle : MirDataSinkHandle]
  [name : (& str)]
  [size : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (SizeConst (string.copy name) size)))))

(define (mir-data-sink-push-common!
  [handle : MirDataSinkHandle]
  [name : (& str)]
  [size : i64]
  [alignment : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home!
        ptr
        (Common (string.copy name) size alignment)))))

(define (mir-data-sink-push-bytes!
  [handle : MirDataSinkHandle]
  [raw-start : i64]
  [raw-len : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (Bytes raw-start raw-len)))))

(define (mir-data-sink-push-zero! [handle : MirDataSinkHandle] [size : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena home (mir-data-sink-push-item-in-home! ptr (Zero size)))))

(define (mir-data-sink-push-word-const!
  [handle : MirDataSinkHandle]
  [value : i64]
  [width : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (WordConst value width)))))

(define (mir-data-sink-push-word-symbol!
  [handle : MirDataSinkHandle]
  [name : (& str)]
  [addend : i64]
  [width : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home!
        ptr
        (WordSymbol (string.copy name) addend width)))))

(define (mir-data-sink-end-unit!
  [handle : MirDataSinkHandle]
  [section : (& MirSectionSpec)]
  [optional-tier : i64]
  [item-start : i64]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    [count : i64
      (-
        (unsafe
          (deref ptr).items.len)
        item-start)]
    (when
      (> count 0)
      (in-arena
        home
        (let
          [copied-section : MirSectionSpec
            (match section
              [(Data) (Data)]
              [(Rodata) (Rodata)]
              [(ElfSectionedRodata name)
                (ElfSectionedRodata (string.copy name))]
              [(ElfSectionedData name) (ElfSectionedData (string.copy name))]
              [(ElfSectionedBss name) (ElfSectionedBss (string.copy name))]
              [(CoffComdatRdata key) (CoffComdatRdata (string.copy key))]
              [(CoffComdatData key) (CoffComdatData (string.copy key))]
              [(CoffComdatBss key) (CoffComdatBss (string.copy key))]
              [(NoSection) (NoSection)])]
          (unsafe
            (let
              [units : data_units.Vec (deref ptr).units]
              (data_units.push-ref!
                (&mut units)
                (MirDataUnit copied-section optional-tier item-start count))
              (set! (deref ptr).units units))))))))

(define (mir-data-sink-take-default-data-global-first!
  [handle : MirDataSinkHandle]) : bool
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    (unsafe
      (if (deref ptr).has-default-data-global
        false
        (begin
          (set! (deref ptr).has-default-data-global true)
          true)))))

(define (mir-data-sink-finish
  [handle : MirDataSinkHandle]
  [legacy-buf : text_buf.TextBuf]) : MirObjectUnit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [legacy-text : String (text_buf.render legacy-buf)]
    (unsafe
      (let
        [raw : buf.ByteBufBuilder (deref ptr).raw-bytes]
        [items : data_items.Vec (deref ptr).items]
        [units : data_units.Vec (deref ptr).units]
        (set! (deref ptr).raw-bytes (buf.byte-buf-builder-new))
        (set! (deref ptr).items (data_items.new))
        (set! (deref ptr).units (data_units.new))
        (MirObjectUnit
          (deref ptr).coff
          (deref ptr).prune-optional-literals
          legacy-text
          raw
          items
          units)))))

(define (mir-object-unit-from-legacy-text [coff : bool] [legacy-asm : String]) : MirObjectUnit
  (MirObjectUnit
    coff
    false
    legacy-asm
    (buf.byte-buf-builder-new)
    (data_items.new)
    (data_units.new)))

(define (from-legacy-target
  [target : be_state.CompilerBackendTarget]
  [legacy-asm : String]) : MirObjectUnit
  (mir-object-unit-from-legacy-text
    (be_state.compiler-backend-target-coff? target)
    legacy-asm))

(define (mir-unquote-symbol [symbol : (& str)]) : String
  (let
    [n : i64 (string.string-length symbol)]
    (if (and
      (> n 2)
      (= (string.string-ref symbol 0) '"')
      (= (string.string-ref symbol (- n 1)) '"'))
      (string.substring symbol 1 (- n 2))
      (string.copy symbol))))

(define (mir-select-section!
  [image : (&mut asm.Image)]
  [section : (& MirSectionSpec)]) : asm.Status
  (match section
    [(NoSection) (Ok unit)]
    [(Data)
      (if image.coff
        (asm.select-coff-section! image ".data" 1 1 0 -1)
        (asm.select-elf-section! image ".data" 0 0))]
    [(Rodata)
      (if image.coff
        (asm.select-coff-section! image ".rdata" 1 0 0 -1)
        (asm.select-elf-section! image ".rodata" 0 0))]
    [(ElfSectionedRodata symbol)
      (let
        [name : String (str_cat.str-cat ".rodata." (mir-unquote-symbol symbol))]
        (asm.select-elf-section! image (& name) 1 2))]
    [(ElfSectionedData symbol)
      (let
        [name : String (str_cat.str-cat ".data." (mir-unquote-symbol symbol))]
        (asm.select-elf-section! image (& name) 1 3))]
    [(ElfSectionedBss symbol)
      (let
        [name : String (str_cat.str-cat ".bss." (mir-unquote-symbol symbol))]
        (asm.select-elf-section! image (& name) 8 3))]
    [(CoffComdatRdata key)
      (let
        [key-id : i64 (sym.named! (&mut image.table) key)]
        (when (< key-id 0) (return (Err "missing COMDAT key")))
        (asm.select-coff-section! image ".rdata" 1 0 1 key-id))]
    [(CoffComdatData key)
      (let
        [key-id : i64 (sym.named! (&mut image.table) key)]
        (when (< key-id 0) (return (Err "missing COMDAT key")))
        (asm.select-coff-section! image ".data" 1 1 1 key-id))]
    [(CoffComdatBss key)
      (let
        [key-id : i64 (sym.named! (&mut image.table) key)]
        (when (< key-id 0) (return (Err "missing COMDAT key")))
        (asm.select-coff-section! image ".bss" 8 1 1 key-id))]))

(define (mir-unit-referenced?
  [image : (& asm.Image)]
  [items : (& data_items.Vec)]
  [data-unit : (& MirDataUnit)]) : bool
  (let
    [end : i64 (+ data-unit.item-start data-unit.item-len)]
    (for [j (iterator.range data-unit.item-start end)]
      (match (& (array-ref items.slots j))
        [(Label name)
          (when (>= (sym.lookup-named (& image.table) name) 0) (return true))]
        [(Alias alias-name _ _)
          (when
            (>= (sym.lookup-named (& image.table) alias-name) 0)
            (return true))]
        [_ unit]))
    false))

(define (mir-emit-unit!
  [image : (&mut asm.Image)]
  [raw-bytes : (& (__tl_dyn-array u8))]
  [items : (& data_items.Vec)]
  [data-unit : (& MirDataUnit)]) : asm.Status
  (try (mir-select-section! image (& data-unit.section)))
  (let
    [end : i64 (+ data-unit.item-start data-unit.item-len)]
    (for [j (iterator.range data-unit.item-start end)]
      (match (& (array-ref items.slots j))
        [(Align alignment) (try (asm.emit-align! image alignment))]
        [(Label name)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (try (asm.define-label-id! image id)))]
        [(Alias alias-name base-name offset)
          (let
            [aid : i64 (sym.named! (&mut image.table) alias-name)]
            [bid : i64 (sym.named! (&mut image.table) base-name)]
            (try (asm.define-alias-id! image aid bid offset)))]
        [(Global name)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (when (< id 0) (return (Err "invalid symbol name")))
            (sym.set-symbol-global! (&mut image.table) id))]
        [(Local name)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (when (< id 0) (return (Err "invalid symbol name")))
            (sym.set-symbol-local! (&mut image.table) id))]
        [(Hidden name)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (when (< id 0) (return (Err "invalid symbol name")))
            (sym.set-symbol-hidden! (&mut image.table) id))]
        [(TypeObject name)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (when (< id 0) (return (Err "invalid symbol name")))
            (sym.set-symbol-type! (&mut image.table) id 1))]
        [(SizeConst name size)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            [at : sym.Position
              (asm.position
                (& (array-ref image.items.slots image.current))
                image.current)]
            (when (< id 0) (return (Err "invalid symbol name")))
            (sym.set-symbol-size! (&mut image.table) id (sym.constant size) at))]
        [(Common name size alignment)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (try (asm.define-common-id! image id size alignment)))]
        [(Bytes start len)
          (try (asm.emit-data-bytes! image raw-bytes start len))]
        [(Zero size) (try (asm.emit-zero! image size))]
        [(WordConst value width) (try (asm.emit-data-le! image value width))]
        [(WordSymbol name addend width)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (when (< id 0) (return (Err "invalid assembly symbol")))
            (try (asm.emit-data-expr! image (sym.symbol-expr id addend) width)))])))
  (Ok unit))

(define (mir-emit-all-data!
  [image : (&mut img asm.Image)]
  [object-unit : (& u MirObjectUnit)]) : asm.Status
  (let
    [count : i64 object-unit.units.len]
    (if (not object-unit.prune-optional-literals)
      (for [i (iterator.range 0 count)]
        (try
          (mir-emit-unit!
            image
            (& object-unit.raw-bytes.slots)
            (& object-unit.items)
            (& (array-ref object-unit.units.slots i)))))
      (begin
        ;; Tier 0: root static data (globals, bytes, floats, sign bits).
        (for [i (iterator.range 0 count)]
          (let
            [entry : (& u MirDataUnit)
              (& (array-ref object-unit.units.slots i))]
            (when
              (= entry.optional-tier 0)
              (try
                (mir-emit-unit!
                  image
                  (& object-unit.raw-bytes.slots)
                  (& object-unit.items)
                  entry)))))
        ;; Tier 1: optional string descriptors; emitting a live descriptor
        ;; interns its backing string data label for Tier 2.
        (for [i (iterator.range 0 count)]
          (let
            [entry : (& u MirDataUnit)
              (& (array-ref object-unit.units.slots i))]
            (when
              (and
                (= entry.optional-tier 1)
                (mir-unit-referenced? image (& object-unit.items) entry))
              (try
                (mir-emit-unit!
                  image
                  (& object-unit.raw-bytes.slots)
                  (& object-unit.items)
                  entry)))))
        ;; Tier 2: optional string literal byte units.
        (for [i (iterator.range 0 count)]
          (let
            [entry : (& u MirDataUnit)
              (& (array-ref object-unit.units.slots i))]
            (when
              (and
                (= entry.optional-tier 2)
                (mir-unit-referenced? image (& object-unit.items) entry))
              (try
                (mir-emit-unit!
                  image
                  (& object-unit.raw-bytes.slots)
                  (& object-unit.items)
                  entry))))))))
  (Ok unit))

(define (mir-object-unit-assemble-linux
  [object-unit : (& MirObjectUnit)]
  [archive? : bool]) : archive.ResultObject
  (let
    [parser (reader.new-reader)]
    (when
      (> (string.string-length (& object-unit.legacy-asm)) 0)
      (try (reader.parse-final! (&mut parser) (& object-unit.legacy-asm))))
    (try (mir-emit-all-data! (&mut parser.image) object-unit))
    (try
      (asm.select-section! (&mut parser.image) ".note.GNU-stack" 0 0 0 -1 ""))
    (linux_asm.assemble-image (&mut parser.image) (& parser.debug) archive?)))

(define (mir-object-unit-assemble-windows
  [object-unit : (& MirObjectUnit)]
  [archive? : bool]) : archive.ResultObject
  (let
    [parser (reader.new-windows-reader)]
    (when
      (> (string.string-length (& object-unit.legacy-asm)) 0)
      (try (reader.parse-final! (&mut parser) (& object-unit.legacy-asm))))
    (try (mir-emit-all-data! (&mut parser.image) object-unit))
    (windows_asm.assemble-windows-image
      (&mut parser.image)
      (& parser.unwind)
      (& parser.codeview)
      archive?)))

(define (mir-object-unit-assemble
  [object-unit : (& MirObjectUnit)]
  [archive? : bool]) : archive.ResultObject
  (if object-unit.coff
    (mir-object-unit-assemble-windows object-unit archive?)
    (mir-object-unit-assemble-linux object-unit archive?)))

(define (emit-obj
  [object-unit : (& MirObjectUnit)]
  [target : be_state.CompilerBackendTarget]
  [asm-path : (& str)]
  [obj-path : (& str)]) : ResultMirObjectWrite
  (match (mir-object-unit-assemble object-unit false)
    [(Err message)
      (Err
        (compiler_diagnostic.compiler-diagnostic-render-tool-source
          (&
            (compiler_diagnostic.compiler-diagnostic-object-assembly
              (string.copy asm-path)
              (be_state.compiler-backend-target-triple target)
              message))))]
    [(Ok object)
      (match (io.try-write-file
        obj-path
        (byte_buf.str-as-bytes (& object.bytes)))
        [(OkIoUnit) (Ok)]
        [(ErrIoUnit error)
          (Err
            (str_cat.str-cat
              (compiler_diagnostic.compiler-diagnostic-tool-message
                (ToolWrite)
                (&
                  (str_cat.str-cat
                    "cannot write object "
                    (string.copy obj-path))))
              ": "
              (io.error-message error)))])]))