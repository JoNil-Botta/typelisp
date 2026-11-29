;# benchmarks/vm_reg_interp/bench.tl - 24-opcode register-file bytecode VM.
;#
;# Equivalent to benchmarks/vm_reg_interp/baseline.c. Implements a 16-register,
;# 24-opcode VM decoding packed 32-bit instructions (op, rd, rs1, rs2,
;# imm12/imm16) over a heap-allocated >=64 KB 64-bit memory buffer, a 256-entry
;# lookup table, an indirect jump table, and an explicit call-frame stack. Each
;# round runs 3 deterministic bytecode programs (full-memory prefix-sum/diff
;# roundtrip, 8-state JTAB FSM with div/mod identity check, and recursive
;# divide-and-conquer range sum via CALL/RET), asserts per-program invariants,
;# and folds outputs into a wrapping 64-bit FNV-1a checksum.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector u32 core) as u32vec)
(import (vector.vector u64 core) as u64vec)
(import (vector.vector i64 core) as i64vec)

(define vm-hash-basis : u64
  0xcbf29ce484222325)
(define vm-hash-prime : u64
  1099511628211)
(define vm-max-frames : i64
  256)

(defstruct VmResult
  (value u64)
  (steps u64)
  (acc u64))

(define (vm-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) vm-hash-prime))

(define (vm-splitmix [x : u64]) : u64
  (let
    [z : u64 (+ x 0x9e3779b97f4a7c15)]
    (set! z (* (bit-xor z (shr z 30)) 0xbf58476d1ce4e5b9))
    (set! z (* (bit-xor z (shr z 27)) 0x94d049bb133111eb))
    (bit-xor z (shr z 31))))

(define (vm-r [op : u32] [rd : u32] [rs1 : u32] [rs2 : u32] [imm12 : u32]) : u32
  (bit-or
    (shl op 24)
    (bit-or
      (shl (bit-and rd 15) 20)
      (bit-or
        (shl (bit-and rs1 15) 16)
        (bit-or (shl (bit-and rs2 15) 12) (bit-and imm12 4095))))))

(define (vm-i [op : u32] [rd : u32] [rs1 : u32] [imm16 : u32]) : u32
  (bit-or
    (shl op 24)
    (bit-or
      (shl (bit-and rd 15) 20)
      (bit-or (shl (bit-and rs1 15) 16) (bit-and imm16 65535)))))

(define (vm-emit [code : (&mut code u32vec.Vec)] [ins : u32]) : i64
  (let
    [pos : i64 (u32vec.len (& code))]
    (u32vec.push! code ins)
    pos))

(define (vm-patch [code : (&mut code u32vec.Vec)] [pos : i64] [target : i64]) : unit
  (let
    [view (u32vec.view-mut code)]
    [old : u32 (array-ref view pos)]
    (set!
      (array-ref view pos)
      (bit-or (bit-and old 0xffff0000) (bit-and (cast target : u32) 65535)))))

(define (vm-zero-u64-vec [n : i64]) : u64vec.Vec
  (let
    [v : u64vec.Vec (u64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (vm-zero-i64-vec [n : i64]) : i64vec.Vec
  (let
    [v : i64vec.Vec (i64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (vm-clear-regs [regs : (&mut regs (Array u64 16))]) : unit
  (let
    [i : i64 0]
    (while (< i 16)
      (set! (array-ref regs i) 0)
      (set! i (+ i 1)))))

;; Opcodes 0..23:
;;  0:HALT 1:LOADI 2:ADDI 3:ADD 4:SUB 5:MUL 6:DIV 7:MOD 8:AND 9:OR 10:XOR
;; 11:SHL 12:SHR 13:CMPLT 14:JMP 15:BEQ 16:BNE 17:BLT 18:JTAB 19:CALL
;; 20:RET 21:LOAD 22:STORE 23:TACC
(define (vm-run
  [code : (& code (Slice u32))]
  [jtab : (& jtab (Slice i64))]
  [mem : (&mut mem (Slice u64))]
  [mem-mask : u64]
  [tbl : (& tbl (Slice u64))]
  [frame-ret : (&mut frame-ret (Slice i64))]
  [frame-dst : (&mut frame-dst (Slice i64))]
  [frame-save : (&mut frame-save (Slice u64))]
  [regs : (&mut regs (Array u64 16))]
  [acc-init : u64]) : VmResult
  (let
    [pc : i64 0]
    [sp : i64 0]
    [steps : u64 0]
    [acc : u64 acc-init]
    [running : i64 1]
    [ret-val : u64 0]
    (while (!= running 0)
      (let
        [ins : u32 (array-ref code pc)]
        [op : i64 (cast (shr ins 24) : i64)]
        [rd : i64 (cast (bit-and (shr ins 20) 15) : i64)]
        [rs1 : i64 (cast (bit-and (shr ins 16) 15) : i64)]
        [rs2 : i64 (cast (bit-and (shr ins 12) 15) : i64)]
        [imm16 : u64 (cast (bit-and ins 65535) : u64)]
        [imm12 : u64 (cast (bit-and ins 4095) : u64)]
        (set! pc (+ pc 1))
        (set! steps (+ steps 1))
        (match op
          [0
            (set! ret-val (array-ref regs rd))
            (set! running 0)]
          [1 (set! (array-ref regs rd) imm16)]
          [2
            (let
              [sext : u64
                (if (>= imm16 32768)
                  (bit-or imm16 0xffffffffffff0000)
                  imm16)]
              (set! (array-ref regs rd) (+ (array-ref regs rs1) sext)))]
          [3
            (set!
              (array-ref regs rd)
              (+ (array-ref regs rs1) (array-ref regs rs2)))]
          [4
            (set!
              (array-ref regs rd)
              (- (array-ref regs rs1) (array-ref regs rs2)))]
          [5
            (set!
              (array-ref regs rd)
              (* (array-ref regs rs1) (array-ref regs rs2)))]
          [6
            (let
              [d : u64 (array-ref regs rs2)]
              (set!
                (array-ref regs rd)
                (if (= d 0)
                  0
                  (/ (array-ref regs rs1) d))))]
          [7
            (let
              [d : u64 (array-ref regs rs2)]
              (set!
                (array-ref regs rd)
                (if (= d 0)
                  0
                  (% (array-ref regs rs1) d))))]
          [8
            (set!
              (array-ref regs rd)
              (bit-and (array-ref regs rs1) (array-ref regs rs2)))]
          [9
            (set!
              (array-ref regs rd)
              (bit-or (array-ref regs rs1) (array-ref regs rs2)))]
          [10
            (set!
              (array-ref regs rd)
              (bit-xor (array-ref regs rs1) (array-ref regs rs2)))]
          [11
            (let
              [sh : u64 (bit-and (+ (array-ref regs rs2) imm12) 63)]
              (set! (array-ref regs rd) (shl (array-ref regs rs1) sh)))]
          [12
            (let
              [sh : u64 (bit-and (+ (array-ref regs rs2) imm12) 63)]
              (set! (array-ref regs rd) (shr (array-ref regs rs1) sh)))]
          [13
            (set!
              (array-ref regs rd)
              (if (< (array-ref regs rs1) (array-ref regs rs2))
                1
                0))]
          [14 (set! pc (cast imm16 : i64))]
          [15
            (when
              (= (array-ref regs rd) (array-ref regs rs1))
              (set! pc (cast imm16 : i64)))]
          [16
            (when
              (!= (array-ref regs rd) (array-ref regs rs1))
              (set! pc (cast imm16 : i64)))]
          [17
            (when
              (< (array-ref regs rd) (array-ref regs rs1))
              (set! pc (cast imm16 : i64)))]
          [18
            (let
              [idx : i64
                (+
                  (cast imm12 : i64)
                  (cast (bit-and (array-ref regs rs1) (cast rs2 : u64)) : i64))]
              (set! pc (array-ref jtab idx)))]
          [19
            (when
              (>= sp vm-max-frames)
              (io.panic "vm_reg_interp: call stack overflow"))
            (let
              [base : i64 (* sp 4)]
              (set! (array-ref frame-ret sp) pc)
              (set! (array-ref frame-dst sp) rd)
              (set! (array-ref frame-save base) (array-ref regs 8))
              (set! (array-ref frame-save (+ base 1)) (array-ref regs 9))
              (set! (array-ref frame-save (+ base 2)) (array-ref regs 10))
              (set! (array-ref frame-save (+ base 3)) (array-ref regs 11))
              (set! sp (+ sp 1))
              (set! pc (cast imm16 : i64)))]
          [20
            (when (<= sp 0) (io.panic "vm_reg_interp: call stack underflow"))
            (let
              [val : u64 (array-ref regs rd)]
              (set! sp (- sp 1))
              (let
                [base : i64 (* sp 4)]
                [dst : i64 (array-ref frame-dst sp)]
                (set! (array-ref regs 8) (array-ref frame-save base))
                (set! (array-ref regs 9) (array-ref frame-save (+ base 1)))
                (set! (array-ref regs 10) (array-ref frame-save (+ base 2)))
                (set! (array-ref regs 11) (array-ref frame-save (+ base 3)))
                (set! (array-ref regs dst) val)
                (set! pc (array-ref frame-ret sp))))]
          [21
            (let
              [addr : i64
                (cast
                  (bit-and
                    (+ (+ (array-ref regs rs1) (array-ref regs rs2)) imm12)
                    mem-mask)
                  : i64)]
              (set! (array-ref regs rd) (array-ref mem addr)))]
          [22
            (let
              [addr : i64
                (cast
                  (bit-and
                    (+ (+ (array-ref regs rs1) (array-ref regs rs2)) imm12)
                    mem-mask)
                  : i64)]
              (set! (array-ref mem addr) (array-ref regs rd)))]
          [23
            (let
              [tidx : i64
                (cast (bit-and (+ (array-ref regs rs1) imm12) 255) : i64)]
              [nv : u64
                (+
                  (array-ref regs rd)
                  (bit-xor (array-ref regs rs2) (array-ref tbl tidx)))]
              (set! (array-ref regs rd) nv)
              (set! acc (* (bit-xor acc nv) vm-hash-prime)))]
          [_ (io.panic "vm_reg_interp: illegal opcode")])))
    (VmResult ret-val steps acc)))

;; Program 1: Fill VM memory, run in-place prefix sum + reverse difference
;; roundtrip, and verify recovered wrapping sum and XOR match originals.
(define (vm-build-prefix) : u32vec.Vec
  (let
    [c : u32vec.Vec (u32vec.with-capacity 64)]
    [lbl-fill : i64 0]
    [lbl-pref : i64 0]
    [lbl-diff : i64 0]
    [lbl-ver : i64 0]
    [p-f1 : i64 0]
    [p-f2 : i64 0]
    [lbl-fail : i64 0]
    (vm-emit (&mut c) (vm-i 1 15 0 0))
    (vm-emit (&mut c) (vm-i 1 2 0 0))
    (vm-emit (&mut c) (vm-i 1 3 0 39355))
    (vm-emit (&mut c) (vm-i 1 4 0 0))
    (vm-emit (&mut c) (vm-i 1 5 0 0))
    (vm-emit (&mut c) (vm-i 1 7 0 13))
    (vm-emit (&mut c) (vm-i 1 10 0 65535))
    (set! lbl-fill (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 5 1 1 3 0))
    (vm-emit (&mut c) (vm-i 2 1 1 10139))
    (vm-emit (&mut c) (vm-r 12 6 1 15 13))
    (vm-emit (&mut c) (vm-r 10 1 1 6 0))
    (vm-emit (&mut c) (vm-r 11 6 1 15 7))
    (vm-emit (&mut c) (vm-r 9 11 1 6 0))
    (vm-emit (&mut c) (vm-r 8 11 11 10 0))
    (vm-emit (&mut c) (vm-r 3 6 1 11 0))
    (vm-emit (&mut c) (vm-r 22 6 2 15 0))
    (vm-emit (&mut c) (vm-r 3 4 4 6 0))
    (vm-emit (&mut c) (vm-r 10 5 5 6 0))
    (vm-emit (&mut c) (vm-r 23 7 2 6 0))
    (vm-emit (&mut c) (vm-i 2 2 2 1))
    (vm-emit (&mut c) (vm-i 17 2 0 (cast lbl-fill : u32)))
    (vm-emit (&mut c) (vm-i 1 2 0 1))
    (vm-emit (&mut c) (vm-r 21 6 15 15 0))
    (set! lbl-pref (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 21 11 2 15 0))
    (vm-emit (&mut c) (vm-r 3 6 6 11 0))
    (vm-emit (&mut c) (vm-r 22 6 2 15 0))
    (vm-emit (&mut c) (vm-i 2 2 2 1))
    (vm-emit (&mut c) (vm-i 17 2 0 (cast lbl-pref : u32)))
    (vm-emit (&mut c) (vm-i 2 2 0 65535))
    (vm-emit (&mut c) (vm-i 1 3 0 0))
    (set! lbl-diff (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 21 6 2 15 0))
    (vm-emit (&mut c) (vm-i 2 11 2 65535))
    (vm-emit (&mut c) (vm-r 21 10 11 15 0))
    (vm-emit (&mut c) (vm-r 4 6 6 10 0))
    (vm-emit (&mut c) (vm-r 22 6 2 15 0))
    (vm-emit (&mut c) (vm-i 2 2 2 65535))
    (vm-emit (&mut c) (vm-i 16 2 3 (cast lbl-diff : u32)))
    (vm-emit (&mut c) (vm-i 1 2 0 0))
    (vm-emit (&mut c) (vm-i 1 8 0 0))
    (vm-emit (&mut c) (vm-i 1 9 0 0))
    (set! lbl-ver (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 21 6 2 15 0))
    (vm-emit (&mut c) (vm-r 3 8 8 6 0))
    (vm-emit (&mut c) (vm-r 10 9 9 6 0))
    (vm-emit (&mut c) (vm-i 2 2 2 1))
    (vm-emit (&mut c) (vm-i 17 2 0 (cast lbl-ver : u32)))
    (set! p-f1 (vm-emit (&mut c) (vm-i 16 8 4 0)))
    (set! p-f2 (vm-emit (&mut c) (vm-i 16 9 5 0)))
    (vm-emit (&mut c) (vm-i 1 14 0 1))
    (vm-emit (&mut c) (vm-i 0 7 0 0))
    (set! lbl-fail (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 1 14 0 0))
    (vm-emit (&mut c) (vm-i 0 14 0 0))
    (vm-patch (&mut c) p-f1 lbl-fail)
    (vm-patch (&mut c) p-f2 lbl-fail)
    c))

;; Program 2: 8-state indirect jump-table (JTAB) stream evaluator exercising
;; DIV/MOD identity checks, bitwise/shift ops, CMPLT, TACC, and mem updates.
(define (vm-build-jtab [jtab : (&mut jtab (Slice i64))]) : u32vec.Vec
  (let
    [c : u32vec.Vec (u32vec.with-capacity 96)]
    [lbl-loop : i64 0]
    [j0 : i64 0]
    [j1 : i64 0]
    [j2 : i64 0]
    [j3 : i64 0]
    [j4 : i64 0]
    [j5 : i64 0]
    [j6 : i64 0]
    [p-ok : i64 0]
    [lbl-tail : i64 0]
    (vm-emit (&mut c) (vm-i 1 15 0 0))
    (vm-emit (&mut c) (vm-i 1 2 0 0))
    (vm-emit (&mut c) (vm-i 1 10 0 48271))
    (vm-emit (&mut c) (vm-i 1 11 0 7))
    (vm-emit (&mut c) (vm-i 1 12 0 0))
    (vm-emit (&mut c) (vm-i 1 13 0 0))
    (set! lbl-loop (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 21 4 3 2 0))
    (vm-emit (&mut c) (vm-r 10 5 1 4 0))
    (vm-emit (&mut c) (vm-i 2 5 5 3))
    (vm-emit (&mut c) (vm-r 18 0 5 7 0))
    (set! (array-ref jtab 0) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 5 1 1 10 0))
    (vm-emit (&mut c) (vm-i 2 1 1 17))
    (vm-emit (&mut c) (vm-r 23 11 1 4 0))
    (set! j0 (vm-emit (&mut c) (vm-i 14 0 0 0)))
    (set! (array-ref jtab 1) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 1 9 0 15))
    (vm-emit (&mut c) (vm-r 8 6 4 9 0))
    (vm-emit (&mut c) (vm-i 2 6 6 3))
    (vm-emit (&mut c) (vm-r 6 7 1 6 0))
    (vm-emit (&mut c) (vm-r 3 1 7 4 0))
    (set! j1 (vm-emit (&mut c) (vm-i 14 0 0 0)))
    (set! (array-ref jtab 2) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 1 9 0 31))
    (vm-emit (&mut c) (vm-r 8 6 4 9 0))
    (vm-emit (&mut c) (vm-i 2 6 6 5))
    (vm-emit (&mut c) (vm-r 7 8 1 6 0))
    (vm-emit (&mut c) (vm-r 10 1 1 8 0))
    (vm-emit (&mut c) (vm-i 2 1 1 29))
    (set! j2 (vm-emit (&mut c) (vm-i 14 0 0 0)))
    (set! (array-ref jtab 3) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 11 7 1 15 5))
    (vm-emit (&mut c) (vm-r 12 8 4 15 3))
    (vm-emit (&mut c) (vm-r 9 1 7 8 0))
    (vm-emit (&mut c) (vm-r 22 1 3 2 0))
    (set! j3 (vm-emit (&mut c) (vm-i 14 0 0 0)))
    (set! (array-ref jtab 4) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 12 7 1 15 7))
    (vm-emit (&mut c) (vm-i 1 9 0 4095))
    (vm-emit (&mut c) (vm-r 8 8 4 9 0))
    (vm-emit (&mut c) (vm-r 4 1 7 8 0))
    (vm-emit (&mut c) (vm-r 23 11 2 1 1))
    (set! j4 (vm-emit (&mut c) (vm-i 14 0 0 0)))
    (set! (array-ref jtab 5) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 13 7 1 4 0))
    (vm-emit (&mut c) (vm-r 3 1 1 7 0))
    (vm-emit (&mut c) (vm-r 10 1 1 4 0))
    (vm-emit (&mut c) (vm-i 2 1 1 13))
    (set! j5 (vm-emit (&mut c) (vm-i 14 0 0 0)))
    (set! (array-ref jtab 6) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 5 7 4 10 0))
    (vm-emit (&mut c) (vm-r 10 1 1 7 0))
    (vm-emit (&mut c) (vm-r 22 1 3 2 1))
    (set! j6 (vm-emit (&mut c) (vm-i 14 0 0 0)))
    (set! (array-ref jtab 7) (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 1 9 0 63))
    (vm-emit (&mut c) (vm-r 8 6 4 9 0))
    (vm-emit (&mut c) (vm-i 2 6 6 7))
    (vm-emit (&mut c) (vm-r 6 7 1 6 0))
    (vm-emit (&mut c) (vm-r 7 8 1 6 0))
    (vm-emit (&mut c) (vm-r 5 9 7 6 0))
    (vm-emit (&mut c) (vm-r 3 9 9 8 0))
    (set! p-ok (vm-emit (&mut c) (vm-i 15 9 1 0)))
    (vm-emit (&mut c) (vm-i 2 13 13 1))
    (vm-patch (&mut c) p-ok (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 2 12 12 1))
    (vm-emit (&mut c) (vm-r 3 1 7 8 0))
    (vm-emit (&mut c) (vm-r 10 1 1 4 0))
    (set! lbl-tail (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 2 2 2 1))
    (vm-emit (&mut c) (vm-i 17 2 0 (cast lbl-loop : u32)))
    (vm-emit (&mut c) (vm-r 3 14 2 15 0))
    (vm-emit (&mut c) (vm-r 10 0 1 11 0))
    (vm-emit (&mut c) (vm-i 0 0 0 0))
    (vm-patch (&mut c) j0 lbl-tail)
    (vm-patch (&mut c) j1 lbl-tail)
    (vm-patch (&mut c) j2 lbl-tail)
    (vm-patch (&mut c) j3 lbl-tail)
    (vm-patch (&mut c) j4 lbl-tail)
    (vm-patch (&mut c) j5 lbl-tail)
    (vm-patch (&mut c) j6 lbl-tail)
    c))

;; Program 3: Recursive divide-and-conquer range sum via CALL/RET with explicit
;; frame stack, verified against an iterative sum over the same memory slice.
(define (vm-build-dc-sum) : u32vec.Vec
  (let
    [c : u32vec.Vec (u32vec.with-capacity 48)]
    [lbl-iter : i64 0]
    [p-top : i64 0]
    [lbl-dc : i64 0]
    [p-leaf : i64 0]
    [lbl-leaf : i64 0]
    [p-done : i64 0]
    [lbl-ll : i64 0]
    (vm-emit (&mut c) (vm-i 1 15 0 0))
    (vm-emit (&mut c) (vm-r 3 8 0 15 0))
    (vm-emit (&mut c) (vm-r 3 9 1 15 0))
    (vm-emit (&mut c) (vm-i 1 12 0 0))
    (vm-emit (&mut c) (vm-r 3 2 8 15 0))
    (set! lbl-iter (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 21 3 2 15 0))
    (vm-emit (&mut c) (vm-r 3 12 12 3 0))
    (vm-emit (&mut c) (vm-i 2 2 2 1))
    (vm-emit (&mut c) (vm-i 17 2 9 (cast lbl-iter : u32)))
    (vm-emit (&mut c) (vm-r 3 0 8 15 0))
    (vm-emit (&mut c) (vm-r 3 1 9 15 0))
    (set! p-top (vm-emit (&mut c) (vm-i 19 13 0 0)))
    (vm-emit (&mut c) (vm-i 0 13 0 0))
    (set! lbl-dc (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 4 2 1 0 0))
    (vm-emit (&mut c) (vm-i 1 3 0 9))
    (vm-emit (&mut c) (vm-r 13 4 2 3 0))
    (set! p-leaf (vm-emit (&mut c) (vm-i 16 4 15 0)))
    (vm-emit (&mut c) (vm-r 3 8 0 15 0))
    (vm-emit (&mut c) (vm-r 3 9 1 15 0))
    (vm-emit (&mut c) (vm-r 3 10 8 9 0))
    (vm-emit (&mut c) (vm-r 12 10 10 15 1))
    (vm-emit (&mut c) (vm-r 3 1 10 15 0))
    (vm-emit (&mut c) (vm-i 19 11 0 (cast lbl-dc : u32)))
    (vm-emit (&mut c) (vm-r 3 0 10 15 0))
    (vm-emit (&mut c) (vm-r 3 1 9 15 0))
    (vm-emit (&mut c) (vm-i 19 2 0 (cast lbl-dc : u32)))
    (vm-emit (&mut c) (vm-r 3 0 11 2 0))
    (vm-emit (&mut c) (vm-r 23 3 10 0 0))
    (vm-emit (&mut c) (vm-i 20 0 0 0))
    (set! lbl-leaf (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 1 2 0 0))
    (set! p-done (vm-emit (&mut c) (vm-i 15 0 1 0)))
    (set! lbl-ll (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-r 21 3 0 15 0))
    (vm-emit (&mut c) (vm-r 3 2 2 3 0))
    (vm-emit (&mut c) (vm-i 2 0 0 1))
    (vm-emit (&mut c) (vm-i 17 0 1 (cast lbl-ll : u32)))
    (vm-patch (&mut c) p-done (u32vec.len (& c)))
    (vm-emit (&mut c) (vm-i 20 2 0 0))
    (vm-patch (&mut c) p-top lbl-dc)
    (vm-patch (&mut c) p-leaf lbl-leaf)
    c))

(define (vm-bench [mem-words : i64] [rounds : i64]) : u64
  (when
    (or (< mem-words 8192) (!= (bit-and mem-words (- mem-words 1)) 0))
    (io.panic "vm_reg_interp: mem_words must be a power of two >= 8192"))
  (let
    [mem-mask : u64 (cast (- mem-words 1) : u64)]
    [mem : u64vec.Vec (vm-zero-u64-vec mem-words)]
    [tbl : u64vec.Vec (vm-zero-u64-vec 256)]
    [jtab : i64vec.Vec (vm-zero-i64-vec 16)]
    [frame-ret : i64vec.Vec (vm-zero-i64-vec vm-max-frames)]
    [frame-dst : i64vec.Vec (vm-zero-i64-vec vm-max-frames)]
    [frame-save : u64vec.Vec (vm-zero-u64-vec (* vm-max-frames 4))]
    [regs : (Array u64 16) (make-array u64 16)]
    [p1 : u32vec.Vec (vm-build-prefix)]
    [p2 : u32vec.Vec (vm-build-jtab (i64vec.view-mut (&mut jtab)))]
    [p3 : u32vec.Vec (vm-build-dc-sum)]
    [ti : i64 0]
    [acc : u64 vm-hash-basis]
    [round : i64 0]
    (while (< ti 256)
      (set!
        (array-ref (u64vec.view-mut (&mut tbl)) ti)
        (vm-splitmix (cast (+ ti 1) : u64)))
      (set! ti (+ ti 1)))
    (while (< round rounds)
      (let
        [seed : u64 (vm-mix acc (cast (+ round 1) : u64))]
        [jtab-iters : i64 (/ mem-words 2)]
        [dc-count : i64 (/ mem-words 4)]
        [dc-lo : i64
          (cast
            (bit-and (cast (* round 257) : u64) (cast (- dc-count 1) : u64))
            : i64)]
        (vm-clear-regs (&mut regs))
        (set! (array-ref regs 0) (cast mem-words : u64))
        (set! (array-ref regs 1) seed)
        (let
          [r1 : VmResult
            (vm-run
              (u32vec.view (& p1))
              (i64vec.view (& jtab))
              (u64vec.view-mut (&mut mem))
              mem-mask
              (u64vec.view (& tbl))
              (i64vec.view-mut (&mut frame-ret))
              (i64vec.view-mut (&mut frame-dst))
              (u64vec.view-mut (&mut frame-save))
              (&mut regs)
              acc)]
          (when
            (!= (array-ref regs 14) 1)
            (io.panic "vm_reg_interp: prog1 prefix/diff mismatch"))
          (set! acc (vm-mix (vm-mix r1.acc r1.value) r1.steps)))
        (vm-clear-regs (&mut regs))
        (set! (array-ref regs 0) (cast jtab-iters : u64))
        (set! (array-ref regs 1) acc)
        (set! (array-ref regs 3) (bit-and (cast (* round 137) : u64) mem-mask))
        (let
          [r2 : VmResult
            (vm-run
              (u32vec.view (& p2))
              (i64vec.view (& jtab))
              (u64vec.view-mut (&mut mem))
              mem-mask
              (u64vec.view (& tbl))
              (i64vec.view-mut (&mut frame-ret))
              (i64vec.view-mut (&mut frame-dst))
              (u64vec.view-mut (&mut frame-save))
              (&mut regs)
              acc)]
          (when
            (or
              (!= (array-ref regs 14) (cast jtab-iters : u64))
              (!= (array-ref regs 13) 0)
              (= (array-ref regs 12) 0))
            (io.panic "vm_reg_interp: prog2 jtab invariant failed"))
          (set! acc (vm-mix (vm-mix r2.acc r2.value) r2.steps)))
        (vm-clear-regs (&mut regs))
        (set! (array-ref regs 0) (cast dc-lo : u64))
        (set! (array-ref regs 1) (cast (+ dc-lo dc-count) : u64))
        (let
          [r3 : VmResult
            (vm-run
              (u32vec.view (& p3))
              (i64vec.view (& jtab))
              (u64vec.view-mut (&mut mem))
              mem-mask
              (u64vec.view (& tbl))
              (i64vec.view-mut (&mut frame-ret))
              (i64vec.view-mut (&mut frame-dst))
              (u64vec.view-mut (&mut frame-save))
              (&mut regs)
              acc)]
          (when
            (!= (array-ref regs 12) (array-ref regs 13))
            (io.panic "vm_reg_interp: prog3 recursive sum mismatch"))
          (set! acc (vm-mix (vm-mix r3.acc r3.value) r3.steps))))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [mem-words : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (vm-bench mem-words rounds))
    0))