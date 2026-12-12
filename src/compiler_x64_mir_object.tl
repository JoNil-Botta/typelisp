;; compiler_x64_mir_object.tl - Direct binary object unit and static data sink
;; for Linux ELF64 and Windows COFF64 assembly without .ascii/.byte/.quad text
;; serialization round-trips.
(import compiler_abi as abi)
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_backend_state as be_state)
(import compiler_coff_asm_codeview as cv)
(import compiler_coff_asm_unwind as unwind)
(import compiler_diagnostic)
(import compiler_linux_asm_debug as dbg)
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_reader as reader)
(import compiler_linux_asm_symbols as sym)
(import compiler_object_archive as archive)
(import compiler_x64_encode_bytes as enc)
(import compiler_x64_mir_debug as mir_dbg)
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
  (TypeObject String)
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

;; Compact 16-byte typed x86-64 MIR instruction for direct binary emission.
;; Every opcode below is live-constructed by `compiler_x64_mir_leaf` and
;; live-encoded by `mir-emit-instr!`.
(define mir-op-mov-rr : i64
  0)
(define mir-op-mov-ri : i64
  1)
(define mir-op-mov-zx : i64
  2)
(define mir-op-mov-sx : i64
  3)
(define mir-op-load : i64
  4)
(define mir-op-store-r : i64
  5)
(define mir-op-store-i : i64
  6)
(define mir-op-lea-sym : i64
  7)
(define mir-op-lea-idx : i64
  8)
(define mir-op-alu-rr : i64
  9)
(define mir-op-alu-ri : i64
  10)
(define mir-op-imul-rr : i64
  11)
(define mir-op-imul-ri : i64
  12)
(define mir-op-shift-imm : i64
  13)
(define mir-op-shift-cl : i64
  14)
(define mir-op-neg : i64
  15)
(define mir-op-not : i64
  16)
(define mir-op-cmp-rr : i64
  17)
(define mir-op-cmp-ri : i64
  18)
(define mir-op-test-rr : i64
  19)
(define mir-op-test-ri : i64
  20)
(define mir-op-setcc : i64
  21)
(define mir-op-cmovcc : i64
  22)
(define mir-op-jmp : i64
  23)
(define mir-op-jcc : i64
  24)
(define mir-op-ret : i64
  25)
(define mir-op-load-sym : i64
  26)
(define mir-op-alu-rm : i64
  27)
(define mir-op-alu-rm-sym : i64
  28)
(define mir-op-cmp-mr : i64
  29)
(define mir-op-cmp-mi : i64
  30)
(define mir-op-xorps-zero : i64
  31)
(define mir-op-store-xmm : i64
  32)
(define mir-op-push-r : i64
  33)
(define mir-op-pop-r : i64
  34)
(define mir-op-leave : i64
  35)
(define mir-op-call-sym : i64
  36)
(define mir-op-jmp-sym : i64
  37)
(define mir-op-inc : i64
  38)
(define mir-op-dec : i64
  39)
(define mir-op-store-sym : i64
  40)
(define mir-op-test-mi : i64
  41)
(define mir-op-load-xmm : i64
  42)

;; `jmp *src1`.
(define mir-op-jmp-r : i64
  43)

;; Define symbol `imm` at this point of the instruction stream.
(define mir-op-label : i64
  44)

;; Name block `imm & 0xfffff` with symbol `imm >> 20` (no code).
(define mir-op-blk-label : i64
  45)

;; Table load `sym(,src2,1<<scale)`: `movl` (width 4) or `movswq` (width 2).
(define mir-op-load-sym-idx : i64
  46)

;; One-operand `src1` multiply/divide of %rax (cc: 0 mul, 1 imul, 2 div,
;; 3 idiv); writes %rax and %rdx.
(define mir-op-muldiv : i64
  47)

;; Sign-extend %rax into %rdx at `width` (cwd/cdq/cqto); dst is %rdx.
(define mir-op-cxt : i64
  48)

;; `jcc` (cc) to / definition of function-local label `imm`.
(define mir-op-jcc-local : i64
  49)
(define mir-op-local : i64
  50)

;; `imul sym(%rip), dst` (width 2, 4 or 8).
(define mir-op-imul-rm-sym : i64
  51)

;; Memory-destination ALU `cc` at `width` on `disp(src1,src2,scale)`: an
;; immediate packed as `mir-pack-disp-imm` (alu-mi), or register `dst` with
;; `imm` the displacement (alu-mr).
(define mir-op-alu-mi : i64
  52)
(define mir-op-alu-mr : i64
  53)

;; `ud2`: closes a Win64 body that ends in a noreturn call, so the call's
;; return address stays inside the function's `.pdata` range.
(define mir-op-ud2 : i64
  54)

;; Private, post-lowering call. Its immediate indexes anonymous assembler
;; labels, separate from every named function, extern and relocation.
(define mir-op-call-helper : i64
  55)

;; One past the last opcode.
(define mir-op-count : i64
  56)
(define mir-alu-add : i64
  0)
(define mir-alu-sub : i64
  1)
(define mir-alu-and : i64
  2)
(define mir-alu-or : i64
  3)
(define mir-alu-xor : i64
  4)
(define mir-alu-adc : i64
  5)
(define mir-shift-shl : i64
  0)
(define mir-shift-shr : i64
  1)
(define mir-shift-sar : i64
  2)
(define mir-shift-ror : i64
  3)
(define mir-no-reg : i64
  255)

;; For sym+off(%rip), mir-pack-disp-imm holds the symbol slot in the high
;; half and signed off in the low half. An immediate replaces off (then 0).
;; RIP has no index. Its unused scale records a spare GP register for any
;; separate LEA needed if the internal link yields to the host.
(define mir-rip-reg : i64
  254)

(defstruct MirInstr
  (op u8)
  (width u8)
  (cc u8)
  (dst u8)
  (src1 u8)
  (src2 u8)
  (scale u8)
  (flags u8)
  (imm i64))

(import (vector.vector MirInstr core) as mir_instrs)
(import (vector.vector i64 core) as mir_i64s)
(import (vector.vector String core) as mir_strings)

;; One located runtime abort site, in the order of the function's `call-sym`
;; instructions flagged 1, whose return address is the row's pc. `kind` is the
;; handler bit (1 bounds, 2 div); `path` names the source-path string `text`.
(defstruct MirAbortRow
  (kind i64)
  (loc i64)
  (path String)
  (text String))

(import (vector.vector MirAbortRow core) as mir_rows)

(defstruct MirFunctionUnit
  (symbol String)
  (helper i64)
  (function-section bool)
  (cold? bool)
  (align i64)
  (instr-start i64)
  (instr-len i64)
  (block-start i64)
  (block-count i64)
  (seh-push-count i64)
  (seh-stack-alloc i64)
  (seh-prolog-end i64)
  (row-start i64)
  (row-count i64)
  (debug-fn i64))

(import (vector.vector MirFunctionUnit core) as mir_fn_units)

(defstruct MirDataSinkData
  (home-arena i64)
  (coff bool)
  (prune-optional-literals bool)
  (has-default-data-global bool)
  (raw-bytes buf.ByteBufBuilder)
  (items data_items.Vec)
  (units data_units.Vec)
  (fn-instrs mir_instrs.Vec)
  (fn-block-starts mir_i64s.Vec)
  (fn-syms mir_strings.Vec)
  (fn-units mir_fn_units.Vec)
  (fn-rows mir_rows.Vec)
  (fn-fold mir_i64s.Vec)
  (fn-tail mir_i64s.Vec)
  (abort-kinds i64)
  (label-base i64)
  (debug mir_dbg.MirDebugSinkHandle))

(defstruct MirDataSinkHandle
  (address i64))

(defstruct MirObjectUnit
  (coff bool)
  (prune-optional-literals bool)
  (host-link bool)
  (legacy-asm String)
  (raw-bytes buf.ByteBufBuilder)
  (items data_items.Vec)
  (units data_units.Vec)
  (fn-instrs mir_instrs.Vec)
  (fn-block-starts mir_i64s.Vec)
  (fn-syms mir_strings.Vec)
  (fn-units mir_fn_units.Vec)
  (fn-rows mir_rows.Vec)
  (fn-fold mir_i64s.Vec)
  (fn-tail mir_i64s.Vec)
  (debug mir_dbg.MirDebugUnit))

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
        (data_units.new)
        (mir_instrs.new)
        (mir_i64s.new)
        (mir_strings.new)
        (mir_fn_units.new)
        (mir_rows.new)
        (mir_i64s.new)
        (mir_i64s.new)
        0
        0
        (mir_dbg.mir-debug-sink-new home)))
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

(define (mir-data-sink-debug [handle : MirDataSinkHandle]) : mir_dbg.MirDebugSinkHandle
  (unsafe
    (deref (mir-data-sink-ptr handle)).debug))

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

(define (mir-data-sink-push-type-object!
  [handle : MirDataSinkHandle]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (mir-data-sink-push-item-in-home! ptr (TypeObject (string.copy name))))))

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

(defstruct MirFnBuilder
  (instrs mir_instrs.Vec)
  (block-starts mir_i64s.Vec)
  (syms mir_strings.Vec)
  (rows mir_rows.Vec)
  (seh-push-count i64)
  (seh-stack-alloc i64)
  (seh-prolog-end i64)
  (labels i64)
  (thunk-keys mir_strings.Vec)
  (thunk-bodies mir_strings.Vec)
  (locs mir_i64s.Vec)
  (debug-fn i64))

(define (mir-fn-builder-new) : MirFnBuilder
  (mir-fn-builder-with-capacity 4))

;; A builder sized for `capacity` instructions up front, so lowering a whole
;; function does not regrow and recopy its instruction vector.
(define (mir-fn-builder-with-capacity [capacity : i64]) : MirFnBuilder
  (MirFnBuilder
    (mir_instrs.with-capacity capacity)
    (mir_i64s.new)
    (mir_strings.new)
    (mir_rows.new)
    -1
    0
    0
    0
    (mir_strings.new)
    (mir_strings.new)
    (mir_i64s.new)
    -1))

;; Queue a copy thunk for registration when the function commits.
(define (mir-fn-builder-add-thunk!
  [b : (&mut MirFnBuilder)]
  [key : (& str)]
  [body : (& str)]) : unit
  (mir_strings.push-ref! (&mut b.thunk-keys) (string.copy key))
  (mir_strings.push-ref! (&mut b.thunk-bodies) (string.copy body)))

;; A fresh function-local label id: a counter, never an instruction index,
;; since block compaction moves instructions after a label is taken.
(define (mir-fn-builder-new-label! [b : (&mut MirFnBuilder)]) : i64
  (let
    [k : i64 b.labels]
    (set! b.labels (+ k 1))
    k))

;; Attach an abort row to the `call` just pushed.
(define (mir-fn-builder-add-abort-row!
  [b : (&mut MirFnBuilder)]
  [kind : i64]
  [loc : i64]
  [path : (& str)]
  [text : (& str)]) : unit
  (set! (array-ref b.instrs.slots (- b.instrs.len 1)).flags (cast 1 : u8))
  (mir_rows.push-ref!
    (&mut b.rows)
    (MirAbortRow kind loc (string.copy path) (string.copy text))))

(define (mir-fn-builder-set-seh!
  [b : (&mut MirFnBuilder)]
  [push-count : i64]
  [stack-alloc : i64]
  [prolog-end : i64]) : unit
  (set! b.seh-push-count push-count)
  (set! b.seh-stack-alloc stack-alloc)
  (set! b.seh-prolog-end prolog-end))

(define (mir-fn-builder-push-instr!
  [b : (&mut MirFnBuilder)]
  [op : i64]
  [width : i64]
  [cc : i64]
  [dst : i64]
  [src1 : i64]
  [src2 : i64]
  [scale : i64]
  [flags : i64]
  [imm : i64]) : unit
  (mir_instrs.push-ref!
    (&mut b.instrs)
    (MirInstr
      (cast op : u8)
      (cast width : u8)
      (cast cc : u8)
      (cast dst : u8)
      (cast src1 : u8)
      (cast src2 : u8)
      (cast scale : u8)
      (cast flags : u8)
      imm)))

(define (mir-branch [op : i64] [cc : i64] [imm : i64]) : MirInstr
  (MirInstr
    (cast op : u8)
    (cast 0 : u8)
    (cast cc : u8)
    (cast 0 : u8)
    (cast 0 : u8)
    (cast 0 : u8)
    (cast 0 : u8)
    (cast 0 : u8)
    imm))

(define (mir-fn-builder-begin-block! [b : (&mut MirFnBuilder)]) : unit
  (mir_i64s.push-ref! (&mut b.block-starts) b.instrs.len))

;; --debug line rows: (instruction index, packed location) pairs, one per
;; location change; a later location at the same index replaces it.
(define (mir-fn-builder-note-loc! [b : (&mut MirFnBuilder)] [packed : i64]) : unit
  (let
    [n : i64 b.locs.len]
    (cond
      [(= packed 0) unit]
      [(and (> n 0) (= (array-ref b.locs.slots (- n 1)) packed)) unit]
      [(and (> n 0) (= (array-ref b.locs.slots (- n 2)) b.instrs.len))
        (set! (array-ref b.locs.slots (- n 1)) packed)]
      [else
        (mir_i64s.push-ref! (&mut b.locs) b.instrs.len)
        (mir_i64s.push-ref! (&mut b.locs) packed)])))

;; The first line row at an instruction index >= `start`.
(define (mir-fn-builder-loc-cursor [b : (& MirFnBuilder)] [start : i64]) : i64
  (let
    [k : i64 b.locs.len]
    (while (and (>= k 2) (>= (array-ref b.locs.slots (- k 2)) start))
      (-= k 2))
    k))

;; Compaction moved instructions: rows from cursor `k` at indexes <= `i` now
;; sit at `wp`. Returns the cursor past them.
(define (mir-fn-builder-remap-locs!
  [b : (&mut MirFnBuilder)]
  [k : i64]
  [i : i64]
  [wp : i64]) : i64
  (let
    [c : i64 k]
    (while (and (< c b.locs.len) (<= (array-ref b.locs.slots c) i))
      (set! (array-ref b.locs.slots c) wp)
      (+= c 2))
    c))

;; Keep the last line row of each instruction index, from cursor `k` on: the
;; others cover no code.
(define (mir-fn-builder-unique-locs! [b : (&mut MirFnBuilder)] [k : i64]) : unit
  (let
    [w : i64 k]
    [c : i64 k]
    (while (< c b.locs.len)
      (when
        (or
          (= (+ c 2) b.locs.len)
          (!= (array-ref b.locs.slots (+ c 2)) (array-ref b.locs.slots c)))
        (set! (array-ref b.locs.slots w) (array-ref b.locs.slots c))
        (set! (array-ref b.locs.slots (+ w 1)) (array-ref b.locs.slots (+ c 1)))
        (+= w 2))
      (+= c 2))
    (set! b.locs.len w)))

(define (mir-fn-builder-intern-sym! [b : (&mut MirFnBuilder)] [name : (& str)]) : i64
  (let
    [idx : i64 b.syms.len]
    (mir_strings.push-ref! (&mut b.syms) (string.copy name))
    idx))

(define (mir-pack-disp-imm [disp : i64] [val : i64]) : i64
  (bit-or (shl disp 32) (bit-and val 0xffffffff)))

(define (mir-unpack-disp [packed : i64]) : i64
  (cast (cast (shr packed 32) : i32) : i64))

(define (mir-unpack-imm [packed : i64] [width : i64]) : i64
  (let
    [lo : i64 (bit-and packed 0xffffffff)]
    (if (= width 8)
      (cast (cast lo : i32) : i64)
      lo)))

;; Memory operands `disp(src1,..)` whose `imm` holds an immediate, beside a
;; packed displacement when `flags` is set.
(define (mir-op-imm-mem? [op : i64]) : bool
  (or
    (= op mir-op-store-i)
    (= op mir-op-cmp-mi)
    (= op mir-op-test-mi)
    (= op mir-op-alu-mi)))

;; Opcodes with a memory operand based on `src1`.
(define (mir-op-mem? [op : i64]) : bool
  (or
    (mir-op-imm-mem? op)
    (= op mir-op-load)
    (= op mir-op-store-r)
    (= op mir-op-lea-idx)
    (= op mir-op-alu-rm)
    (= op mir-op-alu-mr)
    (= op mir-op-cmp-mr)
    (= op mir-op-load-xmm)
    (= op mir-op-store-xmm)))

(define (mir-instr-disp [ins : MirInstr]) : i64
  (cond
    [(= (cast ins.src1 : i64) mir-rip-reg)
      (if (mir-op-imm-mem? (cast ins.op : i64))
        0
        (mir-unpack-imm ins.imm 8))]
    [(not (mir-op-imm-mem? (cast ins.op : i64))) ins.imm]
    [(or (= (cast ins.op : i64) mir-op-alu-mi) (!= (cast ins.flags : i64) 0))
      (mir-unpack-disp ins.imm)]
    [else 0]))

;; The memory instruction `ins` at `delta` bytes more off register `base`.
(define (mir-instr-rebase [ins : MirInstr] [base : i64] [delta : i64]) : MirInstr
  (let
    [out : MirInstr ins]
    [disp : i64 (+ (mir-instr-disp ins) delta)]
    (set! out.src1 (cast base : u8))
    (if (mir-op-imm-mem? (cast ins.op : i64))
      (begin
        (set! out.imm (mir-pack-disp-imm disp (bit-and ins.imm 0xffffffff)))
        (set! out.flags (cast 1 : u8)))
      (set! out.imm disp))
    out))

(define (mir-instr-written-reg [ins : MirInstr]) : i64
  (let
    [opcode : i64 (cast ins.op : i64)]
    (cond
      [(or
          (= opcode mir-op-store-r)
          (= opcode mir-op-store-i)
          (= opcode mir-op-store-sym)
          (= opcode mir-op-cmp-rr)
          (= opcode mir-op-cmp-ri)
          (= opcode mir-op-cmp-mr)
          (= opcode mir-op-cmp-mi)
          (= opcode mir-op-test-rr)
          (= opcode mir-op-test-ri)
          (= opcode mir-op-test-mi)
          (= opcode mir-op-xorps-zero)
          (= opcode mir-op-load-xmm)
          (= opcode mir-op-store-xmm)
          (= opcode mir-op-jmp-r)
          (= opcode mir-op-label)
          (= opcode mir-op-blk-label)
          (= opcode mir-op-jcc-local)
          (= opcode mir-op-local)
          (= opcode mir-op-alu-mi)
          (= opcode mir-op-alu-mr)
          (= opcode mir-op-push-r)
          (= opcode mir-op-call-sym)
          (= opcode mir-op-call-helper)
          (= opcode mir-op-jmp-sym)
          (= opcode mir-op-jmp)
          (= opcode mir-op-jcc)
          (= opcode mir-op-ret)
          (= opcode mir-op-ud2))
        -1]
      [(= opcode mir-op-leave) abi.compiler-reg-id-rbp]
      [else (cast ins.dst : i64)])))

;; A plain sym(%rip) ends at the same rel32 field as the original LEA or
;; symbol load. Only an addend or a trailing immediate changes that reach.
;; Every MIR GP load overwrites all 64 bits, so it can address itself even
;; for byte/word extensions. A store or compare must keep its inputs intact.
(define (mir-host-addr-reg [ins : (& MirInstr)]) : i64
  (when (!= (cast ins.src1 : i64) mir-rip-reg) (return -1))
  (let
    [op (cast ins.op : i64)]
    (cond
      [(and (= (bit-and ins.imm 0xffffffff) 0) (not (mir-op-imm-mem? op))) -1]
      [(= op mir-op-load) (cast ins.dst : i64)]
      [else (cast ins.scale : i64)])))

(define (mir-fn-builder-clobber-gp [b : (& MirFnBuilder)]) : i64
  (mir-fn-builder-clobber-gp-in b 0 b.instrs.len))

;; GP registers written by instructions [lo, hi).
(define (mir-fn-builder-clobber-gp-in
  [b : (& MirFnBuilder)]
  [lo : i64]
  [hi : i64]) : i64
  (let
    [mask : i64 0]
    (for [i (iterator.range lo hi)]
      (let
        [ins (& (array-ref b.instrs.slots i))]
        [r : i64 (mir-instr-written-reg (deref ins))]
        (when (and (>= r 0) (< r 16)) (set! mask (bit-or mask (shl 1 r))))
        ;; IPRA must also cover the host link's address materialization.
        (when
          (= (cast ins.src1 : i64) mir-rip-reg)
          (let
            [base (mir-host-addr-reg ins)]
            (when (>= base 0) (set! mask (bit-or mask (shl 1 base))))))
        (when (= (cast ins.op : i64) mir-op-muldiv) (set! mask (bit-or mask 5)))))
    mask))

(define (mir-fn-builder-clobber-xmm [b : (& MirFnBuilder)]) : i64
  (let
    [mask : i64 0]
    (for [i (iterator.range 0 b.instrs.len)]
      (let
        [ins : MirInstr (array-ref b.instrs.slots i)]
        (when
          (or
            (= (cast ins.op : i64) mir-op-xorps-zero)
            (= (cast ins.op : i64) mir-op-load-xmm))
          (let
            [r : i64 (cast ins.dst : i64)]
            (when (and (>= r 0) (< r 16)) (set! mask (bit-or mask (shl 1 r))))))))
    mask))

;; Opcodes whose entire `imm` indexes the function's interned symbols.
(define mir-symbol-ops : i64
  (bit-or
    (bit-or
      (bit-or (shl 1 mir-op-lea-sym) (shl 1 mir-op-load-sym))
      (bit-or (shl 1 mir-op-alu-rm-sym) (shl 1 mir-op-store-sym)))
    (bit-or
      (bit-or (shl 1 mir-op-call-sym) (shl 1 mir-op-jmp-sym))
      (bit-or
        (bit-or (shl 1 mir-op-load-sym-idx) (shl 1 mir-op-imul-rm-sym))
        (shl 1 mir-op-label)))))

;; The symbol slot, or -1. Only a RIP operand carries a separate payload
;; (the addend or immediate) alongside the slot.
(define (mir-instr-sym [ins : (& MirInstr)]) : i64
  (cond
    [(= (cast ins.src1 : i64) mir-rip-reg) (mir-unpack-disp ins.imm)]
    [(!= (bit-and mir-symbol-ops (shl 1 (cast ins.op : i64))) 0) ins.imm]
    [else -1]))

(define (mir-sym-payload [ins : (& MirInstr)]) : i64
  (if (= (cast ins.src1 : i64) mir-rip-reg)
    (bit-and ins.imm 0xffffffff)
    0))

;; The instruction fields other than imm already match. Each use can have
;; its own symbol slot, even within a function.
(define (mir-same-imm?
  [syms : (& mir_strings.Vec)]
  [x : (& MirInstr)]
  [y : (& MirInstr)]) : bool
  (when (= x.imm y.imm) (return true))
  (let
    [idx (mir-instr-sym x)]
    (and
      (>= idx 0)
      (= (mir-sym-payload x) (mir-sym-payload y))
      (string.eq
        (& (array-ref syms.slots idx))
        (& (array-ref syms.slots (mir-instr-sym y)))))))

(define (mir-fn-builder-commit!
  [handle : MirDataSinkHandle]
  [symbol : (& str)]
  [function-section : bool]
  [cold? : bool]
  [align : i64]
  [b : (& MirFnBuilder)]) : unit
  (let
    [ptr : (MutPtr MirDataSinkData) (mir-data-sink-ptr handle)]
    [home : arena.Arena (mir-data-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [dst-instrs : mir_instrs.Vec (deref ptr).fn-instrs]
          [dst-blocks : mir_i64s.Vec (deref ptr).fn-block-starts]
          [dst-syms : mir_strings.Vec (deref ptr).fn-syms]
          [dst-units : mir_fn_units.Vec (deref ptr).fn-units]
          [dst-rows : mir_rows.Vec (deref ptr).fn-rows]
          [row-base : i64 dst-rows.len]
          [kinds : i64 (deref ptr).abort-kinds]
          [label-base : i64 (deref ptr).label-base]
          [instr-base : i64 dst-instrs.len]
          [block-base : i64 dst-blocks.len]
          [sym-base : i64 dst-syms.len]
          [fn-sym : String (string.copy symbol)]
          (for [i (iterator.range 0 b.syms.len)]
            (mir_strings.push-ref!
              (&mut dst-syms)
              (string.copy (& (array-ref b.syms.slots i)))))
          (for [i (iterator.range 0 b.block-starts.len)]
            (mir_i64s.push-ref!
              (&mut dst-blocks)
              (+ instr-base (array-ref b.block-starts.slots i))))
          (for [i (iterator.range 0 b.instrs.len)]
            (let
              [ins : MirInstr (array-ref b.instrs.slots i)]
              (when
                (!= (bit-and mir-symbol-ops (shl 1 (cast ins.op : i64))) 0)
                (set! ins.imm (+ sym-base ins.imm)))
              (when
                (= (cast ins.src1 : i64) mir-rip-reg)
                (set! ins.imm (+ (shl sym-base 32) ins.imm)))
              (when
                (= (cast ins.op : i64) mir-op-blk-label)
                (set! ins.imm (+ (shl sym-base 20) ins.imm)))
              (when
                (or
                  (= (cast ins.op : i64) mir-op-jcc-local)
                  (= (cast ins.op : i64) mir-op-local))
                (set! ins.imm (+ label-base ins.imm)))
              (mir_instrs.push-ref! (&mut dst-instrs) ins)))
          (for [i (iterator.range 0 b.rows.len)]
            (set! kinds (bit-or kinds (array-ref b.rows.slots i).kind))
            (mir_rows.push-ref!
              (&mut dst-rows)
              (MirAbortRow
                (array-ref b.rows.slots i).kind
                (array-ref b.rows.slots i).loc
                (string.copy (& (array-ref b.rows.slots i).path))
                (string.copy (& (array-ref b.rows.slots i).text)))))
          (mir_fn_units.push-ref!
            (&mut dst-units)
            (MirFunctionUnit
              fn-sym
              -1
              function-section
              cold?
              align
              instr-base
              b.instrs.len
              block-base
              b.block-starts.len
              b.seh-push-count
              b.seh-stack-alloc
              b.seh-prolog-end
              row-base
              b.rows.len
              b.debug-fn))
          (when
            (>= b.debug-fn 0)
            (mir_dbg.mir-debug-sink-set-fn-locs!
              (deref ptr).debug
              b.debug-fn
              (& b.locs)))
          (set! (deref ptr).fn-rows dst-rows)
          (set! (deref ptr).abort-kinds kinds)
          (set! (deref ptr).label-base (+ label-base b.labels))
          (set! (deref ptr).fn-instrs dst-instrs)
          (set! (deref ptr).fn-block-starts dst-blocks)
          (set! (deref ptr).fn-syms dst-syms)
          (set! (deref ptr).fn-units dst-units))))))

;; Abort handler kinds (1 bounds, 2 div, 4 shift) whose rows MIR functions record;
;; the legacy abort trailer defines their entry stubs.
(define (mir-data-sink-abort-kinds [address : i64]) : i64
  (if (= address 0)
    0
    (unsafe
      (deref (mir-data-sink-ptr (MirDataSinkHandle address))).abort-kinds)))

(define (mir-data-sink-abort-count [address : i64]) : i64
  (if (= address 0)
    0
    (unsafe
      (deref (mir-data-sink-ptr (MirDataSinkHandle address))).fn-rows.len)))

;; Every symbol the committed MIR functions of the sink at `address` (0: no
;; sink) reference: explicit roots for closed-executable runtime pruning.
(define (mir-data-sink-fn-syms-at [address : i64]) : mir_strings.Vec
  (if (= address 0)
    (mir_strings.new)
    (unsafe
      (deref (mir-data-sink-ptr (MirDataSinkHandle address))).fn-syms)))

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
        [fn-instrs : mir_instrs.Vec (deref ptr).fn-instrs]
        [fn-block-starts : mir_i64s.Vec (deref ptr).fn-block-starts]
        [fn-syms : mir_strings.Vec (deref ptr).fn-syms]
        [fn-units : mir_fn_units.Vec (deref ptr).fn-units]
        [fn-rows : mir_rows.Vec (deref ptr).fn-rows]
        [fn-fold : mir_i64s.Vec (deref ptr).fn-fold]
        [fn-tail : mir_i64s.Vec (deref ptr).fn-tail]
        [debug : mir_dbg.MirDebugUnit
          (mir_dbg.mir-debug-sink-finish (deref ptr).debug)]
        (set! (deref ptr).raw-bytes (buf.byte-buf-builder-new))
        (set! (deref ptr).items (data_items.new))
        (set! (deref ptr).units (data_units.new))
        (set! (deref ptr).fn-instrs (mir_instrs.new))
        (set! (deref ptr).fn-block-starts (mir_i64s.new))
        (set! (deref ptr).fn-syms (mir_strings.new))
        (set! (deref ptr).fn-units (mir_fn_units.new))
        (set! (deref ptr).fn-rows (mir_rows.new))
        (set! (deref ptr).fn-fold (mir_i64s.new))
        (set! (deref ptr).fn-tail (mir_i64s.new))
        (set! (deref ptr).abort-kinds 0)
        (set! (deref ptr).label-base 0)
        (MirObjectUnit
          (deref ptr).coff
          (deref ptr).prune-optional-literals
          false
          legacy-text
          raw
          items
          units
          fn-instrs
          fn-block-starts
          fn-syms
          fn-units
          fn-rows
          fn-fold
          fn-tail
          debug)))))

(define (mir-object-unit-from-legacy-text [coff : bool] [legacy-asm : String]) : MirObjectUnit
  (MirObjectUnit
    coff
    false
    false
    legacy-asm
    (buf.byte-buf-builder-new)
    (data_items.new)
    (data_units.new)
    (mir_instrs.new)
    (mir_i64s.new)
    (mir_strings.new)
    (mir_fn_units.new)
    (mir_rows.new)
    (mir_i64s.new)
    (mir_i64s.new)
    (mir_dbg.mir-debug-unit-empty)))

(define (mir-object-unit-function-count [object-unit : (& MirObjectUnit)]) : i64
  object-unit.fn-units.len)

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
        [(TypeObject name)
          (let
            [id : i64 (sym.named! (&mut image.table) name)]
            (when (< id 0) (return (Err "invalid symbol name")))
            (sym.set-symbol-type! (&mut image.table) id 1))]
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

;; Direct x86-64 machine code for one MIR instruction, encoded from its typed
;; fields without mnemonic text or operand structs. `fixup-at` is the offset
;; of a 32-bit field for `mir-instr-sym`, or -1: RIP-relative
;; when `fixup-pc`, else a sign-extended absolute address. Labels, direct
;; branches and calls stay on the layout's label, branch and rel32 APIs.
;; `compiler_x64_mir_encode_tests` checks every form against the AT&T text
;; encoder byte for byte.
(defstruct MirCode
  (bytes (Array u8 16))
  (len i64)
  (fixup-at i64)
  (fixup-pc bool)
  (valid bool))

(define (mir-code-new) : MirCode
  (MirCode (make-array u8 16) 0 -1 true true))

;; Empty `c` for the next instruction, keeping its byte buffer.
(define (mir-code-reset! [c : (&mut MirCode)]) : unit
  (set! c.len 0)
  (set! c.fixup-at -1)
  (set! c.fixup-pc true)
  (set! c.valid true))

(define (mir-code-byte! [c : (&mut MirCode)] [byte : i64]) : unit
  (set! (array-ref c.bytes c.len) (cast (bit-and byte 0xff) : u8))
  (+= c.len 1))

(define (mir-code-le! [c : (&mut MirCode)] [value : i64] [width : i64]) : unit
  (let
    [i : i64 0]
    (while (< i width)
      (mir-code-byte! c (shr value (* i 8)))
      (+= i 1))))

;; An immediate or displacement field that must fit `width` bytes, either as
;; a sign-extended value or as any bit pattern of the field.
(define (mir-code-field!
  [c : (&mut MirCode)]
  [value : i64]
  [width : i64]
  [signed : bool]) : unit
  (if (if signed
    (enc.signed-fit? value width)
    (enc.bit-pattern-fit? value width))
    (mir-code-le! c value width)
    (set! c.valid false)))

;; The operation-sized immediate: 64-bit operations sign-extend 32 bits.
(define (mir-code-imm! [c : (&mut MirCode)] [value : i64] [width : i64]) : unit
  (mir-code-field!
    c
    value
    (if (< width 4)
      width
      4)
    (= width 8)))

(define (mir-reg-bit [reg : i64]) : i64
  (bit-and (shr reg 3) 1))

;; Operand-size prefix, REX, the 0x0f escape and the opcode byte. `rex` holds
;; the R/X/B bits, width 8 adds REX.W, and `byte-rex` forces an empty REX for
;; the spl/bpl/sil/dil byte registers.
(define (mir-code-op!
  [c : (&mut MirCode)]
  [width : i64]
  [rex : i64]
  [byte-rex : bool]
  [map : i64]
  [opcode : i64]) : unit
  (let
    [r : i64
      (if (= width 8)
        (+ rex 8)
        rex)]
    (when (= width 2) (mir-code-byte! c 0x66))
    (when (or (> r 0) byte-rex) (mir-code-byte! c (+ 0x40 r)))
    (when (> map 0) (mir-code-byte! c 0x0f))
    (mir-code-byte! c opcode)))

;; Opcode with the register in its low three bits.
(define (mir-code-plus-r!
  [c : (&mut MirCode)]
  [width : i64]
  [opcode : i64]
  [reg : i64]) : unit
  (when (> reg 15) (set! c.valid false))
  (mir-code-op! c width (mir-reg-bit reg) false 0 (+ opcode (bit-and reg 7))))

;; Register-direct ModRM. `reg` is a register or an opcode-extension digit;
;; `reg-byte` / `rm-byte` mark width-1 register operands. Register numbers
;; above 15 have no legacy encoding.
(define (mir-code-rr!
  [c : (&mut MirCode)]
  [width : i64]
  [map : i64]
  [opcode : i64]
  [reg : i64]
  [reg-byte : bool]
  [rm : i64]
  [rm-byte : bool]) : unit
  (when (or (> reg 15) (> rm 15)) (set! c.valid false))
  (mir-code-op!
    c
    width
    (+ (* 4 (mir-reg-bit reg)) (mir-reg-bit rm))
    (or (and reg-byte (>= reg 4)) (and rm-byte (>= rm 4)))
    map
    opcode)
  (mir-code-byte! c (+ 0xc0 (+ (* (bit-and reg 7) 8) (bit-and rm 7)))))

;; Memory ModRM for `disp(base,idx,1<<scale)`. `idx` = `mir-no-reg` has no
;; index (%rsp cannot be one). Base -1 or mir-rip-reg selects RIP and -2 the
;; absolute `sym(,idx,1<<scale)`, each with a 32-bit symbol field. Register
;; numbers above 15 have no legacy encoding.
(define (mir-code-mem!
  [c : (&mut MirCode)]
  [width : i64]
  [map : i64]
  [opcode : i64]
  [reg : i64]
  [reg-byte : bool]
  [base : i64]
  [idx : i64]
  [scale : i64]
  [disp : i64]) : unit
  (when (> reg 15) (set! c.valid false))
  (let
    [rex-r : i64 (* 4 (mir-reg-bit reg))]
    [byte-rex : bool (and reg-byte (>= reg 4))]
    [reg-field : i64 (* (bit-and reg 7) 8)]
    (cond
      [(or (= base -1) (= base mir-rip-reg))
        (when (!= idx mir-no-reg) (set! c.valid false))
        (mir-code-op! c width rex-r byte-rex map opcode)
        (mir-code-byte! c (+ reg-field 5))
        (set! c.fixup-at c.len)
        (mir-code-le! c 0 4)]
      [(< base 0)
        (when (or (= idx 4) (> idx 15)) (set! c.valid false))
        (mir-code-op!
          c
          width
          (+ rex-r (* 2 (mir-reg-bit idx)))
          byte-rex
          map
          opcode)
        (mir-code-byte! c (+ reg-field 4))
        (mir-code-byte! c (+ (* scale 64) (+ (* (bit-and idx 7) 8) 5)))
        (set! c.fixup-at c.len)
        (set! c.fixup-pc false)
        (mir-code-le! c 0 4)]
      [else
        (let
          [b : i64 (bit-and base 7)]
          [has-idx : bool (!= idx mir-no-reg)]
          [use-sib : bool (or has-idx (= b 4))]
          [disp-width : i64
            (cond
              [(and (= disp 0) (!= b 5)) 0]
              [(enc.signed-fit? disp 1) 1]
              [else 4])]
          (when
            (or (> base 15) (= idx 4) (and has-idx (> idx 15)))
            (set! c.valid false))
          (mir-code-op!
            c
            width
            (+
              rex-r
              (+
                (if has-idx
                  (* 2 (mir-reg-bit idx))
                  0)
                (mir-reg-bit base)))
            byte-rex
            map
            opcode)
          (mir-code-byte!
            c
            (+
              (*
                (if (= disp-width 4)
                  2
                  disp-width)
                64)
              (+
                reg-field
                (if use-sib
                  4
                  b))))
          (when
            use-sib
            (mir-code-byte!
              c
              (if has-idx
                (+ (* scale 64) (+ (* (bit-and idx 7) 8) b))
                (+ 0x20 b))))
          (cond
            [(= disp-width 1) (mir-code-byte! c disp)]
            [(= disp-width 4) (mir-code-field! c disp 4 true)]
            [else (begin)]))])))

;; The sign-extended imm8 form of the 0x83 group, also for 16/32-bit
;; immediates that only differ in their high ones.
(define (mir-short-imm? [imm : i64] [width : i64]) : bool
  (and
    (> width 1)
    (or
      (enc.signed-fit? imm 1)
      (and
        (< width 8)
        (let
          [limit : i64 (shl (cast 1 : i64) (* width 8))]
          (and (>= imm (- limit 128)) (< imm limit)))))))

(define (mir-group-imm-opcode [width : i64] [short : bool]) : i64
  (cond [(= width 1) 0x80] [short 0x83] [else 0x81]))

(define (mir-code-group-imm!
  [c : (&mut MirCode)]
  [short : bool]
  [imm : i64]
  [width : i64]) : unit
  (if short
    (mir-code-byte! c imm)
    (mir-code-imm! c imm width)))

;; `op $imm, %reg` of the 0x80 group, with the short accumulator form.
(define (mir-code-group-imm-reg!
  [c : (&mut MirCode)]
  [width : i64]
  [group : i64]
  [imm : i64]
  [reg : i64]) : unit
  (let
    [short : bool (mir-short-imm? imm width)]
    (if (and (not short) (= reg 0))
      (mir-code-op!
        c
        width
        0
        false
        0
        (+
          (* group 8)
          (if (= width 1)
            4
            5)))
      (mir-code-rr!
        c
        width
        0
        (mir-group-imm-opcode width short)
        group
        false
        reg
        (= width 1)))
    (mir-code-group-imm! c short imm width)))

(define (mir-code-group-imm-mem!
  [c : (&mut MirCode)]
  [width : i64]
  [group : i64]
  [imm : i64]
  [base : i64]
  [idx : i64]
  [scale : i64]
  [disp : i64]) : unit
  (let
    [short : bool (mir-short-imm? imm width)]
    (mir-code-mem!
      c
      width
      0
      (mir-group-imm-opcode width short)
      group
      false
      base
      idx
      scale
      disp)
    (mir-code-group-imm! c short imm width)))

(define (mir-code-load!
  [c : (&mut MirCode)]
  [width : i64]
  [signed : bool]
  [dst : i64]
  [base : i64]
  [idx : i64]
  [scale : i64]
  [disp : i64]) : unit
  (cond
    [(= width 8) (mir-code-mem! c 8 0 0x8b dst false base idx scale disp)]
    [(= width 4)
      (if signed
        (mir-code-mem! c 8 0 0x63 dst false base idx scale disp)
        (mir-code-mem! c 4 0 0x8b dst false base idx scale disp))]
    [(= width 2)
      (if signed
        (mir-code-mem! c 8 1 0xbf dst false base idx scale disp)
        (mir-code-mem! c 4 1 0xb7 dst false base idx scale disp))]
    [signed (mir-code-mem! c 8 1 0xbe dst false base idx scale disp)]
    [else (mir-code-mem! c 4 1 0xb6 dst false base idx scale disp)]))

;; Byte stores and moves for widths other than 2, 4 and 8.
(define (mir-store-width [width : i64]) : i64
  (if (or (= width 8) (= width 4) (= width 2))
    width
    1))

(define (mir-code-store-reg!
  [c : (&mut MirCode)]
  [width : i64]
  [src : i64]
  [base : i64]
  [idx : i64]
  [scale : i64]
  [disp : i64]) : unit
  (let
    [w : i64 (mir-store-width width)]
    (mir-code-mem!
      c
      w
      0
      (if (= w 1)
        0x88
        0x89)
      src
      (= w 1)
      base
      idx
      scale
      disp)))

(define (mir-alu-group [alu : i64]) : i64
  (cond
    [(= alu mir-alu-add) 0]
    [(= alu mir-alu-sub) 5]
    [(= alu mir-alu-and) 4]
    [(= alu mir-alu-or) 1]
    [(= alu mir-alu-adc) 2]
    [else 6]))

(define (mir-shift-group [kind : i64]) : i64
  (cond
    [(= kind mir-shift-shl) 4]
    [(= kind mir-shift-shr) 5]
    [(= kind mir-shift-sar) 7]
    [else 1]))

;; Condition codes outside b/ae/e/ne/be/a/l/ge/le select g.
(define (mir-condition [cc : i64]) : i64
  (if (or (and (>= cc 2) (<= cc 7)) (and (>= cc 12) (<= cc 14)))
    cc
    15))

(define (mir-byte-lane [width : i64]) : i64
  (if (= width 1)
    0
    1))

;; Encode every non-branch MIR opcode; anything else leaves `c` invalid.
(define (mir-encode-instr! [c : (&mut MirCode)] [ins : (& MirInstr)]) : unit
  (let
    [opcode : i64 (cast ins.op : i64)]
    [width : i64 (cast ins.width : i64)]
    [cc : i64 (cast ins.cc : i64)]
    [dst : i64 (cast ins.dst : i64)]
    [src1 : i64 (cast ins.src1 : i64)]
    [src2 : i64 (cast ins.src2 : i64)]
    [scale : i64 (cast ins.scale : i64)]
    [flags : i64 (cast ins.flags : i64)]
    [imm : i64 ins.imm]
    [byte : bool (= width 1)]
    [lane : i64 (mir-byte-lane width)]
    ;; store-i / cmp-mi / test-mi pack a displacement beside the immediate.
    [disp : i64
      (if (!= flags 0)
        (mir-unpack-disp imm)
        0)]
    [val : i64
      (if (or (!= flags 0) (= src1 mir-rip-reg))
        (mir-unpack-imm imm width)
        imm)]
    (cond
      ;; `adc` is spelled `adcq`: its register operands must be 64-bit.
      [(and
          (or
            (= opcode mir-op-alu-rr)
            (= opcode mir-op-alu-ri)
            (= opcode mir-op-alu-rm)
            (= opcode mir-op-alu-rm-sym)
            (= opcode mir-op-alu-mr))
          (= cc mir-alu-adc)
          (!= width 8))
        (set! c.valid false)]
      [(= opcode mir-op-mov-rr)
        (mir-code-rr!
          c
          (if (= width 4)
            4
            8)
          0
          0x89
          src1
          false
          dst
          false)]
      [(= opcode mir-op-mov-ri)
        (cond
          [(and (= imm 0) (= flags 0))
            (mir-code-rr! c 4 0 0x31 dst false dst false)]
          [(and (>= imm 0) (<= imm 4294967295))
            (mir-code-plus-r! c 4 0xb8 dst)
            (mir-code-le! c imm 4)]
          [(enc.signed-fit? imm 4)
            (mir-code-rr! c 8 0 0xc7 0 false dst false)
            (mir-code-le! c imm 4)]
          [else
            (mir-code-plus-r! c 8 0xb8 dst)
            (mir-code-le! c imm 8)])]
      [(= opcode mir-op-mov-zx)
        (if byte
          (mir-code-rr! c 4 1 0xb6 dst false src1 true)
          (mir-code-rr! c 4 1 0xb7 dst false src1 false))]
      [(= opcode mir-op-mov-sx)
        (cond
          [byte (mir-code-rr! c 8 1 0xbe dst false src1 true)]
          [(= width 2) (mir-code-rr! c 8 1 0xbf dst false src1 false)]
          [else (mir-code-rr! c 8 0 0x63 dst false src1 false)])]
      [(= opcode mir-op-load)
        (mir-code-load! c width (!= flags 0) dst src1 src2 scale imm)]
      [(= opcode mir-op-load-sym)
        (mir-code-load! c width (!= flags 0) dst -1 mir-no-reg 0 0)]
      [(= opcode mir-op-store-r)
        (mir-code-store-reg! c width src2 src1 dst scale imm)]
      [(= opcode mir-op-store-sym)
        (mir-code-store-reg! c width src2 -1 mir-no-reg 0 0)]
      [(= opcode mir-op-store-i)
        (let
          [w : i64 (mir-store-width width)]
          (mir-code-mem!
            c
            w
            0
            (if (= w 1)
              0xc6
              0xc7)
            0
            false
            src1
            dst
            scale
            disp)
          (mir-code-imm! c val w))]
      [(= opcode mir-op-lea-sym)
        (mir-code-mem! c 8 0 0x8d dst false -1 mir-no-reg 0 0)]
      [(= opcode mir-op-lea-idx)
        (mir-code-mem! c 8 0 0x8d dst false src1 src2 scale imm)]
      [(= opcode mir-op-alu-rr)
        (mir-code-rr!
          c
          width
          0
          (+ (* (mir-alu-group cc) 8) lane)
          src1
          byte
          dst
          byte)]
      [(= opcode mir-op-alu-ri)
        (mir-code-group-imm-reg! c width (mir-alu-group cc) imm dst)]
      [(= opcode mir-op-alu-rm)
        (mir-code-mem!
          c
          width
          0
          (+ (* (mir-alu-group cc) 8) (+ lane 2))
          dst
          byte
          src1
          src2
          scale
          imm)]
      [(= opcode mir-op-alu-rm-sym)
        (mir-code-mem!
          c
          width
          0
          (+ (* (mir-alu-group cc) 8) (+ lane 2))
          dst
          byte
          -1
          mir-no-reg
          0
          0)]
      [(= opcode mir-op-alu-mr)
        (mir-code-mem!
          c
          width
          0
          (+ (* (mir-alu-group cc) 8) lane)
          dst
          byte
          src1
          src2
          scale
          imm)]
      [(= opcode mir-op-alu-mi)
        (mir-code-group-imm-mem!
          c
          (if (= cc mir-alu-adc)
            8
            width)
          (mir-alu-group cc)
          (mir-unpack-imm imm width)
          src1
          src2
          scale
          (mir-unpack-disp imm))]
      [(= opcode mir-op-imul-rm-sym)
        (if byte
          (set! c.valid false)
          (mir-code-mem! c width 1 0xaf dst false -1 mir-no-reg 0 0))]
      [(= opcode mir-op-muldiv)
        (if (or (= width 4) (= width 8))
          (mir-code-rr!
            c
            width
            0
            0xf7
            (if (< cc 3)
              (+ 4 cc)
              7)
            false
            src1
            false)
          (set! c.valid false))]
      [(= opcode mir-op-cxt)
        (when (= width 8) (mir-code-byte! c 0x48))
        (mir-code-byte! c 0x99)]
      [(= opcode mir-op-load-sym-idx)
        (if (= width 4)
          (mir-code-mem! c 4 0 0x8b dst false -2 src2 scale 0)
          (mir-code-mem! c 8 1 0xbf dst false -2 src2 scale 0))]
      [(= opcode mir-op-jmp-r) (mir-code-rr! c 4 0 0xff 4 false src1 false)]
      [(= opcode mir-op-imul-rr)
        (if byte
          (set! c.valid false)
          (mir-code-rr! c width 1 0xaf dst false src1 false))]
      [(= opcode mir-op-imul-ri)
        (if byte
          (set! c.valid false)
          (let
            [short : bool (mir-short-imm? imm width)]
            (mir-code-rr!
              c
              width
              0
              (if short
                0x6b
                0x69)
              dst
              false
              src1
              false)
            (mir-code-group-imm! c short imm width)))]
      [(= opcode mir-op-shift-imm)
        (cond
          [(and (= cc mir-shift-ror) (< width 4)) (set! c.valid false)]
          [(= imm 1)
            (mir-code-rr!
              c
              width
              0
              (+ 0xd0 lane)
              (mir-shift-group cc)
              false
              dst
              byte)]
          [else
            (mir-code-rr!
              c
              width
              0
              (+ 0xc0 lane)
              (mir-shift-group cc)
              false
              dst
              byte)
            (mir-code-field! c imm 1 false)])]
      [(= opcode mir-op-shift-cl)
        (if (and (= cc mir-shift-ror) (< width 4))
          (set! c.valid false)
          (mir-code-rr!
            c
            width
            0
            (+ 0xd2 lane)
            (mir-shift-group cc)
            false
            dst
            byte))]
      [(= opcode mir-op-neg) (mir-code-rr! c 8 0 0xf7 3 false dst false)]
      [(= opcode mir-op-not) (mir-code-rr! c 8 0 0xf7 2 false dst false)]
      [(= opcode mir-op-inc)
        (mir-code-rr! c width 0 (+ 0xfe lane) 0 false dst byte)]
      [(= opcode mir-op-dec)
        (mir-code-rr! c width 0 (+ 0xfe lane) 1 false dst byte)]
      [(= opcode mir-op-cmp-rr)
        (mir-code-rr! c width 0 (+ 0x38 lane) src2 byte src1 byte)]
      [(= opcode mir-op-cmp-ri) (mir-code-group-imm-reg! c width 7 imm src1)]
      [(= opcode mir-op-cmp-mr)
        (mir-code-mem! c width 0 (+ 0x38 lane) dst byte src1 src2 scale imm)]
      [(= opcode mir-op-cmp-mi)
        (mir-code-group-imm-mem! c width 7 val src1 src2 scale disp)]
      [(= opcode mir-op-test-rr)
        (mir-code-rr! c width 0 (+ 0x84 lane) src2 byte src1 byte)]
      [(= opcode mir-op-test-ri)
        (if (= src1 0)
          (mir-code-op! c width 0 false 0 (+ 0xa8 lane))
          (mir-code-rr! c width 0 (+ 0xf6 lane) 0 false src1 byte))
        (mir-code-imm! c imm width)]
      [(= opcode mir-op-test-mi)
        (mir-code-mem! c width 0 (+ 0xf6 lane) 0 false src1 dst scale disp)
        (mir-code-imm! c val width)]
      [(= opcode mir-op-setcc)
        (mir-code-rr! c 1 1 (+ 0x90 (mir-condition cc)) 0 false dst true)]
      [(= opcode mir-op-cmovcc)
        (mir-code-rr! c 8 1 (+ 0x40 (mir-condition cc)) dst false src1 false)]
      [(= opcode mir-op-xorps-zero)
        (mir-code-rr! c 16 1 0x57 dst false dst false)]
      [(= opcode mir-op-load-xmm)
        (mir-code-mem! c 16 1 0x10 dst false src1 src2 scale imm)]
      [(= opcode mir-op-store-xmm)
        (mir-code-mem! c 16 1 0x11 src2 false src1 dst scale imm)]
      [(= opcode mir-op-push-r) (mir-code-plus-r! c 4 0x50 src1)]
      [(= opcode mir-op-pop-r) (mir-code-plus-r! c 4 0x58 dst)]
      [(= opcode mir-op-ret) (mir-code-byte! c 0xc3)]
      [(= opcode mir-op-leave) (mir-code-byte! c 0xc9)]
      [(= opcode mir-op-ud2)
        (mir-code-byte! c 0x0f)
        (mir-code-byte! c 0x0b)]
      [else (set! c.valid false)])))

;; Encoded size of `ins` in bytes: direct calls and tail jumps take a rel32,
;; labels nothing, and block/local jumps are sized by the layout (0 here).
(define (mir-instr-bytes [ins : (& MirInstr)]) : i64
  (let
    [opcode : i64 (cast ins.op : i64)]
    (cond
      [(or
          (= opcode mir-op-call-sym)
          (= opcode mir-op-jmp-sym)
          (= opcode mir-op-call-helper))
        5]
      [(or
          (= opcode mir-op-jmp)
          (= opcode mir-op-jcc)
          (= opcode mir-op-jcc-local)
          (= opcode mir-op-label)
          (= opcode mir-op-blk-label)
          (= opcode mir-op-local))
        0]
      [else
        (let
          [code (mir-code-new)]
          (mir-encode-instr! (&mut code) ins)
          code.len)])))

;; Local label `k` (rebased to a unit-wide label count at commit).
(define (mir-local-name [k : i64]) : String
  (str_cat.str-cat ".Lmir_l" (string.int->string k)))

(define (mir-emit-instr!
  [image : (&mut asm.Image)]
  [ins : (& MirInstr)]
  [block-labels : (& (__tl_dyn-array i64))]
  [helpers : (& (__tl_dyn-array i64))]
  [fn-syms : (& mir_strings.Vec)]) : asm.Status
  (let
    [opcode : i64 (cast ins.op : i64)]
    (cond
      [(= opcode mir-op-jmp)
        (asm.emit-branch-direct! image 0xeb (array-ref block-labels ins.imm))]
      [(= opcode mir-op-label)
        (asm.define-label-id!
          image
          (sym.named! (&mut image.table) (& (array-ref fn-syms.slots ins.imm))))]
      [(= opcode mir-op-blk-label) (Ok unit)]
      [(= opcode mir-op-jcc-local)
        (asm.emit-branch-direct!
          image
          (+ 0x70 (cast ins.cc : i64))
          (sym.intern! (&mut image.table) (& (mir-local-name ins.imm))))]
      [(= opcode mir-op-local)
        (asm.define-label-id!
          image
          (sym.intern! (&mut image.table) (& (mir-local-name ins.imm))))]
      [(= opcode mir-op-jcc)
        (asm.emit-branch-direct!
          image
          (+ 0x70 (cast ins.cc : i64))
          (array-ref block-labels ins.imm))]
      [(= opcode mir-op-call-helper)
        (asm.emit-call-direct! image (array-ref helpers ins.imm))]
      [(= opcode mir-op-call-sym)
        (asm.emit-call-direct!
          image
          (sym.named! (&mut image.table) (& (array-ref fn-syms.slots ins.imm))))]
      [(= opcode mir-op-jmp-sym)
        (asm.emit-jmp-sym-direct!
          image
          (sym.named! (&mut image.table) (& (array-ref fn-syms.slots ins.imm))))]
      [else
        (let
          [code (mir-code-new)]
          (mir-encode-instr! (&mut code) ins)
          (unless
            code.valid
            (return
              (Err
                (str_cat.str-cat
                  "mir: unencodable instruction opcode "
                  (string.int->string opcode)))))
          (asm.emit-code!
            image
            (& code.bytes)
            code.len
            code.fixup-at
            code.fixup-pc
            (if (< code.fixup-at 0)
              -1
              (sym.named!
                (&mut image.table)
                (& (array-ref fn-syms.slots (mir-instr-sym ins)))))
            (if (= (cast ins.src1 : i64) mir-rip-reg)
              (mir-instr-disp (deref ins))
              0)))])))

(define (mir-select-function-section!
  [image : (&mut asm.Image)]
  [fn-unit : (& MirFunctionUnit)]) : asm.Status
  (if (not fn-unit.function-section)
    (asm.select-section! image ".text" 0 0 0 -1 "")
    (if image.coff
      (let
        [key-id : i64 (sym.named! (&mut image.table) (& fn-unit.symbol))]
        (when (< key-id 0) (return (Err "missing COMDAT key")))
        (asm.select-coff-section! image ".text" 1 4 1 key-id))
      (let
        [name : String
          (str_cat.str-cat ".text." (mir-unquote-symbol (& fn-unit.symbol)))]
        (asm.select-elf-section! image (& name) 1 6)))))

(define (mir-defined? [image : (& asm.Image)] [name : (& str)]) : bool
  (let
    [id : i64 (sym.lookup-named (& image.table) name)]
    (and
      (>= id 0)
      (>= (array-ref image.table.entries.slots id).position.section 0))))

;; Define `name` at the current position unless it is already defined.
(define (mir-define-once! [image : (&mut asm.Image)] [name : (& str)]) : i64
  (let
    [id : i64 (sym.named! (&mut image.table) name)]
    (when
      (and
        (>= id 0)
        (< (array-ref image.table.entries.slots id).position.section 0))
      (match (asm.define-label-id! image id)
        [(Ok _) unit]
        [(Err _) (return -1)]))
    id))

;; The `.tl_abort_row` record of an executable object (no function sections):
;; the shared path string, its head and the `pc - ., location` row in the
;; path's row section (ELF: linked to a `.text` key; COFF: `.rdata$TLAS<path>`).
(define (mir-emit-abort-row!
  [image : (&mut asm.Image)]
  [row : (& MirAbortRow)]
  [pc : i64]) : asm.Status
  (let
    [pid : i64 (sym.named! (&mut image.table) (& row.path))]
    [key : String
      (str_cat.str-cat ".L_tl_abort_key" (string.copy (& row.path)))]
    [head : String
      (str_cat.str-cat ".L_tl_abort_head" (string.copy (& row.path)))]
    (when (< pid 0) (return (Err "invalid abort path")))
    (when
      (< (array-ref image.table.entries.slots pid).position.section 0)
      (try
        (if image.coff
          (asm.select-coff-section! image ".rdata" 1 0 0 -1)
          (asm.select-section! image ".rodata.str1.1" 1 50 1 -1 "")))
      (try (asm.define-label-id! image pid))
      (for [i (iterator.range 0 (string.string-length (& row.text)))]
        (try
          (asm.emit-data-le!
            image
            (cast (string.string-ref (& row.text) i) : i64)
            1)))
      (try (asm.emit-data-le! image 0 1)))
    (if image.coff
      (try
        (asm.select-coff-section!
          image
          (& (str_cat.str-cat ".rdata$TLAS" (string.copy (& row.path))))
          1
          0
          0
          -1))
      (begin
        (when
          (not (mir-defined? image (& key)))
          (try (asm.select-section! image ".text" 0 0 0 -1 ""))
          (when
            (< (mir-define-once! image (& key)) 0)
            (return (Err "abort key"))))
        (try (asm.select-section! image "tl_abort_sites" 1 130 0 -1 (& key)))))
    (try (asm.emit-align! image 4))
    (when
      (< (mir-define-once! image ".L_tl_abort_table") 0)
      (return (Err "abort table")))
    (when
      (not (mir-defined? image (& head)))
      (when (< (mir-define-once! image (& head)) 0) (return (Err "abort head")))
      (try (asm.emit-data-le! image 1 4))
      (try (asm.emit-data-expr! image (sym.Expression pid -2 0 "") 4)))
    (try (asm.emit-data-expr! image (sym.Expression pc -2 0 "") 4))
    (asm.emit-data-le! image row.loc 4)))

;; The label of shared-tail anchor instruction `k` (compiler_x64_mir_shrink).
(define (mir-anchor-id!
  [image : (&mut asm.Image)]
  [anchors : (&mut (__tl_dyn-array i64))]
  [k : i64]) : i64
  (when
    (< (array-ref anchors k) 0)
    (set! (array-ref anchors k) (sym.temporary! (&mut image.table))))
  (array-ref anchors k))

(define (mir-debug-kind [ins : (& MirInstr)]) : i64
  (let
    [opcode : i64 (cast ins.op : i64)]
    (cond
      [(= opcode mir-op-push-r) mir_dbg.mir-debug-kind-push]
      [(and
          (= opcode mir-op-mov-rr)
          (= (cast ins.dst : i64) abi.compiler-reg-id-rbp)
          (= (cast ins.src1 : i64) abi.compiler-reg-id-rsp))
        mir_dbg.mir-debug-kind-frame]
      [(and
          (= opcode mir-op-pop-r)
          (= (cast ins.dst : i64) abi.compiler-reg-id-rbp))
        mir_dbg.mir-debug-kind-leave]
      [(or
          (= opcode mir-op-ret)
          (= opcode mir-op-jmp-sym)
          (= opcode mir-op-jmp-r))
        mir_dbg.mir-debug-kind-exit]
      [else mir_dbg.mir-debug-kind-other])))

(define (mir-emit-function!
  [image : (&mut asm.Image)]
  [unwind-state : (&mut unwind.Unwind)]
  [debug : (&mut dbg.Debug)]
  [codeview : (&mut cv.Debug)]
  [object-unit : (& u MirObjectUnit)]
  [fn-unit : (& MirFunctionUnit)]
  [helpers : (& (__tl_dyn-array i64))]
  [anchors : (&mut (__tl_dyn-array i64))]) : asm.Status
  (try (mir-select-function-section! image fn-unit))
  (when (> fn-unit.align 1) (try (asm.emit-align! image fn-unit.align)))
  (let
    [fn-id : i64
      (if (< fn-unit.helper 0)
        (sym.named! (&mut image.table) (& fn-unit.symbol))
        (array-ref helpers fn-unit.helper))]
    [dbg? : bool (>= fn-unit.debug-fn 0)]
    [dst : mir_dbg.MirDebugEmit (mir_dbg.mir-debug-emit-none)]
    [seh? : bool (and image.coff (>= fn-unit.seh-push-count 0))]
    [ri : i64 fn-unit.row-start]
    [row-end : i64 (+ fn-unit.row-start fn-unit.row-count)]
    [row-labels : (__tl_dyn-array i64) (__tl_make-array i64 fn-unit.row-count)]
    (when (< fn-id 0) (return (Err "invalid function symbol")))
    (when
      (< fn-unit.helper 0)
      (sym.set-symbol-global! (&mut image.table) fn-id))
    (unless image.coff (sym.set-symbol-type! (&mut image.table) fn-id 2))
    (try (asm.define-label-id! image fn-id))
    (when
      dbg?
      (set!
        dst
        (mir_dbg.mir-debug-emit-begin!
          debug
          image
          (& object-unit.debug)
          fn-unit.debug-fn)))
    (when
      seh?
      (try
        (unwind.record!
          unwind-state
          image
          ".seh_proc"
          (& fn-unit.symbol)
          (arena.current)))
      (when
        (= fn-unit.seh-prolog-end 0)
        (try
          (unwind.record!
            unwind-state
            image
            ".seh_endprologue"
            ""
            (arena.current)))))
    (let
      [bcount : i64 fn-unit.block-count]
      [i-end : i64 (+ fn-unit.instr-start fn-unit.instr-len)]
      [block-labels : (__tl_dyn-array i64)
        (__tl_make-array
          i64
          (if (> bcount 0)
            bcount
            0))]
      (when
        (> bcount 0)
        (for [b (iterator.range 0 bcount)]
          (set! (array-ref block-labels b) -1))
        (for [k (iterator.range fn-unit.instr-start i-end)]
          (let
            [ins : MirInstr (array-ref object-unit.fn-instrs.slots k)]
            (when
              (= (cast ins.op : i64) mir-op-blk-label)
              (let
                [target : i64 (bit-and ins.imm 0xfffff)]
                [lid : i64
                  (sym.named!
                    (&mut image.table)
                    (& (array-ref object-unit.fn-syms.slots (shr ins.imm 20))))]
                (when
                  (or (< target 0) (>= target bcount) (< lid 0))
                  (return (Err "mir: invalid named block")))
                (when
                  (and
                    (>= (array-ref block-labels target) 0)
                    (!= (array-ref block-labels target) lid))
                  (return (Err "mir: block named twice")))
                (set! (array-ref block-labels target) lid)))))
        (for [k (iterator.range fn-unit.instr-start i-end)]
          (let
            [ins : MirInstr (array-ref object-unit.fn-instrs.slots k)]
            [op-code : i64 (cast ins.op : i64)]
            (when
              (or (= op-code mir-op-jmp) (= op-code mir-op-jcc))
              (let
                [target : i64 ins.imm]
                (when
                  (or (< target 0) (>= target bcount))
                  (return (Err "mir: invalid branch block target")))
                (when
                  (< (array-ref block-labels target) 0)
                  (set!
                    (array-ref block-labels target)
                    (sym.temporary! (&mut image.table)))))))))
      (for [b (iterator.range 0 bcount)]
        (when
          (>= (array-ref block-labels b) 0)
          (try (asm.define-label-id! image (array-ref block-labels b))))
        (let
          [lo : i64
            (array-ref
              object-unit.fn-block-starts.slots
              (+ fn-unit.block-start b))]
          [hi : i64
            (if (< (+ b 1) bcount)
              (array-ref
                object-unit.fn-block-starts.slots
                (+ fn-unit.block-start (+ b 1)))
              i-end)]
          [cut? : bool false]
          (for [k (iterator.range lo hi)]
            (let
              [ins : MirInstr (array-ref object-unit.fn-instrs.slots k)]
              [tail : i64
                (if (> (array-length anchors) 0)
                  (array-ref object-unit.fn-tail.slots k)
                  0)]
              [dkind : i64
                (if dbg?
                  (mir-debug-kind (& ins))
                  0)]
              (when cut? (continue))
              (when
                (> tail 0)
                (try
                  (asm.define-label-id! image (mir-anchor-id! image anchors k))))
              (when
                (< tail 0)
                (try
                  (asm.emit-branch-direct!
                    image
                    0xeb
                    (mir-anchor-id! image anchors (- -2 tail))))
                (set! cut? true)
                (continue))
              (when
                dbg?
                (mir_dbg.mir-debug-emit-before!
                  (&mut dst)
                  debug
                  codeview
                  image
                  (& object-unit.debug)
                  (- k fn-unit.instr-start)))
              (when
                (and
                  (= (cast ins.op : i64) mir-op-jmp)
                  (= (+ k 1) hi)
                  (> ins.imm b)
                  (< ins.imm bcount)
                  (=
                    (array-ref
                      object-unit.fn-block-starts.slots
                      (+ fn-unit.block-start ins.imm))
                    hi))
                (continue))
              ;; The host's layout is unbounded. Reuse the same MIR, labels
              ;; and clobber plan, but relocate only the base address.
              (when
                object-unit.host-link
                (let
                  [base (mir-host-addr-reg (& ins))]
                  (when
                    (>= base 0)
                    (let
                      [lea
                        (mir-branch mir-op-lea-sym 0 (mir-instr-sym (& ins)))]
                      (set! lea.width (cast 8 : u8))
                      (set! lea.dst (cast base : u8))
                      (try
                        (mir-emit-instr!
                          image
                          (& lea)
                          (& block-labels)
                          helpers
                          (& object-unit.fn-syms)))
                      (set! ins (mir-instr-rebase ins base 0))))))
              (try
                (mir-emit-instr!
                  image
                  (& ins)
                  (& block-labels)
                  helpers
                  (& object-unit.fn-syms)))
              (when
                dbg?
                (mir_dbg.mir-debug-emit-after!
                  (&mut dst)
                  debug
                  image
                  dkind
                  (cast ins.src1 : i64)))
              (when
                (and
                  (= (cast ins.op : i64) mir-op-call-sym)
                  (!= (cast ins.flags : i64) 0))
                (when
                  (>= ri row-end)
                  (return (Err "mir: abort call without row")))
                (let
                  [lid : i64 (sym.temporary! (&mut image.table))]
                  (try (asm.define-label-id! image lid))
                  (set! (array-ref row-labels (- ri fn-unit.row-start)) lid)
                  (+= ri 1)))
              (when
                (and seh? (= b 0))
                (let
                  [rel : i64 (- k fn-unit.instr-start)]
                  (when
                    (< rel fn-unit.seh-prolog-end)
                    (when
                      (< rel fn-unit.seh-push-count)
                      (try
                        (unwind.record!
                          unwind-state
                          image
                          ".seh_pushreg"
                          (&
                            (abi.compiler-abi-register-spelling
                              (cast ins.src1 : i64)))
                          (arena.current))))
                    (when
                      (and
                        (> fn-unit.seh-stack-alloc 0)
                        (= (+ rel 1) fn-unit.seh-prolog-end))
                      (try
                        (unwind.record!
                          unwind-state
                          image
                          ".seh_stackalloc"
                          (& (string.int->string fn-unit.seh-stack-alloc))
                          (arena.current))))
                    (when
                      (= (+ rel 1) fn-unit.seh-prolog-end)
                      (try
                        (unwind.record!
                          unwind-state
                          image
                          ".seh_endprologue"
                          ""
                          (arena.current))))))))))))
    (let
      [end-id : i64
        (if (< dst.fn 0)
          -1
          (sym.temporary! (&mut image.table)))]
      (when
        (>= end-id 0)
        (try (asm.define-label-id! image end-id))
        (try
          (mir_dbg.mir-debug-emit-end!
            (&mut dst)
            debug
            codeview
            image
            (& object-unit.debug)
            fn-unit.instr-len
            fn-id
            end-id)))
      (when
        seh?
        (try
          (unwind.record! unwind-state image ".seh_endproc" "" (arena.current))))
      (unless
        image.coff
        (sym.set-symbol-size!
          (&mut image.table)
          fn-id
          (asm.current-position image)))
      (when (!= ri row-end) (return (Err "mir: abort row without call")))
      (for [r (iterator.range 0 fn-unit.row-count)]
        (try
          (mir-emit-abort-row!
            image
            (& (array-ref object-unit.fn-rows.slots (+ fn-unit.row-start r)))
            (array-ref row-labels r))))
      (if (< dst.fn 0)
        (Ok unit)
        (mir_dbg.mir-debug-emit-backtrace-row!
          image
          (& dst)
          (& object-unit.debug)
          fn-id
          end-id
          (& (mir-unquote-symbol (& fn-unit.symbol)))
          fn-unit.function-section)))))

;; Symbols a non-branch field or an alias of the image names: their address
;; is observable, so such a function keeps its own body.
(define (mir-address-taken-ids [image : (& asm.Image)]) : (__tl_dyn-array bool)
  (let
    [count : i64 image.table.entries.len]
    [taken : (__tl_dyn-array bool) (__tl_make-array bool count)]
    (for [si (iterator.range 0 image.items.len)]
      (let
        [fixups (& (array-ref image.items.slots si).fixups)]
        (for [fi (iterator.range 0 fixups.len)]
          (let
            [field (& (array-ref fixups.slots fi))]
            (match field.intent
              [(BranchRelative) unit]
              [_ (mir-mark-expression! (&mut taken) (& field.expression))])))))
    (for [id (iterator.range 0 count)]
      (let
        [entry (& (array-ref image.table.entries.slots id))]
        (when
          entry.is-alias
          (mir-mark-expression! (&mut taken) (& entry.alias)))))
    taken))

(define (mir-mark-expression!
  [taken : (&mut (__tl_dyn-array bool))]
  [expression : (& sym.Expression)]) : unit
  (when
    (and
      (>= expression.positive 0)
      (< expression.positive (array-length taken)))
    (set! (array-ref taken expression.positive) true))
  (when
    (and
      (>= expression.negative 0)
      (< expression.negative (array-length taken)))
    (set! (array-ref taken expression.negative) true)))

;; A folded function is its kept twin's body under one more global symbol
;; (no code, SEH record or abort rows of its own).
(define (mir-emit-folded!
  [image : (&mut asm.Image)]
  [fn-unit : (& MirFunctionUnit)]
  [kept : (& MirFunctionUnit)]) : asm.Status
  (let
    [kept-id : i64 (sym.lookup-named (& image.table) (& kept.symbol))]
    [fn-id : i64 (sym.named! (&mut image.table) (& fn-unit.symbol))]
    (when
      (or
        (< kept-id 0)
        (< fn-id 0)
        (>= (array-ref image.table.entries.slots fn-id).position.section 0))
      (return (Err "mir: invalid folded function symbol")))
    (sym.set-symbol-global! (&mut image.table) fn-id)
    (set!
      (array-ref image.table.entries.slots fn-id).position
      (array-ref image.table.entries.slots kept-id).position)
    (unless
      image.coff
      (sym.set-symbol-type! (&mut image.table) fn-id 2)
      (sym.set-symbol-size!
        (&mut image.table)
        fn-id
        (sym.Position
          (array-ref image.table.entries.slots kept-id).size-origin.section
          (array-ref image.table.entries.slots kept-id).size-origin.fragment
          (array-ref image.table.entries.slots kept-id).size-origin.delta)))
    (Ok unit)))

;; `fn-fold` (compiler_x64_mir_shrink) names an earlier identical function
;; per folded function; the legacy text may still take its address.
(define (mir-emit-all-functions!
  [image : (&mut img asm.Image)]
  [unwind-state : (&mut unwind.Unwind)]
  [debug : (&mut dbg.Debug)]
  [codeview : (&mut cv.Debug)]
  [object-unit : (& u MirObjectUnit)]) : asm.Status
  (let
    [folds? : bool (> object-unit.fn-fold.len 0)]
    [taken : (__tl_dyn-array bool)
      (if folds?
        (mir-address-taken-ids image)
        (__tl_make-array bool 0))]
    [anchors : (__tl_dyn-array i64)
      (__tl_make-array i64 object-unit.fn-tail.len)]
    ;; The outliner appends consecutive helpers after all named functions.
    [n : i64 object-unit.fn-units.len]
    [helpers : (__tl_dyn-array i64)
      (__tl_make-array
        i64
        (if (= n 0)
          0
          (+ 1 (array-ref object-unit.fn-units.slots (- n 1)).helper)))]
    (for [h (iterator.range 0 (array-length helpers))]
      (set! (array-ref helpers h) (sym.temporary! (&mut image.table))))
    (for [k (iterator.range 0 object-unit.fn-tail.len)]
      (set! (array-ref anchors k) -1))
    (for [i (iterator.range 0 object-unit.fn-units.len)]
      (let
        [fn-unit : (& u MirFunctionUnit)
          (& (array-ref object-unit.fn-units.slots i))]
        [into : i64
          (if folds?
            (array-ref object-unit.fn-fold.slots i)
            -1)]
        [id : i64
          (if (>= into 0)
            (sym.lookup-named (& image.table) (& fn-unit.symbol))
            -1)]
        (if (and
          (>= into 0)
          (or (< id 0) (>= id (array-length taken)) (not (array-ref taken id))))
          (try
            (mir-emit-folded!
              image
              fn-unit
              (& (array-ref object-unit.fn-units.slots into))))
          (try
            (mir-emit-function!
              image
              unwind-state
              debug
              codeview
              object-unit
              fn-unit
              (& helpers)
              (&mut anchors))))))
    (Ok unit)))

(define (mir-object-unit-assemble-linux
  [object-unit : (& MirObjectUnit)]
  [archive? : bool]) : archive.ResultObject
  (let
    [parser (reader.new-reader)]
    (try
      (mir_dbg.apply-pre-parse-linux! (&mut parser.debug) (& object-unit.debug)))
    (when
      (> (string.string-length (& object-unit.legacy-asm)) 0)
      (try (reader.parse-final! (&mut parser) (& object-unit.legacy-asm))))
    (try
      (mir-emit-all-functions!
        (&mut parser.image)
        (&mut parser.unwind)
        (&mut parser.debug)
        (&mut parser.codeview)
        object-unit))
    (try (mir-emit-all-data! (&mut parser.image) object-unit))
    (try
      (asm.select-section! (&mut parser.image) ".note.GNU-stack" 0 0 0 -1 ""))
    (linux_asm.assemble-image (&mut parser.image) (& parser.debug) archive?)))

(define (mir-object-unit-assemble-windows
  [object-unit : (& MirObjectUnit)]
  [archive? : bool]) : archive.ResultObject
  (let
    [parser (reader.new-windows-reader)]
    (try
      (mir_dbg.apply-pre-parse-windows!
        (&mut parser.image)
        (&mut parser.codeview)
        (& object-unit.debug)))
    (when
      (> (string.string-length (& object-unit.legacy-asm)) 0)
      (try (reader.parse-final! (&mut parser) (& object-unit.legacy-asm))))
    (try
      (mir-emit-all-functions!
        (&mut parser.image)
        (&mut parser.unwind)
        (&mut parser.debug)
        (&mut parser.codeview)
        object-unit))
    (try
      (mir_dbg.apply-post-parse-windows!
        (&mut parser.codeview)
        (& object-unit.debug)))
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