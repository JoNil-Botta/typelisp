;; compiler_x64_mir_object.tl - Direct binary object unit and static data sink
;; for Linux ELF64 and Windows COFF64 assembly without .ascii/.byte/.quad text
;; serialization round-trips.
(import compiler_abi as abi)
(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as windows_asm)
(import compiler_backend_state as be_state)
(import compiler_coff_asm_unwind as unwind)
(import compiler_diagnostic)
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_reader as reader)
(import compiler_linux_asm_symbols as sym)
(import compiler_object_archive as archive)
(import compiler_x64_encode_operands as op)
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
  (function-section bool)
  (align i64)
  (instr-start i64)
  (instr-len i64)
  (block-start i64)
  (block-count i64)
  (seh-push-count i64)
  (seh-stack-alloc i64)
  (seh-prolog-end i64)
  (row-start i64)
  (row-count i64))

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
  (abort-kinds i64)
  (label-base i64)
  (debug mir_dbg.MirDebugSinkHandle))

(defstruct MirDataSinkHandle
  (address i64))

(defstruct MirObjectUnit
  (coff bool)
  (prune-optional-literals bool)
  (legacy-asm String)
  (raw-bytes buf.ByteBufBuilder)
  (items data_items.Vec)
  (units data_units.Vec)
  (fn-instrs mir_instrs.Vec)
  (fn-block-starts mir_i64s.Vec)
  (fn-syms mir_strings.Vec)
  (fn-units mir_fn_units.Vec)
  (fn-rows mir_rows.Vec)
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
  (thunk-bodies mir_strings.Vec))

(define (mir-fn-builder-new) : MirFnBuilder
  (MirFnBuilder
    (mir_instrs.new)
    (mir_i64s.new)
    (mir_strings.new)
    (mir_rows.new)
    -1
    0
    0
    0
    (mir_strings.new)
    (mir_strings.new)))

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

(define (mir-fn-builder-begin-block! [b : (&mut MirFnBuilder)]) : unit
  (mir_i64s.push-ref! (&mut b.block-starts) b.instrs.len))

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
          (= opcode mir-op-jmp-sym)
          (= opcode mir-op-jmp)
          (= opcode mir-op-jcc)
          (= opcode mir-op-ret))
        -1]
      [(= opcode mir-op-leave) abi.compiler-reg-id-rbp]
      [else (cast ins.dst : i64)])))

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
        [r : i64 (mir-instr-written-reg (array-ref b.instrs.slots i))]
        (when (and (>= r 0) (< r 16)) (set! mask (bit-or mask (shl 1 r))))
        (when
          (= (cast (array-ref b.instrs.slots i).op : i64) mir-op-muldiv)
          (set! mask (bit-or mask 5)))))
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

(define (mir-fn-builder-commit!
  [handle : MirDataSinkHandle]
  [symbol : (& str)]
  [function-section : bool]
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
                (or
                  (= (cast ins.op : i64) mir-op-lea-sym)
                  (= (cast ins.op : i64) mir-op-load-sym)
                  (= (cast ins.op : i64) mir-op-alu-rm-sym)
                  (= (cast ins.op : i64) mir-op-call-sym)
                  (= (cast ins.op : i64) mir-op-jmp-sym)
                  (= (cast ins.op : i64) mir-op-store-sym)
                  (= (cast ins.op : i64) mir-op-label)
                  (= (cast ins.op : i64) mir-op-load-sym-idx)
                  (= (cast ins.op : i64) mir-op-imul-rm-sym))
                (set! ins.imm (+ sym-base ins.imm)))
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
              function-section
              align
              instr-base
              b.instrs.len
              block-base
              b.block-starts.len
              b.seh-push-count
              b.seh-stack-alloc
              b.seh-prolog-end
              row-base
              b.rows.len))
          (set! (deref ptr).fn-rows dst-rows)
          (set! (deref ptr).abort-kinds kinds)
          (set! (deref ptr).label-base (+ label-base b.labels))
          (set! (deref ptr).fn-instrs dst-instrs)
          (set! (deref ptr).fn-block-starts dst-blocks)
          (set! (deref ptr).fn-syms dst-syms)
          (set! (deref ptr).fn-units dst-units))))))

;; Abort handler kinds (bit 1 bounds, 2 div) whose rows MIR functions record;
;; the legacy abort trailer defines their entry stubs.
(define (mir-data-sink-abort-kinds [address : i64]) : i64
  (if (= address 0)
    0
    (unsafe
      (deref (mir-data-sink-ptr (MirDataSinkHandle address))).abort-kinds)))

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
        (set! (deref ptr).abort-kinds 0)
        (set! (deref ptr).label-base 0)
        (MirObjectUnit
          (deref ptr).coff
          (deref ptr).prune-optional-literals
          legacy-text
          raw
          items
          units
          fn-instrs
          fn-block-starts
          fn-syms
          fn-units
          fn-rows
          debug)))))

(define (mir-object-unit-from-legacy-text [coff : bool] [legacy-asm : String]) : MirObjectUnit
  (MirObjectUnit
    coff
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

(define (mir-emit-op0! [image : (&mut asm.Image)] [name : (& str)]) : asm.Status
  (let
    [ops : (Array op.Operand 4)
      (array
        (op.empty-operand)
        (op.empty-operand)
        (op.empty-operand)
        (op.empty-operand))]
    (asm.emit-encoded! image name (& ops) 0)))

(define (mir-emit-op1!
  [image : (&mut asm.Image)]
  [name : (& str)]
  [a : op.Operand]) : asm.Status
  (let
    [ops : (Array op.Operand 4)
      (array a (op.empty-operand) (op.empty-operand) (op.empty-operand))]
    (asm.emit-encoded! image name (& ops) 1)))

(define (mir-emit-op2!
  [image : (&mut asm.Image)]
  [name : (& str)]
  [a : op.Operand]
  [b : op.Operand]) : asm.Status
  (let
    [ops : (Array op.Operand 4)
      (array a b (op.empty-operand) (op.empty-operand))]
    (asm.emit-encoded! image name (& ops) 2)))

(define (mir-emit-op3!
  [image : (&mut asm.Image)]
  [name : (& str)]
  [a : op.Operand]
  [b : op.Operand]
  [c : op.Operand]) : asm.Status
  (let
    [ops : (Array op.Operand 4) (array a b c (op.empty-operand))]
    (asm.emit-encoded! image name (& ops) 3)))

(define (mir-alu-name [alu : i64] [width : i64]) : String
  (cond
    [(= alu mir-alu-add)
      (cond
        [(= width 1) "addb"]
        [(= width 2) "addw"]
        [(= width 4) "addl"]
        [else "addq"])]
    [(= alu mir-alu-sub)
      (cond
        [(= width 1) "subb"]
        [(= width 2) "subw"]
        [(= width 4) "subl"]
        [else "subq"])]
    [(= alu mir-alu-and)
      (cond
        [(= width 1) "andb"]
        [(= width 2) "andw"]
        [(= width 4) "andl"]
        [else "andq"])]
    [(= alu mir-alu-or)
      (cond
        [(= width 1) "orb"]
        [(= width 2) "orw"]
        [(= width 4) "orl"]
        [else "orq"])]
    [(= alu mir-alu-adc) "adcq"]
    [else
      (cond
        [(= width 1) "xorb"]
        [(= width 2) "xorw"]
        [(= width 4) "xorl"]
        [else "xorq"])]))

(define (mir-shift-name [kind : i64] [width : i64]) : String
  (cond
    [(= kind mir-shift-shl)
      (cond
        [(= width 1) "shlb"]
        [(= width 2) "shlw"]
        [(= width 4) "shll"]
        [else "shlq"])]
    [(= kind mir-shift-shr)
      (cond
        [(= width 1) "shrb"]
        [(= width 2) "shrw"]
        [(= width 4) "shrl"]
        [else "shrq"])]
    [(= kind mir-shift-sar)
      (cond
        [(= width 1) "sarb"]
        [(= width 2) "sarw"]
        [(= width 4) "sarl"]
        [else "sarq"])]
    [else (cond [(= width 4) "rorl"] [else "rorq"])]))

(define (mir-setcc-name [cc : i64]) : String
  (match cc
    [2 "setb"]
    [3 "setae"]
    [4 "sete"]
    [5 "setne"]
    [6 "setbe"]
    [7 "seta"]
    [12 "setl"]
    [13 "setge"]
    [14 "setle"]
    [_ "setg"]))

(define (mir-cmovcc-name [cc : i64]) : String
  (match cc
    [2 "cmovbq"]
    [3 "cmovaeq"]
    [4 "cmoveq"]
    [5 "cmovneq"]
    [6 "cmovbeq"]
    [7 "cmovaq"]
    [12 "cmovlq"]
    [13 "cmovgeq"]
    [14 "cmovleq"]
    [_ "cmovgq"]))

(define (mir-mem-operand [base : i64] [idx : i64] [scale : i64] [disp : i64]) : op.Operand
  (if (= idx mir-no-reg)
    (op.mem-base-disp base disp)
    (op.mem-sib-disp base idx scale disp)))

(define (mir-cmp-name [width : i64]) : String
  (cond
    [(= width 1) "cmpb"]
    [(= width 2) "cmpw"]
    [(= width 4) "cmpl"]
    [else "cmpq"]))

(define (mir-emit-load-mem!
  [image : (&mut asm.Image)]
  [mem : op.Operand]
  [dst : i64]
  [width : i64]
  [signed-flag : i64]) : asm.Status
  (cond
    [(= width 8) (mir-emit-op2! image "movq" mem (op.reg-operand dst 8))]
    [(= width 4)
      (if (!= signed-flag 0)
        (mir-emit-op2! image "movslq" mem (op.reg-operand dst 8))
        (mir-emit-op2! image "movl" mem (op.reg-operand dst 4)))]
    [(= width 2)
      (if (!= signed-flag 0)
        (mir-emit-op2! image "movswq" mem (op.reg-operand dst 8))
        (mir-emit-op2! image "movzwl" mem (op.reg-operand dst 4)))]
    [else
      (if (!= signed-flag 0)
        (mir-emit-op2! image "movsbq" mem (op.reg-operand dst 8))
        (mir-emit-op2! image "movzbl" mem (op.reg-operand dst 4)))]))

(define (pick-name [c : bool] [a : (& str)] [b : (& str)]) : String
  (if c
    (string.copy a)
    (string.copy b)))

;; Local label `k` (rebased to a unit-wide label count at commit).
(define (mir-local-name [k : i64]) : String
  (str_cat.str-cat ".Lmir_l" (string.int->string k)))

(define (mir-emit-instr!
  [image : (&mut asm.Image)]
  [ins : (& MirInstr)]
  [block-labels : (& (__tl_dyn-array i64))]
  [fn-syms : (& mir_strings.Vec)]) : asm.Status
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
    (cond
      [(= opcode mir-op-mov-rr)
        (if (= width 4)
          (mir-emit-op2!
            image
            "movl"
            (op.reg-operand src1 4)
            (op.reg-operand dst 4))
          (mir-emit-op2!
            image
            "movq"
            (op.reg-operand src1 8)
            (op.reg-operand dst 8)))]
      [(= opcode mir-op-mov-ri)
        (cond
          [(and (= imm 0) (= flags 0))
            (mir-emit-op2!
              image
              "xorl"
              (op.reg-operand dst 4)
              (op.reg-operand dst 4))]
          [(and (>= imm 0) (<= imm 4294967295))
            (mir-emit-op2!
              image
              "movl"
              (op.imm-operand imm)
              (op.reg-operand dst 4))]
          [(and (>= imm (- 0 2147483648)) (<= imm 2147483647))
            (mir-emit-op2!
              image
              "movq"
              (op.imm-operand imm)
              (op.reg-operand dst 8))]
          [else
            (mir-emit-op2!
              image
              "movabsq"
              (op.imm-operand imm)
              (op.reg-operand dst 8))])]
      [(= opcode mir-op-mov-zx)
        (if (= width 1)
          (mir-emit-op2!
            image
            "movzbl"
            (op.reg-operand src1 1)
            (op.reg-operand dst 4))
          (mir-emit-op2!
            image
            "movzwl"
            (op.reg-operand src1 2)
            (op.reg-operand dst 4)))]
      [(= opcode mir-op-mov-sx)
        (cond
          [(= width 1)
            (mir-emit-op2!
              image
              "movsbq"
              (op.reg-operand src1 1)
              (op.reg-operand dst 8))]
          [(= width 2)
            (mir-emit-op2!
              image
              "movswq"
              (op.reg-operand src1 2)
              (op.reg-operand dst 8))]
          [else
            (mir-emit-op2!
              image
              "movslq"
              (op.reg-operand src1 4)
              (op.reg-operand dst 8))])]
      [(= opcode mir-op-load)
        (mir-emit-load-mem!
          image
          (mir-mem-operand src1 src2 scale imm)
          dst
          width
          flags)]
      [(= opcode mir-op-load-sym)
        (mir-emit-load-mem!
          image
          (op.mem-rip-sym (string.copy (& (array-ref fn-syms.slots imm))))
          dst
          width
          flags)]
      [(= opcode mir-op-store-r)
        (let
          [mem (mir-mem-operand src1 dst scale imm)]
          (cond
            [(= width 8)
              (mir-emit-op2! image "movq" (op.reg-operand src2 8) mem)]
            [(= width 4)
              (mir-emit-op2! image "movl" (op.reg-operand src2 4) mem)]
            [(= width 2)
              (mir-emit-op2! image "movw" (op.reg-operand src2 2) mem)]
            [else (mir-emit-op2! image "movb" (op.reg-operand src2 1) mem)]))]
      [(= opcode mir-op-store-i)
        (let
          [disp : i64
            (if (!= flags 0)
              (mir-unpack-disp imm)
              0)]
          [val : i64
            (if (!= flags 0)
              (mir-unpack-imm imm width)
              imm)]
          [mem (mir-mem-operand src1 dst scale disp)]
          (cond
            [(= width 8) (mir-emit-op2! image "movq" (op.imm-operand val) mem)]
            [(= width 4) (mir-emit-op2! image "movl" (op.imm-operand val) mem)]
            [(= width 2) (mir-emit-op2! image "movw" (op.imm-operand val) mem)]
            [else (mir-emit-op2! image "movb" (op.imm-operand val) mem)]))]
      [(= opcode mir-op-lea-sym)
        (mir-emit-op2!
          image
          "leaq"
          (op.mem-rip-sym (string.copy (& (array-ref fn-syms.slots imm))))
          (op.reg-operand dst 8))]
      [(= opcode mir-op-lea-idx)
        (mir-emit-op2!
          image
          "leaq"
          (mir-mem-operand src1 src2 scale imm)
          (op.reg-operand dst 8))]
      [(= opcode mir-op-alu-rr)
        (mir-emit-op2!
          image
          (mir-alu-name cc width)
          (op.reg-operand src1 width)
          (op.reg-operand dst width))]
      [(= opcode mir-op-alu-ri)
        (mir-emit-op2!
          image
          (mir-alu-name cc width)
          (op.imm-operand imm)
          (op.reg-operand dst width))]
      [(= opcode mir-op-alu-rm)
        (mir-emit-op2!
          image
          (mir-alu-name cc width)
          (mir-mem-operand src1 src2 scale imm)
          (op.reg-operand dst width))]
      [(= opcode mir-op-alu-rm-sym)
        (mir-emit-op2!
          image
          (mir-alu-name cc width)
          (op.mem-rip-sym (string.copy (& (array-ref fn-syms.slots imm))))
          (op.reg-operand dst width))]
      [(= opcode mir-op-imul-rr)
        (mir-emit-op2!
          image
          (cond [(= width 2) "imulw"] [(= width 4) "imull"] [else "imulq"])
          (op.reg-operand src1 width)
          (op.reg-operand dst width))]
      [(= opcode mir-op-imul-ri)
        (mir-emit-op3!
          image
          (cond [(= width 2) "imulw"] [(= width 4) "imull"] [else "imulq"])
          (op.imm-operand imm)
          (op.reg-operand src1 width)
          (op.reg-operand dst width))]
      [(= opcode mir-op-shift-imm)
        (mir-emit-op2!
          image
          (mir-shift-name cc width)
          (op.imm-operand imm)
          (op.reg-operand dst width))]
      [(= opcode mir-op-shift-cl)
        (mir-emit-op2!
          image
          (mir-shift-name cc width)
          (op.reg-operand 1 1)
          (op.reg-operand dst width))]
      [(= opcode mir-op-neg)
        (mir-emit-op1! image "negq" (op.reg-operand dst 8))]
      [(= opcode mir-op-not)
        (mir-emit-op1! image "notq" (op.reg-operand dst 8))]
      [(= opcode mir-op-cmp-rr)
        (mir-emit-op2!
          image
          (mir-cmp-name width)
          (op.reg-operand src2 width)
          (op.reg-operand src1 width))]
      [(= opcode mir-op-cmp-ri)
        (mir-emit-op2!
          image
          (mir-cmp-name width)
          (op.imm-operand imm)
          (op.reg-operand src1 width))]
      [(= opcode mir-op-cmp-mr)
        (mir-emit-op2!
          image
          (mir-cmp-name width)
          (op.reg-operand dst width)
          (mir-mem-operand src1 src2 scale imm))]
      [(= opcode mir-op-cmp-mi)
        (let
          [disp : i64
            (if (!= flags 0)
              (mir-unpack-disp imm)
              0)]
          [val : i64
            (if (!= flags 0)
              (mir-unpack-imm imm width)
              imm)]
          (mir-emit-op2!
            image
            (mir-cmp-name width)
            (op.imm-operand val)
            (mir-mem-operand src1 src2 scale disp)))]
      [(= opcode mir-op-xorps-zero)
        (mir-emit-op2!
          image
          "xorps"
          (op.reg-operand dst 16)
          (op.reg-operand dst 16))]
      [(= opcode mir-op-load-xmm)
        (mir-emit-op2!
          image
          "movups"
          (mir-mem-operand src1 src2 scale imm)
          (op.reg-operand dst 16))]
      [(= opcode mir-op-jmp-r)
        (let
          [target : op.Operand (op.reg-operand src1 8)]
          (set! target.indirect true)
          (mir-emit-op1! image "jmp" target))]
      [(= opcode mir-op-label)
        (asm.define-label-id!
          image
          (sym.named! (&mut image.table) (& (array-ref fn-syms.slots imm))))]
      [(= opcode mir-op-blk-label) (Ok unit)]
      [(= opcode mir-op-alu-mi)
        (mir-emit-op2!
          image
          (mir-alu-name cc width)
          (op.imm-operand (mir-unpack-imm imm width))
          (mir-mem-operand src1 src2 scale (mir-unpack-disp imm)))]
      [(= opcode mir-op-alu-mr)
        (mir-emit-op2!
          image
          (mir-alu-name cc width)
          (op.reg-operand dst width)
          (mir-mem-operand src1 src2 scale imm))]
      [(= opcode mir-op-imul-rm-sym)
        (mir-emit-op2!
          image
          (cond [(= width 2) "imulw"] [(= width 4) "imull"] [else "imulq"])
          (op.mem-rip-sym (string.copy (& (array-ref fn-syms.slots imm))))
          (op.reg-operand dst width))]
      [(= opcode mir-op-muldiv)
        (mir-emit-op1!
          image
          (cond
            [(= cc 0) (pick-name (= width 8) "mulq" "mull")]
            [(= cc 1) (pick-name (= width 8) "imulq" "imull")]
            [(= cc 2) (pick-name (= width 8) "divq" "divl")]
            [else (pick-name (= width 8) "idivq" "idivl")])
          (op.reg-operand src1 width))]
      [(= opcode mir-op-cxt)
        (mir-emit-op0! image (pick-name (= width 8) "cqto" "cltd"))]
      [(= opcode mir-op-jcc-local)
        (asm.emit-branch-direct!
          image
          (+ 0x70 cc)
          (sym.intern! (&mut image.table) (& (mir-local-name imm))))]
      [(= opcode mir-op-local)
        (asm.define-label-id!
          image
          (sym.intern! (&mut image.table) (& (mir-local-name imm))))]
      [(= opcode mir-op-load-sym-idx)
        (let
          [mem : op.Operand (op.mem-sib-disp 0 src2 scale 0)]
          (set! mem.base -1)
          (set! mem.expression (string.copy (& (array-ref fn-syms.slots imm))))
          (if (= width 4)
            (mir-emit-op2! image "movl" mem (op.reg-operand dst 4))
            (mir-emit-op2! image "movswq" mem (op.reg-operand dst 8))))]
      [(= opcode mir-op-store-xmm)
        (mir-emit-op2!
          image
          "movups"
          (op.reg-operand src2 16)
          (mir-mem-operand src1 dst scale imm))]
      [(= opcode mir-op-test-rr)
        (mir-emit-op2!
          image
          (cond
            [(= width 1) "testb"]
            [(= width 2) "testw"]
            [(= width 4) "testl"]
            [else "testq"])
          (op.reg-operand src2 width)
          (op.reg-operand src1 width))]
      [(= opcode mir-op-test-ri)
        (mir-emit-op2!
          image
          (cond
            [(= width 1) "testb"]
            [(= width 2) "testw"]
            [(= width 4) "testl"]
            [else "testq"])
          (op.imm-operand imm)
          (op.reg-operand src1 width))]
      [(= opcode mir-op-setcc)
        (mir-emit-op1! image (mir-setcc-name cc) (op.reg-operand dst 1))]
      [(= opcode mir-op-cmovcc)
        (mir-emit-op2!
          image
          (mir-cmovcc-name cc)
          (op.reg-operand src1 8)
          (op.reg-operand dst 8))]
      [(= opcode mir-op-jmp)
        (asm.emit-branch-direct! image 0xeb (array-ref block-labels imm))]
      [(= opcode mir-op-jcc)
        (asm.emit-branch-direct! image (+ 0x70 cc) (array-ref block-labels imm))]
      [(= opcode mir-op-ret) (mir-emit-op0! image "ret")]
      [(= opcode mir-op-push-r)
        (mir-emit-op1! image "pushq" (op.reg-operand src1 8))]
      [(= opcode mir-op-pop-r)
        (mir-emit-op1! image "popq" (op.reg-operand dst 8))]
      [(= opcode mir-op-leave) (mir-emit-op0! image "leave")]
      [(= opcode mir-op-call-sym)
        (let
          [sid : i64
            (sym.named! (&mut image.table) (& (array-ref fn-syms.slots imm)))]
          (asm.emit-call-direct! image sid))]
      [(= opcode mir-op-jmp-sym)
        (let
          [sid : i64
            (sym.named! (&mut image.table) (& (array-ref fn-syms.slots imm)))]
          (asm.emit-jmp-sym-direct! image sid))]
      [(= opcode mir-op-inc)
        (mir-emit-op1!
          image
          (cond
            [(= width 1) "incb"]
            [(= width 2) "incw"]
            [(= width 4) "incl"]
            [else "incq"])
          (op.reg-operand dst width))]
      [(= opcode mir-op-dec)
        (mir-emit-op1!
          image
          (cond
            [(= width 1) "decb"]
            [(= width 2) "decw"]
            [(= width 4) "decl"]
            [else "decq"])
          (op.reg-operand dst width))]
      [(= opcode mir-op-store-sym)
        (let
          [mem : op.Operand
            (op.mem-rip-sym (string.copy (& (array-ref fn-syms.slots imm))))]
          (cond
            [(= width 8)
              (mir-emit-op2! image "movq" (op.reg-operand src2 8) mem)]
            [(= width 4)
              (mir-emit-op2! image "movl" (op.reg-operand src2 4) mem)]
            [(= width 2)
              (mir-emit-op2! image "movw" (op.reg-operand src2 2) mem)]
            [else (mir-emit-op2! image "movb" (op.reg-operand src2 1) mem)]))]
      [(= opcode mir-op-test-mi)
        (let
          [disp : i64
            (if (!= flags 0)
              (mir-unpack-disp imm)
              0)]
          [val : i64
            (if (!= flags 0)
              (mir-unpack-imm imm width)
              imm)]
          (mir-emit-op2!
            image
            (cond
              [(= width 1) "testb"]
              [(= width 2) "testw"]
              [(= width 4) "testl"]
              [else "testq"])
            (op.imm-operand val)
            (mir-mem-operand src1 dst scale disp)))]
      [else (Err "mir: unsupported instruction opcode")])))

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

(define (mir-emit-function!
  [image : (&mut asm.Image)]
  [unwind-state : (&mut unwind.Unwind)]
  [fn-idx : i64]
  [object-unit : (& MirObjectUnit)]
  [fn-unit : (& MirFunctionUnit)]) : asm.Status
  (try (mir-select-function-section! image fn-unit))
  (when (> fn-unit.align 1) (try (asm.emit-align! image fn-unit.align)))
  (let
    [fn-id : i64 (sym.named! (&mut image.table) (& fn-unit.symbol))]
    [seh? : bool (and image.coff (>= fn-unit.seh-push-count 0))]
    [ri : i64 fn-unit.row-start]
    [row-end : i64 (+ fn-unit.row-start fn-unit.row-count)]
    [row-labels : (__tl_dyn-array i64) (__tl_make-array i64 fn-unit.row-count)]
    (when (< fn-id 0) (return (Err "invalid function symbol")))
    (sym.set-symbol-global! (&mut image.table) fn-id)
    (unless image.coff (sym.set-symbol-type! (&mut image.table) fn-id 2))
    (try (asm.define-label-id! image fn-id))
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
                  (let
                    [lbl : String
                      (string.concat4-borrowed
                        ".Lmir_f"
                        (& (string.int->string fn-idx))
                        "_b"
                        (& (string.int->string target)))]
                    (set!
                      (array-ref block-labels target)
                      (sym.intern! (&mut image.table) (& lbl))))))))))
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
          (for [k (iterator.range lo hi)]
            (let
              [ins : MirInstr (array-ref object-unit.fn-instrs.slots k)]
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
              (try
                (mir-emit-instr!
                  image
                  (& ins)
                  (& block-labels)
                  (& object-unit.fn-syms)))
              (when
                (and
                  (= (cast ins.op : i64) mir-op-call-sym)
                  (!= (cast ins.flags : i64) 0))
                (when
                  (>= ri row-end)
                  (return (Err "mir: abort call without row")))
                (let
                  [lid : i64
                    (sym.intern!
                      (&mut image.table)
                      (&
                        (string.concat4-borrowed
                          ".Lmir_f"
                          (& (string.int->string fn-idx))
                          "_r"
                          (& (string.int->string ri)))))]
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
    (Ok unit)))

(define (mir-emit-all-functions!
  [image : (&mut img asm.Image)]
  [unwind-state : (&mut unwind.Unwind)]
  [object-unit : (& u MirObjectUnit)]) : asm.Status
  (for [i (iterator.range 0 object-unit.fn-units.len)]
    (try
      (mir-emit-function!
        image
        unwind-state
        i
        object-unit
        (& (array-ref object-unit.fn-units.slots i)))))
  (Ok unit))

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