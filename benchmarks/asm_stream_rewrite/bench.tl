;# benchmarks/asm_stream_rewrite/bench.tl - Streaming assembly scanner, peephole
;# classifier, and emitter.
;#
;# Equivalent to benchmarks/asm_stream_rewrite/baseline.c. Synthesizes a
;# deterministic in-memory x86-64 AT&T assembly stream per round, scans and
;# parses each line into value-returned records (`OperandDesc` 48 B,
;# `ParsedLine` 80 B, `RewrittenLine` 240 B), applies single-line and pair
;# peephole rewrites with a 16-register stack-slot owner map, emits rewritten
;# assembly text into a growable `AsmBuf` via cold-tail `asm-buf-reserve!`
;# guards, checks exact line conservation and newline framing invariants, and
;# folds the emitted bytes into a wrapping 64-bit FNV-1a checksum.
(import stdlib.arena)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64 core) as i64vec)

(define asr-hash-basis : u64
  0xcbf29ce484222325)
(define asr-hash-prime : u64
  1099511628211)

;; Operand kinds.
(define op-none : i64
  0)
(define op-reg : i64
  1)
(define op-stack-mem : i64
  2)
(define op-imm : i64
  3)
(define op-sym : i64
  4)
(define op-reg-mem : i64
  5)

;; Line kinds.
(define lk-other : i64
  0)
(define lk-label : i64
  1)
(define lk-movq : i64
  2)
(define lk-movl : i64
  3)
(define lk-xorl : i64
  4)
(define lk-leaq : i64
  5)
(define lk-alu : i64
  6)
(define lk-jmp : i64
  7)
(define lk-jcc : i64
  8)
(define lk-call : i64
  9)
(define lk-ret : i64
  10)

;; Rewrite actions.
(define act-emit-orig : i64
  0)
(define act-drop : i64
  1)
(define act-mov-reg-reg : i64
  2)
(define act-mov-slot-reg : i64
  3)

;; 48 bytes (6 x i64)
(defstruct OperandDesc
  (start i64)
  (len i64)
  (kind i64)
  (reg-id i64)
  (disp i64)
  (flags i64))

;; 80 bytes (10 x i64)
(defstruct ParsedLine
  (line-start i64)
  (line-len i64)
  (mn-start i64)
  (mn-len i64)
  (op1-start i64)
  (op1-len i64)
  (op2-start i64)
  (op2-len i64)
  (kind i64)
  (flags i64))

;; 240 bytes (80 + 48 + 48 + 64)
(defstruct RewrittenLine
  (parsed ParsedLine)
  (src OperandDesc)
  (dst OperandDesc)
  (action i64)
  (out-op-kind i64)
  (new-src-reg i64)
  (new-dst-reg i64)
  (slot-key i64)
  (owner-mask i64)
  (line-index i64)
  (digest i64))

(defstruct AsmBuf
  (slots (__tl_dyn-array u8))
  (cap i64)
  (len i64))

(defstruct RewriteStats
  (total-lines i64)
  (emitted-lines i64)
  (dropped-lines i64)
  (rewritten-lines i64)
  (r10-base-slot i64)
  (r10-valid i64))

(define (asr-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) asr-hash-prime))

(define (asr-next-rng [state : u64]) : u64
  (+ (* state 6364136223846793005) 1442695040888963407))

(define (asr-reg-name [reg : i64]) : String
  (match reg
    [0 "%rax"]
    [1 "%rcx"]
    [2 "%rdx"]
    [3 "%rbx"]
    [4 "%rsp"]
    [5 "%rbp"]
    [6 "%rsi"]
    [7 "%rdi"]
    [8 "%r8"]
    [9 "%r9"]
    [10 "%r10"]
    [11 "%r11"]
    [12 "%r12"]
    [13 "%r13"]
    [14 "%r14"]
    [_ "%r15"]))

;; Growable assembly byte buffer mirroring `CompilerBackendAsmBuf`.
;; `asm-buf-reserve!` is the cold-tail grow guard called by the 9 append
;; helpers below (non-trap-calls > 0 / block-weight = 6).
(define (asm-buf-with-capacity [capacity : i64]) : AsmBuf
  (let
    [cap : i64
      (if (< capacity 64)
        64
        capacity)]
    (AsmBuf (__tl_make-array u8 cap) cap 0)))

(define (asm-buf-grow! [buf : (&mut buf AsmBuf)] [needed : i64]) : unit
  (let
    [doubled : i64 (* buf.cap 2)]
    [next-cap : i64
      (if (< doubled needed)
        needed
        doubled)]
    [bigger : (__tl_dyn-array u8) (__tl_make-array u8 next-cap)]
    [i : i64 0]
    (while (< i buf.len)
      (set! (array-ref bigger i) (array-ref buf.slots i))
      (set! i (+ i 1)))
    (set! buf.slots bigger)
    (set! buf.cap next-cap)))

(define (asm-buf-reserve! [buf : (&mut buf AsmBuf)] [needed : i64]) : unit
  (when (> needed buf.cap) (asm-buf-grow! buf needed)))

(define (asm-buf-copy-str!
  [buf : (&mut buf AsmBuf)]
  [off : i64]
  [s : (& s str)]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (set! (array-ref buf.slots (+ off i)) (cast (string.char-at s i) : u8))
      (set! i (+ i 1)))))

(define (asm-buf-append-byte! [buf : (&mut buf AsmBuf)] [b : u8]) : unit
  (let
    [off : i64 buf.len]
    (asm-buf-reserve! buf (+ off 1))
    (set! (array-ref buf.slots off) b)
    (set! buf.len (+ off 1))))

(define (asm-buf-append-str! [buf : (&mut buf AsmBuf)] [s : (& s str)]) : unit
  (let
    [n : i64 (string.string-length s)]
    [off : i64 buf.len]
    (when
      (> n 0)
      (asm-buf-reserve! buf (+ off n))
      (asm-buf-copy-str! buf off s n)
      (set! buf.len (+ off n)))))

(define (asm-buf-append-2!
  [buf : (&mut buf AsmBuf)]
  [a : (& a str)]
  [b : (& b str)]) : unit
  (let
    [na : i64 (string.string-length a)]
    [nb : i64 (string.string-length b)]
    [off : i64 buf.len]
    [total : i64 (+ na nb)]
    (asm-buf-reserve! buf (+ off total))
    (asm-buf-copy-str! buf off a na)
    (asm-buf-copy-str! buf (+ off na) b nb)
    (set! buf.len (+ off total))))

(define (asm-buf-append-3!
  [buf : (&mut buf AsmBuf)]
  [a : (& a str)]
  [b : (& b str)]
  [c : (& c str)]) : unit
  (let
    [na : i64 (string.string-length a)]
    [nb : i64 (string.string-length b)]
    [nc : i64 (string.string-length c)]
    [off : i64 buf.len]
    [total : i64 (+ na (+ nb nc))]
    (asm-buf-reserve! buf (+ off total))
    (asm-buf-copy-str! buf off a na)
    (asm-buf-copy-str! buf (+ off na) b nb)
    (asm-buf-copy-str! buf (+ off (+ na nb)) c nc)
    (set! buf.len (+ off total))))

(define (asm-buf-append-4!
  [buf : (&mut buf AsmBuf)]
  [a : (& a str)]
  [b : (& b str)]
  [c : (& c str)]
  [d : (& d str)]) : unit
  (let
    [na : i64 (string.string-length a)]
    [nb : i64 (string.string-length b)]
    [nc : i64 (string.string-length c)]
    [nd : i64 (string.string-length d)]
    [off : i64 buf.len]
    [total : i64 (+ na (+ nb (+ nc nd)))]
    (asm-buf-reserve! buf (+ off total))
    (asm-buf-copy-str! buf off a na)
    (asm-buf-copy-str! buf (+ off na) b nb)
    (asm-buf-copy-str! buf (+ off (+ na nb)) c nc)
    (asm-buf-copy-str! buf (+ off (+ na (+ nb nc))) d nd)
    (set! buf.len (+ off total))))

(define (asm-buf-append-5!
  [buf : (&mut buf AsmBuf)]
  [a : (& a str)]
  [b : (& b str)]
  [c : (& c str)]
  [d : (& d str)]
  [e : (& e str)]) : unit
  (let
    [na : i64 (string.string-length a)]
    [nb : i64 (string.string-length b)]
    [nc : i64 (string.string-length c)]
    [nd : i64 (string.string-length d)]
    [ne : i64 (string.string-length e)]
    [off : i64 buf.len]
    [total : i64 (+ na (+ nb (+ nc (+ nd ne))))]
    (asm-buf-reserve! buf (+ off total))
    (asm-buf-copy-str! buf off a na)
    (asm-buf-copy-str! buf (+ off na) b nb)
    (asm-buf-copy-str! buf (+ off (+ na nb)) c nc)
    (asm-buf-copy-str! buf (+ off (+ na (+ nb nc))) d nd)
    (asm-buf-copy-str! buf (+ off (+ na (+ nb (+ nc nd)))) e ne)
    (set! buf.len (+ off total))))

(define (asm-buf-append-uint! [buf : (&mut buf AsmBuf)] [val : i64]) : unit
  (let
    [digits : (Array u8 24) (make-array u8 24)]
    [n : i64 0]
    [x : i64 val]
    (if (= x 0)
      (begin
        (set! (array-ref digits 0) (cast 48 : u8))
        (set! n 1))
      (while (> x 0)
        (let
          [q : i64 (/ x 10)]
          [r : i64 (- x (* q 10))]
          (set! (array-ref digits n) (cast (+ 48 r) : u8))
          (set! n (+ n 1))
          (set! x q))))
    (let
      [off : i64 buf.len]
      [i : i64 0]
      (asm-buf-reserve! buf (+ off n))
      (while (< i n)
        (set! (array-ref buf.slots (+ off i)) (array-ref digits (- (- n 1) i)))
        (set! i (+ i 1)))
      (set! buf.len (+ off n)))))

(define (asm-buf-append-int! [buf : (&mut buf AsmBuf)] [val : i64]) : unit
  (if (< val 0)
    (begin
      (asm-buf-reserve! buf (+ buf.len 1))
      (set! (array-ref buf.slots buf.len) (cast 45 : u8))
      (set! buf.len (+ buf.len 1))
      (asm-buf-append-uint! buf (- 0 val)))
    (asm-buf-append-uint! buf val)))

(define (asm-buf-append-reg! [buf : (&mut buf AsmBuf)] [reg : i64]) : unit
  (let
    [name : String (asr-reg-name reg)]
    [n : i64 (string.string-length (& name))]
    [off : i64 buf.len]
    (asm-buf-reserve! buf (+ off n))
    (asm-buf-copy-str! buf off (& name) n)
    (set! buf.len (+ off n))))

(define (asm-buf-append-slot! [buf : (&mut buf AsmBuf)] [slot : i64]) : unit
  (let
    [off : i64 buf.len]
    (asm-buf-reserve! buf (+ off 16))
    (asm-buf-append-byte! buf (cast 45 : u8))
    (asm-buf-append-uint! buf slot)
    (asm-buf-append-str! buf "(%rbp)")))

(define (asm-buf-to-string [buf : (& buf AsmBuf)]) : String
  (unsafe
    (let
      [out : (MutPtr u8) (string.string-runtime-alloc buf.len)]
      [i : i64 0]
      (while (< i buf.len)
        (ptr-write! (ptr-offset out i) (array-ref buf.slots i))
        (set! i (+ i 1)))
      (string-from-bytes (ptr-cast out : (Ptr u8)) buf.len))))

;; Synthesize a realistic deterministic AT&T x86-64 assembly text stream.
(define (asr-generate-stream [nfuncs : i64] [seed : u64]) : String
  (let
    [buf : AsmBuf (asm-buf-with-capacity 2048)]
    [rng : u64 seed]
    [f : i64 0]
    (while (< f nfuncs)
      (asm-buf-append-str! (&mut buf) "    .globl fn_")
      (asm-buf-append-uint! (&mut buf) f)
      (asm-buf-append-byte! (&mut buf) (cast 10 : u8))
      (asm-buf-append-str! (&mut buf) "fn_")
      (asm-buf-append-uint! (&mut buf) f)
      (asm-buf-append-str! (&mut buf) ":\n")
      (asm-buf-append-str! (&mut buf) "    pushq %rbp\n")
      (asm-buf-append-str! (&mut buf) "    movq %rsp, %rbp\n")
      (asm-buf-append-str! (&mut buf) "    subq $")
      (asm-buf-append-uint! (&mut buf) (* (+ 4 (bit-and f 7)) 16))
      (asm-buf-append-str! (&mut buf) ", %rsp\n")
      (let
        [k : i64 0]
        (while (< k 14)
          (set! rng (asr-next-rng rng))
          (let
            [r : u64 (shr rng 16)]
            [pat : i64 (cast (% r 8) : i64)]
            [ra : i64 (cast (% (shr r 4) 12) : i64)]
            [rb : i64 (cast (% (shr r 9) 12) : i64)]
            [r1 : i64
              (if (or (= ra 4) (= ra 5) (= ra 10))
                (+ (bit-and ra 3) 6)
                ra)]
            [r2 : i64
              (if (or (= rb 4) (= rb 5) (= rb 10))
                (+ (bit-and rb 3) 8)
                rb)]
            [slot : i64 (* (+ 1 (cast (bit-and (shr r 14) 7) : i64)) 8)]
            (cond
              [(= pat 0)
                ;; Store-then-reload pair (triggers reload elision / self-move drop).
                (asm-buf-append-str! (&mut buf) "    movq ")
                (asm-buf-append-reg! (&mut buf) r1)
                (asm-buf-append-str! (&mut buf) ", ")
                (asm-buf-append-slot! (&mut buf) slot)
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))
                (asm-buf-append-str! (&mut buf) "    movq ")
                (asm-buf-append-slot! (&mut buf) slot)
                (asm-buf-append-str! (&mut buf) ", ")
                (asm-buf-append-reg! (&mut buf) r2)
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))]
              [(= pat 1)
                ;; Redundant self-move.
                (asm-buf-append-4!
                  (&mut buf)
                  "    movq "
                  (& (asr-reg-name r1))
                  ", "
                  (& (asr-reg-name r1)))
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))]
              [(= pat 2)
                ;; Redundant zext pair: xorl %eax, %eax ; movl %eax, %eax.
                (asm-buf-append-str! (&mut buf) "    xorl %eax, %eax\n")
                (asm-buf-append-str! (&mut buf) "    movl %eax, %eax\n")]
              [(= pat 3)
                ;; %r10 base fold pair: leaq -slot(%rbp), %r10 ; movq (%r10), %r2.
                (asm-buf-append-str! (&mut buf) "    leaq ")
                (asm-buf-append-slot! (&mut buf) slot)
                (asm-buf-append-str! (&mut buf) ", %r10\n")
                (asm-buf-append-str! (&mut buf) "    movq (%r10), ")
                (asm-buf-append-reg! (&mut buf) r2)
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))]
              [(= pat 4)
                ;; Fallthrough jump immediately followed by target label.
                (asm-buf-append-str! (&mut buf) "    jmp .L_")
                (asm-buf-append-uint! (&mut buf) f)
                (asm-buf-append-byte! (&mut buf) (cast 95 : u8))
                (asm-buf-append-uint! (&mut buf) k)
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))
                (asm-buf-append-str! (&mut buf) ".L_")
                (asm-buf-append-uint! (&mut buf) f)
                (asm-buf-append-byte! (&mut buf) (cast 95 : u8))
                (asm-buf-append-uint! (&mut buf) k)
                (asm-buf-append-str! (&mut buf) ":\n")]
              [(= pat 5)
                ;; ALU op + call (clobbers caller-saved registers).
                (asm-buf-append-5!
                  (&mut buf)
                  "    addq "
                  (& (asr-reg-name r1))
                  ", "
                  (& (asr-reg-name r2))
                  "\n")
                (asm-buf-append-str! (&mut buf) "    call helper_")
                (asm-buf-append-uint! (&mut buf) (bit-and (+ f k) 15))
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))]
              [(= pat 6)
                ;; Stack load + conditional branch + label.
                (asm-buf-append-str! (&mut buf) "    movq ")
                (asm-buf-append-slot! (&mut buf) slot)
                (asm-buf-append-str! (&mut buf) ", ")
                (asm-buf-append-reg! (&mut buf) r1)
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))
                (asm-buf-append-str! (&mut buf) "    jne .L_")
                (asm-buf-append-uint! (&mut buf) f)
                (asm-buf-append-byte! (&mut buf) (cast 95 : u8))
                (asm-buf-append-uint! (&mut buf) (+ k 1))
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))]
              [else
                ;; Plain reg-reg movq + subq.
                (asm-buf-append-5!
                  (&mut buf)
                  "    movq "
                  (& (asr-reg-name r1))
                  ", "
                  (& (asr-reg-name r2))
                  "\n")
                (asm-buf-append-str! (&mut buf) "    subq $8, ")
                (asm-buf-append-reg! (&mut buf) r2)
                (asm-buf-append-byte! (&mut buf) (cast 10 : u8))]))
          (set! k (+ k 1))))
      (asm-buf-append-str! (&mut buf) "    addq $")
      (asm-buf-append-uint! (&mut buf) (* (+ 4 (bit-and f 7)) 16))
      (asm-buf-append-str! (&mut buf) ", %rsp\n")
      (asm-buf-append-str! (&mut buf) "    popq %rbp\n")
      (asm-buf-append-str! (&mut buf) "    ret\n")
      (set! f (+ f 1)))
    (asm-buf-to-string (& buf))))

;; Parse register name from a borrowed string view.
(define (asr-parse-reg-id [tok : (& tok str)]) : i64
  (cond
    [(or (string.eq tok "%rax") (string.eq tok "%eax")) 0]
    [(or (string.eq tok "%rcx") (string.eq tok "%ecx")) 1]
    [(or (string.eq tok "%rdx") (string.eq tok "%edx")) 2]
    [(or (string.eq tok "%rbx") (string.eq tok "%ebx")) 3]
    [(string.eq tok "%rsp") 4]
    [(string.eq tok "%rbp") 5]
    [(or (string.eq tok "%rsi") (string.eq tok "%esi")) 6]
    [(or (string.eq tok "%rdi") (string.eq tok "%edi")) 7]
    [(string.eq tok "%r8") 8]
    [(string.eq tok "%r9") 9]
    [(string.eq tok "%r10") 10]
    [(string.eq tok "%r11") 11]
    [(string.eq tok "%r12") 12]
    [(string.eq tok "%r13") 13]
    [(string.eq tok "%r14") 14]
    [(string.eq tok "%r15") 15]
    [else -1]))

;; Parse a positive decimal integer inside `[start, start+len)` of `text`.
(define (asr-parse-uint-range [text : (& text str)] [start : i64] [len : i64]) : i64
  (let
    [acc : i64 0]
    [i : i64 0]
    (while (< i len)
      (let
        [c : i64 (cast (string.char-at text (+ start i)) : i64)]
        (when (and (>= c 48) (<= c 57)) (set! acc (+ (* acc 10) (- c 48)))))
      (set! i (+ i 1)))
    acc))

;; Value-returning 48 B OperandDesc parser using `string.substring-view`.
(define (asr-parse-operand [text : (& text str)] [start : i64] [len : i64]) : OperandDesc
  (if (<= len 0)
    (OperandDesc start 0 op-none -1 0 0)
    (let
      [view : (& text str) (string.substring-view text start len)]
      [c0 : i64 (cast (string.char-at view 0) : i64)]
      (cond
        [(= c0 37)
          ;; Register `%...`
          (let
            [rid : i64 (asr-parse-reg-id view)]
            (OperandDesc start len op-reg rid 0 1))]
        [(= c0 36)
          ;; Immediate `$...`
          (let
            [v : i64 (asr-parse-uint-range text (+ start 1) (- len 1))]
            (OperandDesc start len op-imm -1 v 2))]
        [(= c0 45)
          ;; Stack operand `-N(%rbp)`
          (let
            [p : i64 1]
            (while (and (< p len) (!= (cast (string.char-at view p) : i64) 40))
              (set! p (+ p 1)))
            (let
              [disp : i64 (asr-parse-uint-range text (+ start 1) (- p 1))]
              [is-rbp : bool
                (and
                  (< (+ p 5) len)
                  (string.eq
                    (string.substring-view text (+ start p) (- len p))
                    "(%rbp)"))]
              (if is-rbp
                (OperandDesc start len op-stack-mem 5 disp 4)
                (OperandDesc start len op-reg-mem -1 disp 8))))]
        [(= c0 40)
          ;; Memory base `(%r10)`
          (if (string.eq view "(%r10)")
            (OperandDesc start len op-reg-mem 10 0 16)
            (OperandDesc start len op-reg-mem -1 0 8))]
        [else (OperandDesc start len op-sym -1 0 32)]))))

;; Value-returning 80 B ParsedLine parser using `string.substring-view` &
;; `string.substring` to classify mnemonics and split operands.
(define (asr-parse-line
  [text : (& text str)]
  [line-start : i64]
  [line-len : i64]) : ParsedLine
  (let
    [p : i64 line-start]
    [end : i64 (+ line-start line-len)]
    ;; Skip leading spaces.
    (while (and (< p end) (= (cast (string.char-at text p) : i64) 32))
      (set! p (+ p 1)))
    (if (>= p end)
      (ParsedLine line-start line-len p 0 0 0 0 0 lk-other 0)
      (let
        [mn-start : i64 p]
        (while (and (< p end) (!= (cast (string.char-at text p) : i64) 32))
          (set! p (+ p 1)))
        (let
          [mn-len : i64 (- p mn-start)]
          [last-ch : i64 (cast (string.char-at text (- p 1)) : i64)]
          (if (= last-ch 58)
            ;; Label definition `name:`
            (ParsedLine
              line-start
              line-len
              mn-start
              (- mn-len 1)
              0
              0
              0
              0
              lk-label
              1)
            (let
              [mn-view : (& text str)
                (string.substring-view text mn-start mn-len)]
              [kind : i64
                (cond
                  [(string.eq mn-view "movq") lk-movq]
                  [(string.eq mn-view "movl") lk-movl]
                  [(string.eq mn-view "xorl") lk-xorl]
                  [(string.eq mn-view "leaq") lk-leaq]
                  [(or (string.eq mn-view "addq") (string.eq mn-view "subq"))
                    lk-alu]
                  [(string.eq mn-view "jmp") lk-jmp]
                  [(string.eq mn-view "jne") lk-jcc]
                  [(string.eq mn-view "call") lk-call]
                  [(string.eq mn-view "ret") lk-ret]
                  [else lk-other])]
              (while (and (< p end) (= (cast (string.char-at text p) : i64) 32))
                (set! p (+ p 1)))
              (let
                [op1-start : i64 p]
                [comma : i64 -1]
                [q : i64 p]
                (while (< q end)
                  (when
                    (= (cast (string.char-at text q) : i64) 44)
                    (set! comma q)
                    (break))
                  (set! q (+ q 1)))
                (if (< comma 0)
                  (let
                    [op1-len : i64 (- end op1-start)]
                    (ParsedLine
                      line-start
                      line-len
                      mn-start
                      mn-len
                      op1-start
                      op1-len
                      0
                      0
                      kind
                      2))
                  (let
                    [op1-len : i64 (- comma op1-start)]
                    [op2-start : i64 (+ comma 1)]
                    (while (and
                      (< op2-start end)
                      (= (cast (string.char-at text op2-start) : i64) 32))
                      (set! op2-start (+ op2-start 1)))
                    (let
                      [op2-len : i64 (- end op2-start)]
                      (ParsedLine
                        line-start
                        line-len
                        mn-start
                        mn-len
                        op1-start
                        op1-len
                        op2-start
                        op2-len
                        kind
                        4))))))))))))

(define (asr-owners-clear-all! [owners : (&mut owners (Slice i64))]) : unit
  (let
    [i : i64 0]
    (while (< i 16)
      (set! (array-ref owners i) -1)
      (set! i (+ i 1)))))

(define (asr-owners-clear-call! [owners : (&mut owners (Slice i64))]) : unit
  (set! (array-ref owners 0) -1)
  (set! (array-ref owners 1) -1)
  (set! (array-ref owners 2) -1)
  (set! (array-ref owners 6) -1)
  (set! (array-ref owners 7) -1)
  (set! (array-ref owners 8) -1)
  (set! (array-ref owners 9) -1)
  (set! (array-ref owners 10) -1)
  (set! (array-ref owners 11) -1))

(define (asr-owners-clear-slot!
  [owners : (&mut owners (Slice i64))]
  [slot : i64]) : unit
  (let
    [i : i64 0]
    (while (< i 16)
      (when (= (array-ref owners i) slot) (set! (array-ref owners i) -1))
      (set! i (+ i 1)))))

(define (asr-owners-find-slot [owners : (&mut owners (Slice i64))] [slot : i64]) : i64
  (let
    [i : i64 0]
    (while (< i 16)
      (when (= (array-ref owners i) slot) (return i))
      (set! i (+ i 1)))
    -1))

(define (asr-owners-mask [owners : (&mut owners (Slice i64))]) : i64
  (let
    [m : i64 0]
    [i : i64 0]
    (while (< i 16)
      (when (>= (array-ref owners i) 0) (set! m (bit-or m (shl 1 i))))
      (set! i (+ i 1)))
    m))

;; Normalize a 48 B OperandDesc by value (canonicalizes reg/stack flags and
;; attaches an operand digest for downstream peephole matching).
(define (asr-normalize-operand
  [text : (& text str)]
  [op : OperandDesc]
  [r10-slot : i64]
  [r10-valid : i64]) : OperandDesc
  (cond
    [(and (= op.kind op-reg-mem) (= op.reg-id 10) (= r10-valid 1))
      (OperandDesc op.start op.len op-reg-mem 10 r10-slot (bit-or op.flags 64))]
    [(and (= op.kind op-sym) (> op.len 2))
      (let
        [pfx : (& text str) (string.substring-view text op.start 2)]
        (if (string.eq pfx ".L")
          (OperandDesc op.start op.len op-sym -1 op.disp (bit-or op.flags 128))
          op))]
    [else op]))

;; Carry/enrich an 80 B ParsedLine by value with line-level peephole flags.
(define (asr-annotate-parsed-line
  [text : (& text str)]
  [pl : ParsedLine]
  [prev : ParsedLine]) : ParsedLine
  (let
    [extra : i64
      (if (and (= pl.kind lk-movq) (= prev.kind lk-movq))
        8
        0)]
    [dir-flag : i64
      (if (and (= pl.kind lk-other) (>= pl.mn-len 6))
        (if (string.eq (string.substring-view text pl.mn-start 6) ".globl")
          16
          0)
        0)]
    (ParsedLine
      pl.line-start
      pl.line-len
      pl.mn-start
      pl.mn-len
      pl.op1-start
      pl.op1-len
      pl.op2-start
      pl.op2-len
      pl.kind
      (bit-or pl.flags (bit-or extra dir-flag)))))

;; Value-returning 240 B RewrittenLine classifier/peephole step.
(define (asr-classify-line
  [text : (& text str)]
  [parsed : ParsedLine]
  [src : OperandDesc]
  [dst : OperandDesc]
  [owners : (&mut owners (Slice i64))]
  [stats : (&mut stats RewriteStats)]
  [line-idx : i64]) : RewrittenLine
  (let
    [action : i64 act-emit-orig]
    [out-op : i64 parsed.kind]
    [new-src : i64 src.reg-id]
    [new-dst : i64 dst.reg-id]
    [slot-key : i64 -1]
    [digest : i64 (+ (* line-idx 131) parsed.kind)]
    (cond
      [(= parsed.kind lk-label)
        (asr-owners-clear-all! owners)
        (set! stats.r10-valid 0)]
      [(= parsed.kind lk-call)
        (asr-owners-clear-call! owners)
        (set! stats.r10-valid 0)]
      [(= parsed.kind lk-leaq)
        (if (and
          (= src.kind op-stack-mem)
          (= dst.kind op-reg)
          (= dst.reg-id 10))
          (begin
            (set! stats.r10-base-slot src.disp)
            (set! stats.r10-valid 1)
            (set! slot-key src.disp))
          (set! stats.r10-valid 0))
        (when
          (and (= dst.kind op-reg) (>= dst.reg-id 0))
          (set! (array-ref owners dst.reg-id) -1))]
      [(= parsed.kind lk-movq)
        (cond
          [(and
              (= src.kind op-reg)
              (= dst.kind op-reg)
              (= src.reg-id dst.reg-id)
              (>= src.reg-id 0))
            ;; Self-move `movq %rX, %rX` -> drop.
            (set! action act-drop)]
          [(and (= src.kind op-reg) (= dst.kind op-stack-mem) (>= src.reg-id 0))
            ;; Spill store `movq %rX, -slot(%rbp)` -> record owner.
            (set! slot-key dst.disp)
            (asr-owners-clear-slot! owners dst.disp)
            (set! (array-ref owners src.reg-id) dst.disp)
            (set! stats.r10-valid 0)]
          [(and (= src.kind op-stack-mem) (= dst.kind op-reg) (>= dst.reg-id 0))
            ;; Stack reload `movq -slot(%rbp), %rY` -> check owner map.
            (let
              [holder : i64 (asr-owners-find-slot owners src.disp)]
              (set! slot-key src.disp)
              (cond
                [(= holder dst.reg-id) (set! action act-drop)]
                [(>= holder 0)
                  (set! action act-mov-reg-reg)
                  (set! new-src holder)
                  (set! new-dst dst.reg-id)
                  (set! (array-ref owners dst.reg-id) src.disp)]
                [else (set! (array-ref owners dst.reg-id) src.disp)]))]
          [(and
            (= src.kind op-reg-mem)
            (= src.reg-id 10)
            (= dst.kind op-reg)
            (>= dst.reg-id 0)
            (= stats.r10-valid 1))
            ;; Fold `movq (%r10), %rY` -> `movq -slot(%rbp), %rY`.
            (set! action act-mov-slot-reg)
            (set! slot-key stats.r10-base-slot)
            (set! new-dst dst.reg-id)
            (set! (array-ref owners dst.reg-id) stats.r10-base-slot)
            (set! stats.r10-valid 0)]
          [else
            (when
              (and (= dst.kind op-reg) (>= dst.reg-id 0))
              (set! (array-ref owners dst.reg-id) -1))
            (set! stats.r10-valid 0)])]
      [(or
        (= parsed.kind lk-alu)
        (= parsed.kind lk-xorl)
        (= parsed.kind lk-movl))
        (when
          (and (= dst.kind op-reg) (>= dst.reg-id 0))
          (set! (array-ref owners dst.reg-id) -1))
        (set! stats.r10-valid 0)]
      [else
        (when (= parsed.kind lk-ret) (asr-owners-clear-all! owners))
        (set! stats.r10-valid 0)])
    ;; Materialize mnemonic token with `string.substring` when a rewrite fired
    ;; to mix its byte signature into the record digest.
    (when
      (and (!= action act-emit-orig) (> parsed.mn-len 0))
      (let
        [mn-copy : String (string.substring text parsed.mn-start parsed.mn-len)]
        (set!
          digest
          (+
            digest
            (+
              (string.string-length (& mn-copy))
              (cast (string.char-at (& mn-copy) 0) : i64))))))
    (RewrittenLine
      parsed
      src
      dst
      action
      out-op
      new-src
      new-dst
      slot-key
      (asr-owners-mask owners)
      line-idx
      digest)))

;; Emit one 240 B RewrittenLine record into `out` via the cold-tail reserve family.
(define (asr-emit-record!
  [text : (& text str)]
  [rec : RewrittenLine]
  [out : (&mut out AsmBuf)]
  [stats : (&mut stats RewriteStats)]) : unit
  (cond
    [(= rec.action act-drop)
      (set! stats.dropped-lines (+ stats.dropped-lines 1))]
    [(= rec.action act-mov-reg-reg)
      (asm-buf-append-5!
        out
        "    movq "
        (& (asr-reg-name rec.new-src-reg))
        ", "
        (& (asr-reg-name rec.new-dst-reg))
        "\n")
      (set! stats.emitted-lines (+ stats.emitted-lines 1))
      (set! stats.rewritten-lines (+ stats.rewritten-lines 1))]
    [(= rec.action act-mov-slot-reg)
      (asm-buf-append-str! out "    movq ")
      (asm-buf-append-slot! out rec.slot-key)
      (asm-buf-append-3! out ", " (& (asr-reg-name rec.new-dst-reg)) "\n")
      (set! stats.emitted-lines (+ stats.emitted-lines 1))
      (set! stats.rewritten-lines (+ stats.rewritten-lines 1))]
    [else
      (let
        [line-view : (& text str)
          (string.substring-view text rec.parsed.line-start rec.parsed.line-len)]
        (asm-buf-append-2! out line-view "\n")
        (set! stats.emitted-lines (+ stats.emitted-lines 1)))]))

;; Pair peephole between `pending` (240 B) and `cur` (240 B).
;; Returns true if `pending` should be dropped (fallthrough jmp -> label),
;; or marks `cur` dropped for redundant `xorl %eax, %eax ; movl %eax, %eax`.
(define (asr-check-pair-drop-pending?
  [text : (& text str)]
  [pending : (& pending RewrittenLine)]
  [cur : (& cur RewrittenLine)]) : bool
  (and
    (= pending.parsed.kind lk-jmp)
    (= cur.parsed.kind lk-label)
    (> pending.parsed.op1-len 0)
    (= pending.parsed.op1-len cur.parsed.mn-len)
    (string.eq
      (string.substring-view
        text
        pending.parsed.op1-start
        pending.parsed.op1-len)
      (string.substring-view text cur.parsed.mn-start cur.parsed.mn-len))))

(define (asr-check-pair-drop-cur?
  [text : (& text str)]
  [pending : (& pending RewrittenLine)]
  [cur : (& cur RewrittenLine)]) : bool
  (and
    (= pending.parsed.kind lk-xorl)
    (= cur.parsed.kind lk-movl)
    (= pending.src.reg-id 0)
    (= pending.dst.reg-id 0)
    (= cur.src.reg-id 0)
    (= cur.dst.reg-id 0)
    (string.eq
      (string.substring-view
        text
        pending.parsed.op1-start
        pending.parsed.op1-len)
      (string.substring-view text cur.parsed.op1-start cur.parsed.op1-len))))

(define (asr-empty-rewritten) : RewrittenLine
  (RewrittenLine
    (ParsedLine 0 0 0 0 0 0 0 0 lk-other 0)
    (OperandDesc 0 0 op-none -1 0 0)
    (OperandDesc 0 0 op-none -1 0 0)
    act-drop
    lk-other
    -1
    -1
    -1
    0
    0
    0))

;; Scan emitted assembly text line-by-line, checking framing and classifying
;; leading tokens with `string.substring` / `string.substring-view` inside the
;; loop (exercises in-loop `substring-bounds-check` alongside invariant loads).
(define (asr-verify-emitted-tokens
  [emitted : (& emitted str)]
  [expected-lines : i64]
  [weights : (& weights (Slice i64))]
  [seed : u64]) : u64
  (let
    [n : i64 (string.string-length emitted)]
    [pos : i64 0]
    [nl-count : i64 0]
    [h : u64 seed]
    (while (< pos n)
      (let
        [scan : i64 pos]
        (while (and
          (< scan n)
          (!= (cast (string.char-at emitted scan) : i64) 10))
          (set! scan (+ scan 1)))
        (let
          [p : i64 pos]
          (while (and (< p scan) (= (cast (string.char-at emitted p) : i64) 32))
            (set! p (+ p 1)))
          (let
            [t-start : i64 p]
            (while (and
              (< p scan)
              (!= (cast (string.char-at emitted p) : i64) 32))
              (set! p (+ p 1)))
            (let
              [t-len : i64 (- p t-start)]
              (when
                (> t-len 0)
                (let
                  [tok : String (string.substring emitted t-start t-len)]
                  [c0 : i64 (cast (string.char-at (& tok) 0) : i64)]
                  [w : i64 (array-ref weights (bit-and c0 15))]
                  (set! h (asr-mix h (cast (+ (* t-len w) c0) : u64))))))))
        (when (< scan n) (set! nl-count (+ nl-count 1)))
        (set! h (asr-mix h (cast (- scan pos) : u64)))
        (set! pos (+ scan 1))))
    (when
      (!= nl-count expected-lines)
      (io.panic "asm_stream_rewrite: emitted newline count mismatch"))
    h))

(define (asr-run-round
  [nfuncs : i64]
  [seed : u64]
  [owners : (&mut owners (Slice i64))]
  [weights : (& weights (Slice i64))]) : u64
  (let
    [src-text : String (asr-generate-stream nfuncs seed)]
    [src-len : i64 (string.string-length (& src-text))]
    [out : AsmBuf (asm-buf-with-capacity 512)]
    [stats : RewriteStats (RewriteStats 0 0 0 0 0 0)]
    [pending : RewrittenLine (asr-empty-rewritten)]
    [prev-parsed : ParsedLine (ParsedLine 0 0 0 0 0 0 0 0 lk-other 0)]
    [has-pending : bool false]
    [pos : i64 0]
    [line-idx : i64 0]
    [rec-hash : u64 seed]
    (asr-owners-clear-all! owners)
    (while (< pos src-len)
      (let
        [scan : i64 pos]
        (while (and
          (< scan src-len)
          (!= (cast (string.char-at (& src-text) scan) : i64) 10))
          (set! scan (+ scan 1)))
        (let
          [line-len : i64 (- scan pos)]
          [raw-parsed : ParsedLine (asr-parse-line (& src-text) pos line-len)]
          [parsed : ParsedLine
            (asr-annotate-parsed-line (& src-text) raw-parsed prev-parsed)]
          [raw-src : OperandDesc
            (asr-parse-operand (& src-text) parsed.op1-start parsed.op1-len)]
          [raw-dst : OperandDesc
            (asr-parse-operand (& src-text) parsed.op2-start parsed.op2-len)]
          [src-op : OperandDesc
            (asr-normalize-operand
              (& src-text)
              raw-src
              stats.r10-base-slot
              stats.r10-valid)]
          [dst-op : OperandDesc
            (asr-normalize-operand
              (& src-text)
              raw-dst
              stats.r10-base-slot
              stats.r10-valid)]
          [cur : RewrittenLine
            (asr-classify-line
              (& src-text)
              parsed
              src-op
              dst-op
              owners
              (&mut stats)
              line-idx)]
          (set! prev-parsed parsed)
          (set! stats.total-lines (+ stats.total-lines 1))
          (set!
            rec-hash
            (asr-mix rec-hash (cast (+ cur.digest parsed.flags) : u64)))
          (set!
            rec-hash
            (asr-mix rec-hash (cast (+ cur.owner-mask src-op.flags) : u64)))
          (if has-pending
            (cond
              [(asr-check-pair-drop-pending? (& src-text) (& pending) (& cur))
                (set! stats.dropped-lines (+ stats.dropped-lines 1))
                (set! pending cur)]
              [(asr-check-pair-drop-cur? (& src-text) (& pending) (& cur))
                (asr-emit-record! (& src-text) pending (&mut out) (&mut stats))
                (set! stats.dropped-lines (+ stats.dropped-lines 1))
                (set! has-pending false)]
              [else
                (asr-emit-record! (& src-text) pending (&mut out) (&mut stats))
                (set! pending cur)])
            (begin
              (set! pending cur)
              (set! has-pending true)))
          (set! line-idx (+ line-idx 1))
          (set! pos (+ scan 1)))))
    (when
      has-pending
      (asr-emit-record! (& src-text) pending (&mut out) (&mut stats)))
    ;; Verify exact line conservation and emitted newline framing.
    (when
      (or
        (!= (+ stats.emitted-lines stats.dropped-lines) stats.total-lines)
        (<= stats.emitted-lines 0)
        (<= stats.dropped-lines 0)
        (<= stats.rewritten-lines 0)
        (<= out.len 0)
        (!= (array-ref out.slots (- out.len 1)) (cast 10 : u8)))
      (io.panic "asm_stream_rewrite: conservation invariant failed"))
    (let
      [emitted-str : String (asm-buf-to-string (& out))]
      [h : u64
        (asr-verify-emitted-tokens
          (& emitted-str)
          stats.emitted-lines
          weights
          rec-hash)]
      [i : i64 0]
      (while (< i out.len)
        (set! h (asr-mix h (cast (array-ref out.slots i) : u64)))
        (set! i (+ i 1)))
      (set! h (asr-mix h (cast stats.total-lines : u64)))
      (set! h (asr-mix h (cast stats.emitted-lines : u64)))
      (set! h (asr-mix h (cast stats.dropped-lines : u64)))
      (asr-mix h (cast stats.rewritten-lines : u64)))))

(define (asr-bench [nfuncs : i64] [rounds : i64]) : u64
  (let
    [owners : i64vec.Vec (i64vec.with-capacity 16)]
    [weights : i64vec.Vec (i64vec.with-capacity 16)]
    [scratch : arena.Arena (arena.make)]
    [acc : u64 asr-hash-basis]
    [round : i64 0]
    [i : i64 0]
    (while (< i 16)
      (i64vec.push! owners -1)
      (i64vec.push! weights (+ 3 (* i 7)))
      (set! i (+ i 1)))
    (while (< round rounds)
      (let
        [phase : arena.ArenaPhase (arena.phase scratch)]
        [next-acc : u64
          (in-arena
            scratch
            (asr-run-round
              nfuncs
              acc
              (i64vec.view-mut (&mut owners))
              (i64vec.view (& weights))))]
        (arena.rewind-safe! phase)
        (set! acc next-acc))
      (set! round (+ round 1)))
    (arena.destroy-safe! scratch)
    acc))

(define (main) : i64
  (let
    [nfuncs : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (asr-bench nfuncs rounds))
    0))