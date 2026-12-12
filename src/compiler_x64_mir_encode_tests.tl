;; The direct MIR encoder (`mir_obj.mir-encode-instr!`) must stay
;; byte-identical to the AT&T text encoder. Every non-branch MIR opcode form is
;; rendered as the text the MIR path once emitted and encoded both ways.
(import compiler_x64_encode as x64)
(import compiler_x64_encode_bytes as enc)
(import compiler_x64_mir_object as mir_obj)
(import stdlib.arena)
(import stdlib.byte_buf_core)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.test)

(define (reg-name [reg : i64] [width : i64]) : String
  (cond
    [(or (< reg 0) (> reg 15)) ""]
    [(= width 16) (str_cat.str-cat "%xmm" (string.int->string reg))]
    [(>= reg 8)
      (str_cat.str-cat
        "%r"
        (string.int->string reg)
        (cond [(= width 1) "b"] [(= width 2) "w"] [(= width 4) "d"] [else ""]))]
    [else
      (let
        [stem : String
          (match reg
            [0 "ax"]
            [1 "cx"]
            [2 "dx"]
            [3 "bx"]
            [4 "sp"]
            [5 "bp"]
            [6 "si"]
            [_ "di"])]
        (cond
          [(= width 1)
            (if (< reg 4)
              (str_cat.str-cat "%" (string.substring (& stem) 0 1) "l")
              (str_cat.str-cat "%" stem "l"))]
          [(= width 2) (str_cat.str-cat "%" stem)]
          [(= width 4) (str_cat.str-cat "%e" stem)]
          [else (str_cat.str-cat "%r" stem)]))]))

(define (suffix [width : i64]) : String
  (cond [(= width 1) "b"] [(= width 2) "w"] [(= width 4) "l"] [else "q"]))

(define (mem-text [base : i64] [idx : i64] [scale : i64] [disp : i64]) : String
  (when
    (= base mir_obj.mir-rip-reg)
    (return
      (let
        [off : i64 (mir_obj.mir-rip-off disp)]
        (str_cat.str-cat
          "sym"
          (if (< off 0)
            ""
            "+")
          (string.int->string off)
          (if (= idx mir_obj.mir-no-reg)
            "(%rip)"
            "(%rip,%rax,1)")))))
  (if (= idx mir_obj.mir-no-reg)
    (str_cat.str-cat (string.int->string disp) "(" (reg-name base 8) ")")
    (str_cat.str-cat
      (string.int->string disp)
      "("
      (reg-name base 8)
      ","
      (reg-name idx 8)
      ","
      (string.int->string (shl (cast 1 : i64) scale))
      ")")))

(define (imm-text [value : i64]) : String
  (str_cat.str-cat "$" (string.int->string value)))

(define (line2 [name : String] [a : String] [b : String]) : String
  (if (or (= (string.string-length (& a)) 0) (= (string.string-length (& b)) 0))
    ""
    (str_cat.str-cat name " " a ", " b)))

(define (line1 [name : String] [a : String]) : String
  (if (= (string.string-length (& a)) 0)
    ""
    (str_cat.str-cat name " " a)))

(define (alu-name [alu : i64] [width : i64]) : String
  (cond
    [(= alu mir_obj.mir-alu-add) (str_cat.str-cat "add" (suffix width))]
    [(= alu mir_obj.mir-alu-sub) (str_cat.str-cat "sub" (suffix width))]
    [(= alu mir_obj.mir-alu-and) (str_cat.str-cat "and" (suffix width))]
    [(= alu mir_obj.mir-alu-or) (str_cat.str-cat "or" (suffix width))]
    [(= alu mir_obj.mir-alu-adc) "adcq"]
    [(= alu mir_obj.mir-alu-cmp) (str_cat.str-cat "cmp" (suffix width))]
    [else (str_cat.str-cat "xor" (suffix width))]))

(define (imul-name [width : i64]) : String
  (str_cat.str-cat
    "imul"
    (if (= width 1)
      "q"
      (suffix width))))

(define (shift-name [kind : i64] [width : i64]) : String
  (cond
    [(= kind mir_obj.mir-shift-shl) (str_cat.str-cat "shl" (suffix width))]
    [(= kind mir_obj.mir-shift-shr) (str_cat.str-cat "shr" (suffix width))]
    [(= kind mir_obj.mir-shift-sar) (str_cat.str-cat "sar" (suffix width))]
    [(= width 4) "rorl"]
    [else "rorq"]))

(define (cc-name [cc : i64]) : String
  (match cc
    [2 "b"]
    [3 "ae"]
    [4 "e"]
    [5 "ne"]
    [6 "be"]
    [7 "a"]
    [12 "l"]
    [13 "ge"]
    [14 "le"]
    [_ "g"]))

(define (load-text [mem : String] [dst : i64] [width : i64] [signed : bool]) : String
  (cond
    [(= width 8) (line2 "movq" mem (reg-name dst 8))]
    [(= width 4)
      (if signed
        (line2 "movslq" mem (reg-name dst 8))
        (line2 "movl" mem (reg-name dst 4)))]
    [(= width 2)
      (if signed
        (line2 "movswq" mem (reg-name dst 8))
        (line2 "movzwl" mem (reg-name dst 4)))]
    [signed (line2 "movsbq" mem (reg-name dst 8))]
    [else (line2 "movzbl" mem (reg-name dst 4))]))

(define (store-width [width : i64]) : i64
  (if (or (= width 8) (= width 4) (= width 2))
    width
    1))

;; The AT&T text of one MIR instruction, or "" when a register field does not
;; name a register.
(define (mir-text [ins : (& mir_obj.MirInstr)]) : String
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
    [disp : i64
      (if (!= flags 0)
        (mir_obj.mir-packed-disp src1 imm)
        0)]
    [val : i64
      (if (!= flags 0)
        (mir_obj.mir-unpack-imm imm width)
        imm)]
    [rip : String "sym(%rip)"]
    [sw : i64 (store-width width)]
    (cond
      [(= opcode mir_obj.mir-op-mov-rr)
        (if (= width 4)
          (line2 "movl" (reg-name src1 4) (reg-name dst 4))
          (line2 "movq" (reg-name src1 8) (reg-name dst 8)))]
      [(= opcode mir_obj.mir-op-mov-ri)
        (cond
          [(and (= imm 0) (= flags 0))
            (line2 "xorl" (reg-name dst 4) (reg-name dst 4))]
          [(and (>= imm 0) (<= imm 4294967295))
            (line2 "movl" (imm-text imm) (reg-name dst 4))]
          [(enc.signed-fit? imm 4)
            (line2 "movq" (imm-text imm) (reg-name dst 8))]
          [else (line2 "movabsq" (imm-text imm) (reg-name dst 8))])]
      [(= opcode mir_obj.mir-op-mov-zx)
        (if (= width 1)
          (line2 "movzbl" (reg-name src1 1) (reg-name dst 4))
          (line2 "movzwl" (reg-name src1 2) (reg-name dst 4)))]
      [(= opcode mir_obj.mir-op-mov-sx)
        (cond
          [(= width 1) (line2 "movsbq" (reg-name src1 1) (reg-name dst 8))]
          [(= width 2) (line2 "movswq" (reg-name src1 2) (reg-name dst 8))]
          [else (line2 "movslq" (reg-name src1 4) (reg-name dst 8))])]
      [(= opcode mir_obj.mir-op-load)
        (load-text (mem-text src1 src2 scale imm) dst width (!= flags 0))]
      [(= opcode mir_obj.mir-op-load-sym)
        (load-text (string.copy (& rip)) dst width (!= flags 0))]
      [(= opcode mir_obj.mir-op-store-r)
        (line2
          (str_cat.str-cat "mov" (suffix sw))
          (reg-name src2 sw)
          (mem-text src1 dst scale imm))]
      [(= opcode mir_obj.mir-op-store-sym)
        (line2
          (str_cat.str-cat "mov" (suffix sw))
          (reg-name src2 sw)
          (string.copy (& rip)))]
      [(= opcode mir_obj.mir-op-store-i)
        (line2
          (str_cat.str-cat "mov" (suffix sw))
          (imm-text val)
          (mem-text src1 dst scale disp))]
      [(and (= opcode mir_obj.mir-op-lea-sym) (= width 4))
        (line2 "movl" "$sym" (reg-name dst 4))]
      [(= opcode mir_obj.mir-op-lea-sym)
        (line2 "leaq" (string.copy (& rip)) (reg-name dst 8))]
      [(= opcode mir_obj.mir-op-lea-idx)
        (line2 "leaq" (mem-text src1 src2 scale imm) (reg-name dst 8))]
      [(= opcode mir_obj.mir-op-alu-rr)
        (line2 (alu-name cc width) (reg-name src1 width) (reg-name dst width))]
      [(= opcode mir_obj.mir-op-alu-ri)
        (line2 (alu-name cc width) (imm-text imm) (reg-name dst width))]
      [(= opcode mir_obj.mir-op-alu-rm)
        (line2
          (alu-name cc width)
          (mem-text src1 src2 scale imm)
          (reg-name dst width))]
      [(= opcode mir_obj.mir-op-alu-rm-sym)
        (line2 (alu-name cc width) (string.copy (& rip)) (reg-name dst width))]
      [(= opcode mir_obj.mir-op-imul-rr)
        (line2
          (str_cat.str-cat
            "imul"
            (if (= width 1)
              "q"
              (suffix width)))
          (reg-name src1 width)
          (reg-name dst width))]
      [(= opcode mir_obj.mir-op-imul-ri)
        (let
          [src : String (reg-name src1 width)]
          (line2
            (str_cat.str-cat
              "imul"
              (if (= width 1)
                "q"
                (suffix width))
              " "
              (imm-text imm)
              ",")
            src
            (reg-name dst width)))]
      [(= opcode mir_obj.mir-op-shift-imm)
        (line2 (shift-name cc width) (imm-text imm) (reg-name dst width))]
      [(= opcode mir_obj.mir-op-shift-cl)
        (line2 (shift-name cc width) "%cl" (reg-name dst width))]
      [(= opcode mir_obj.mir-op-neg) (line1 "negq" (reg-name dst 8))]
      [(= opcode mir_obj.mir-op-not) (line1 "notq" (reg-name dst 8))]
      [(= opcode mir_obj.mir-op-inc)
        (line1 (str_cat.str-cat "inc" (suffix width)) (reg-name dst width))]
      [(= opcode mir_obj.mir-op-dec)
        (line1 (str_cat.str-cat "dec" (suffix width)) (reg-name dst width))]
      [(= opcode mir_obj.mir-op-cmp-rr)
        (line2
          (str_cat.str-cat "cmp" (suffix width))
          (reg-name src2 width)
          (reg-name src1 width))]
      [(= opcode mir_obj.mir-op-cmp-ri)
        (line2
          (str_cat.str-cat "cmp" (suffix width))
          (imm-text imm)
          (reg-name src1 width))]
      [(= opcode mir_obj.mir-op-cmp-mr)
        (line2
          (str_cat.str-cat "cmp" (suffix width))
          (reg-name dst width)
          (mem-text src1 src2 scale imm))]
      [(= opcode mir_obj.mir-op-cmp-mi)
        (line2
          (str_cat.str-cat "cmp" (suffix width))
          (imm-text val)
          (mem-text src1 src2 scale disp))]
      [(= opcode mir_obj.mir-op-test-rr)
        (line2
          (str_cat.str-cat "test" (suffix width))
          (reg-name src2 width)
          (reg-name src1 width))]
      [(= opcode mir_obj.mir-op-test-ri)
        (line2
          (str_cat.str-cat "test" (suffix width))
          (imm-text imm)
          (reg-name src1 width))]
      [(= opcode mir_obj.mir-op-test-mi)
        (line2
          (str_cat.str-cat "test" (suffix width))
          (imm-text val)
          (mem-text src1 dst scale disp))]
      [(= opcode mir_obj.mir-op-setcc)
        (line1 (str_cat.str-cat "set" (cc-name cc)) (reg-name dst 1))]
      [(= opcode mir_obj.mir-op-cmovcc)
        (line2
          (str_cat.str-cat "cmov" (cc-name cc) "q")
          (reg-name src1 8)
          (reg-name dst 8))]
      [(= opcode mir_obj.mir-op-xorps-zero)
        (line2 "xorps" (reg-name dst 16) (reg-name dst 16))]
      [(and (= opcode mir_obj.mir-op-store-xmm) (= width 8))
        (line2 "movq" (reg-name src2 16) (mem-text src1 dst scale imm))]
      [(= opcode mir_obj.mir-op-store-xmm)
        (line2 "movups" (reg-name src2 16) (mem-text src1 dst scale imm))]
      [(= opcode mir_obj.mir-op-load-xmm)
        (line2 "movups" (mem-text src1 src2 scale imm) (reg-name dst 16))]
      [(= opcode mir_obj.mir-op-alu-mi)
        (line2
          (alu-name cc width)
          (imm-text (mir_obj.mir-unpack-imm imm width))
          (mem-text src1 src2 scale (mir_obj.mir-packed-disp src1 imm)))]
      [(= opcode mir_obj.mir-op-alu-mr)
        (line2
          (alu-name cc width)
          (reg-name dst width)
          (mem-text src1 src2 scale imm))]
      [(= opcode mir_obj.mir-op-imul-rm-sym)
        (line2 (imul-name width) (string.copy (& rip)) (reg-name dst width))]
      [(= opcode mir_obj.mir-op-muldiv)
        (line1
          (str_cat.str-cat
            (cond
              [(= cc 0) "mul"]
              [(= cc 1) "imul"]
              [(= cc 2) "div"]
              [else "idiv"])
            (if (= width 8)
              "q"
              "l"))
          (reg-name src1 width))]
      [(= opcode mir_obj.mir-op-cxt)
        (if (= width 8)
          "cqto"
          "cltd")]
      [(= opcode mir_obj.mir-op-jmp-r)
        (let
          [target : String (reg-name src1 8)]
          (if (= (string.string-length (& target)) 0)
            ""
            (str_cat.str-cat "jmp *" target)))]
      [(= opcode mir_obj.mir-op-load-sym-idx)
        (let
          [idx : String (reg-name src2 8)]
          [mem : String
            (if (= (string.string-length (& idx)) 0)
              ""
              (str_cat.str-cat
                "sym(,"
                idx
                ","
                (string.int->string (shl (cast 1 : i64) scale))
                ")"))]
          (if (= width 4)
            (line2 "movl" mem (reg-name dst 4))
            (line2 "movswq" mem (reg-name dst 8))))]
      [(= opcode mir_obj.mir-op-push-r) (line1 "pushq" (reg-name src1 8))]
      [(= opcode mir_obj.mir-op-pop-r) (line1 "popq" (reg-name dst 8))]
      [(= opcode mir_obj.mir-op-ret) "ret"]
      [(= opcode mir_obj.mir-op-leave) "leave"]
      [(= opcode mir_obj.mir-op-ud2) "ud2"]
      [else ""])))

;; Labels, direct branches and calls go through the layout, not the encoder.
(define (layout-opcode? [opcode : i64]) : bool
  (or
    (= opcode mir_obj.mir-op-jmp)
    (= opcode mir_obj.mir-op-jcc)
    (= opcode mir_obj.mir-op-call-sym)
    (= opcode mir_obj.mir-op-call-helper)
    (= opcode mir_obj.mir-op-jmp-sym)
    (= opcode mir_obj.mir-op-label)
    (= opcode mir_obj.mir-op-blk-label)
    (= opcode mir_obj.mir-op-jcc-local)
    (= opcode mir_obj.mir-op-jmp-local)
    (= opcode mir_obj.mir-op-local)))

(define (pack [disp : i64] [val : i64]) : i64
  (+ (shl disp 32) (bit-and val 0xffffffff)))

;; Encode one form both ways and describe a mismatch; `accepted` counts the
;; forms the text encoder accepts.
(define (check-form!
  [ins : mir_obj.MirInstr]
  [scratch : arena.Arena]
  [accepted : (&mut i64)]) : String
  (let
    [line : String (mir-text (& ins))]
    (when (= (string.string-length (& line)) 0) (return ""))
    (let
      [code (mir_obj.mir-code-new)]
      [out (byte_buf_core.byte-buf-builder-new)]
      [text-ok : bool false]
      [same : bool false]
      (mir_obj.mir-encode-instr! (&mut code) (& ins))
      (match (x64.x64-encode-instruction! (&mut out) (& line) (Near) scratch)
        [(Err _) (set! same (not code.valid))]
        [(Ok encoded)
          (set! text-ok true)
          (set!
            same
            (and
              code.valid
              (= code.len out.len)
              (if (= encoded.fixup-count 0)
                (= code.fixup-at -1)
                (and
                  (= encoded.fixup-count 1)
                  (= code.fixup-at (array-ref encoded.fixups 0).field-offset)
                  (= (array-ref encoded.fixups 0).instruction-end code.len)
                  (=
                    code.fixup-pc
                    (match (array-ref encoded.fixups 0).intent
                      [(PcRelative) true]
                      [_ false]))))))
          (let
            [i : i64 0]
            (while (and same (< i code.len))
              (unless
                (= (array-ref code.bytes i) (array-ref out.slots i))
                (set! same false))
              (+= i 1)))])
      (when text-ok (set! (deref accepted) (+ (deref accepted) 1)))
      (if same
        ""
        (str_cat.str-cat
          (if text-ok
            "differs: "
            "text rejects: ")
          line
          "\n")))))

(test
  x64-mir-direct-encoder-matches-text-encoder
  (let
    [scratch (arena.make)]
    [widths : (Array i64 4) (array 1 2 4 8)]
    [regs : (Array (Array i64 3) 7)
      (array
        (array 0 1 2)
        (array 4 5 6)
        (array 7 12 13)
        (array 8 4 5)
        (array 13 0 12)
        (array 15 7 255)
        (array 1 mir_obj.mir-rip-reg 255))]
    [imms : (Array i64 18)
      (array
        0
        1
        -1
        127
        128
        -128
        -129
        255
        65535
        2147483647
        2147483648
        -2147483648
        4294967295
        4294967296
        0x123456789a
        (pack 8 -1)
        (pack -16 200)
        (pack 4096 0x12345678))]
    [accepted : i64 0]
    [failures : i64 0]
    [report : String ""]
    (for [opcode (iterator.range 0 mir_obj.mir-op-count)]
      (unless
        (layout-opcode? opcode)
        (let
          [before : i64 accepted]
          [cc-count : i64
            (cond
              [(or
                  (= opcode mir_obj.mir-op-alu-rr)
                  (= opcode mir_obj.mir-op-alu-ri)
                  (= opcode mir_obj.mir-op-alu-rm-sym)
                  (= opcode mir_obj.mir-op-alu-mi)
                  (= opcode mir_obj.mir-op-alu-mr))
                6]
              [(= opcode mir_obj.mir-op-alu-rm) 7]
              [(= opcode mir_obj.mir-op-muldiv) 5]
              [(or
                  (= opcode mir_obj.mir-op-shift-imm)
                  (= opcode mir_obj.mir-op-shift-cl))
                4]
              [(or
                  (= opcode mir_obj.mir-op-setcc)
                  (= opcode mir_obj.mir-op-cmovcc))
                16]
              [else 1])]
          (for [w (iterator.range 0 4)]
            (for [cc (iterator.range 0 cc-count)]
              (for [r (iterator.range 0 7)]
                (for [k (iterator.range 0 18)]
                  (for [variant (iterator.range 0 4)]
                    (let
                      [triple (array-ref regs r)]
                      [ins
                        (mir_obj.MirInstr
                          (cast opcode : u8)
                          (cast (array-ref widths w) : u8)
                          (cast cc : u8)
                          (cast (array-ref triple 0) : u8)
                          (cast (array-ref triple 1) : u8)
                          (cast (array-ref triple 2) : u8)
                          (cast
                            (if (< variant 2)
                              0
                              3)
                            : u8)
                          (cast (% variant 2) : u8)
                          (array-ref imms k))]
                      (when
                        (< failures 12)
                        (let
                          [failure (check-form! ins scratch (&mut accepted))]
                          (when
                            (> (string.string-length (& failure)) 0)
                            (+= failures 1)
                            (set! report (str_cat.str-cat report failure)))))))))))
          ;; A form the text encoder never accepts would hide drift.
          (when
            (= accepted before)
            (+= failures 1)
            (set!
              report
              (str_cat.str-cat
                report
                "no accepted form for opcode "
                (string.int->string opcode)
                "\n"))))))
    (arena.destroy-safe! scratch)
    (test.assert-i64-eq failures 0 report)))

(define (direct-valid? [ins : mir_obj.MirInstr]) : bool
  (let
    [code (mir_obj.mir-code-new)]
    (mir_obj.mir-encode-instr! (&mut code) (& ins))
    code.valid))

(test
  x64-mir-direct-encoder-rejects-wide-register-numbers
  ;; Register fields above 15 have no legacy encoding; the direct encoder
  ;; fails instead of masking them into another register.
  (let
    [mov-rr (cast mir_obj.mir-op-mov-rr : u8)]
    [load (cast mir_obj.mir-op-load : u8)]
    [store (cast mir_obj.mir-op-store-r : u8)]
    [push (cast mir_obj.mir-op-push-r : u8)]
    [no-reg (cast mir_obj.mir-no-reg : u8)]
    (test.assert-true
      (direct-valid? (mir_obj.MirInstr mov-rr 8 0 3 15 0 0 0 0))
      "mov %r15, %rbx encodes")
    (test.assert-false
      (direct-valid? (mir_obj.MirInstr mov-rr 8 0 16 1 0 0 0 0))
      "mov dst 16")
    (test.assert-false
      (direct-valid? (mir_obj.MirInstr mov-rr 8 0 1 16 0 0 0 0))
      "mov src 16")
    (test.assert-false
      (direct-valid? (mir_obj.MirInstr load 8 0 20 1 no-reg 0 0 8))
      "load dst 20")
    (test.assert-false
      (direct-valid? (mir_obj.MirInstr load 8 0 1 20 no-reg 0 0 8))
      "load base 20")
    (test.assert-false
      (direct-valid? (mir_obj.MirInstr load 8 0 1 2 17 0 0 8))
      "load index 17")
    (test.assert-false
      (direct-valid? (mir_obj.MirInstr store 8 0 no-reg 1 18 0 0 8))
      "store source 18")
    (test.assert-false
      (direct-valid? (mir_obj.MirInstr push 8 0 0 16 0 0 0 0))
      "push 16")))