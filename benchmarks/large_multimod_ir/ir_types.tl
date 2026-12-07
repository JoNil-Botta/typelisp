;# benchmarks/large_multimod_ir/ir_types.tl - Core typed IR data structures and constants.
(module ir_types)

(define ir-hash-basis : u64
  0xcbf29ce484222325)
(define ir-hash-prime : u64
  1099511628211)
(define op-const : i32
  0)
(define op-add : i32
  1)
(define op-sub : i32
  2)
(define op-mul : i32
  3)
(define op-xor : i32
  4)
(define op-and : i32
  5)
(define op-or : i32
  6)
(define op-shl : i32
  7)
(define op-shr : i32
  8)
(define op-cmp-lt : i32
  9)
(define op-cmp-eq : i32
  10)
(define op-select : i32
  11)
(define op-load : i32
  12)
(define op-store : i32
  13)
(define op-phi : i32
  14)
(define op-call-pure : i32
  15)
(define flag-live : u32
  1)
(define flag-const-val : u32
  2)
(define flag-hoisted : u32
  4)
(define flag-cse : u32
  8)
(define flag-strength : u32
  16)
(define flag-canon : u32
  32)
(define flag-lowered : u32
  64)
(define flag-side-effect : u32
  128)
(define ir-type-count : i32
  8)
(define ir-stage-count : i64
  180)

(defstruct IrTypeDesc
  (id i32)
  (width-bits i32)
  (align-bytes i32)
  (lanes i32)
  (kind i32)
  (flags u32)
  (abi-class i32)
  (cost-bias i32))

(defstruct IrInstr
  (id i32)
  (op i32)
  (ty i32)
  (block i32)
  (lhs i32)
  (rhs i32)
  (aux i64)
  (flags u32)
  (vreg i32)
  (cost i32)
  (stage-mark i32)
  (use-count i32))

(defstruct IrBlock
  (id i32)
  (start-idx i32)
  (len i32)
  (succ0 i32)
  (succ1 i32)
  (pred-count i32)
  (dom i32)
  (loop-depth i32)
  (exec-weight i32)
  (live-in u64)
  (live-out u64)
  (flags u32))

(defstruct IrVreg
  (id i32)
  (ty i32)
  (def-instr i32)
  (use-count i32)
  (loop-uses i32)
  (reg-class i32)
  (phys-reg i32)
  (spill-slot i32)
  (hint i32)
  (flags u32))

(defstruct IrEdge
  (src i32)
  (dst i32)
  (weight i32)
  (kind i32)
  (backedge i32)
  (flags u32))

(defstruct IrMirOp
  (opcode i32)
  (dst-reg i32)
  (src0-reg i32)
  (src1-reg i32)
  (imm i64)
  (block i32)
  (latency i32)
  (flags u32))

(defstruct IrWorkItem
  (instr-id i32)
  (block-id i32)
  (priority i32)
  (reason i32))

(defstruct IrGvnEntry
  (key u64)
  (instr-id i32)
  (epoch i32)
  (hits i32))

(defstruct IrStats
  (instrs-emitted i64)
  (instrs-folded i64)
  (instrs-cse i64)
  (instrs-dce i64)
  (instrs-licm i64)
  (instrs-strength i64)
  (instrs-peephole i64)
  (mir-emitted i64)
  (spills i64)
  (coalesces i64)
  (grow-events i64)
  (rehash-events i64)
  (stage-calls i64)
  (verify-passes i64)
  (round-count i64)
  (checksum u64))

(defstruct StageAcc
  (hash u64)
  (mask i64)
  (work i64))

(define (make-empty-type-desc) : IrTypeDesc
  (IrTypeDesc 0 0 0 0 0 0 0 0))

(define (make-empty-instr) : IrInstr
  (IrInstr 0 0 0 0 -1 -1 0 0 0 0 0 0))

(define (make-empty-block) : IrBlock
  (IrBlock 0 0 0 -1 -1 0 0 0 1 0 0 0))

(define (make-empty-vreg) : IrVreg
  (IrVreg 0 0 -1 0 0 0 -1 -1 -1 0))

(define (make-empty-edge) : IrEdge
  (IrEdge 0 0 0 0 0 0))

(define (make-empty-mir-op) : IrMirOp
  (IrMirOp 0 -1 -1 -1 0 0 1 0))

(define (make-empty-work-item) : IrWorkItem
  (IrWorkItem 0 0 0 0))

(define (make-empty-gvn-entry) : IrGvnEntry
  (IrGvnEntry 0 -1 0 0))

(define (make-empty-stats) : IrStats
  (IrStats 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 ir-hash-basis))