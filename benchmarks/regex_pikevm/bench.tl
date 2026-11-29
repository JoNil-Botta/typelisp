;# benchmarks/regex_pikevm/bench.tl - Regex NFA compiler + lockstep PikeVM.
;#
;# Equivalent to benchmarks/regex_pikevm/baseline.c. Deterministically generates
;# a ~64 KB multi-line structured log corpus, then in each round perturbs digits
;# in-place, compiles 7 realistic regex patterns (anchors, char/byte classes,
;# alternation, quantifiers, capturing/non-capturing groups) into compact packed
;# 64-bit NFA bytecode, runs a lockstep PikeVM with O(1) sparse-set deduplication
;# and undo-stack capture-group tracking across the full buffer, asserts exact
;# match-count and span invariants per pattern, and folds matches into a wrapping
;# 64-bit FNV-1a checksum.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i32 core) as i32vec)
(import (vector.vector u64 core) as u64vec)
(import (vector.vector u8 core) as u8vec)

(define rx-hash-basis : u64
  0xcbf29ce484222325)
(define rx-hash-prime : u64
  1099511628211)
(define rx-max-prog : i64
  256)
(define rx-max-classes : i64
  64)
(define rx-max-groups : i64
  4)
(define rx-max-slots : i64
  8)
(define rx-max-stack : i64
  1024)
(define rx-op-char : u64
  0)
(define rx-op-any : u64
  1)
(define rx-op-class : u64
  2)
(define rx-op-split : u64
  3)
(define rx-op-jmp : u64
  4)
(define rx-op-save : u64
  5)
(define rx-op-bol : u64
  6)
(define rx-op-eol : u64
  7)
(define rx-op-match : u64
  8)
(define rx-frame-explore : i32
  0)
(define rx-frame-restore : i32
  1)

(defstruct CompileState
  (pos i64)
  (plen i64)
  (prog-len i64)
  (class-count i64)
  (num-groups i64)
  (err i64))

(defstruct ListCounts
  (dst-len i64)
  (vis-len i64))

(defstruct StepState
  (cur-len i64)
  (vis-len i64)
  (matched bool))

(defstruct CorpusCounts
  (type0 i64)
  (type1 i64)
  (type2 i64)
  (type3 i64))

(define (rx-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) rx-hash-prime))

(define (rx-pack [op : u64] [arg : i64] [out1 : i64] [out2 : i64]) : u64
  (bit-or
    (bit-and op 255)
    (bit-or
      (shl (bit-and (cast arg : u64) 65535) 8)
      (bit-or
        (shl (bit-and (cast out1 : u64) 65535) 24)
        (shl (bit-and (cast out2 : u64) 65535) 40)))))

(define (rx-inst-op [ins : u64]) : u64
  (bit-and ins 255))

(define (rx-inst-arg [ins : u64]) : i64
  (cast (bit-and (shr ins 8) 65535) : i64))

(define (rx-inst-out1 [ins : u64]) : i64
  (cast (bit-and (shr ins 24) 65535) : i64))

(define (rx-inst-out2 [ins : u64]) : i64
  (cast (bit-and (shr ins 40) 65535) : i64))

(define (rx-emit
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [op : u64]
  [arg : i64]
  [out1 : i64]
  [out2 : i64]) : i64
  (let
    [pc : i64 st.prog-len]
    (when (>= pc rx-max-prog) (io.panic "regex_pikevm: program overflow"))
    (set! (array-ref prog pc) (rx-pack op arg out1 out2))
    (set! st.prog-len (+ pc 1))
    pc))

(define (rx-shift-slice
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [start : i64]
  [end : i64]
  [delta : i64]) : unit
  (when (> (+ end delta) rx-max-prog) (io.panic "regex_pikevm: shift overflow"))
  (let
    [i : i64 (- end 1)]
    (while (>= i start)
      (let
        [ins : u64 (array-ref prog i)]
        [op : u64 (rx-inst-op ins)]
        [arg : i64 (rx-inst-arg ins)]
        [o1 : i64 (rx-inst-out1 ins)]
        [o2 : i64 (rx-inst-out2 ins)]
        (when (!= op rx-op-match) (set! o1 (+ o1 delta)))
        (when (= op rx-op-split) (set! o2 (+ o2 delta)))
        (set! (array-ref prog (+ i delta)) (rx-pack op arg o1 o2)))
      (set! i (- i 1))))
  (set! st.prog-len (+ end delta)))

(define (rx-copy-slice
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [src-start : i64]
  [src-end : i64]) : unit
  (let
    [dst-start : i64 st.prog-len]
    [cnt : i64 (- src-end src-start)]
    [delta : i64 (- dst-start src-start)]
    [i : i64 0]
    (when
      (> (+ dst-start cnt) rx-max-prog)
      (io.panic "regex_pikevm: copy overflow"))
    (while (< i cnt)
      (let
        [ins : u64 (array-ref prog (+ src-start i))]
        [op : u64 (rx-inst-op ins)]
        [arg : i64 (rx-inst-arg ins)]
        [o1 : i64 (rx-inst-out1 ins)]
        [o2 : i64 (rx-inst-out2 ins)]
        (when (!= op rx-op-match) (set! o1 (+ o1 delta)))
        (when (= op rx-op-split) (set! o2 (+ o2 delta)))
        (set! (array-ref prog (+ dst-start i)) (rx-pack op arg o1 o2)))
      (set! i (+ i 1)))
    (set! st.prog-len (+ dst-start cnt))))

(define (rx-class-new
  [st : (&mut st CompileState)]
  [classes : (&mut classes (Slice u64))]) : i64
  (let
    [cid : i64 st.class-count]
    [base : i64 (* cid 4)]
    (when (>= cid rx-max-classes) (io.panic "regex_pikevm: class overflow"))
    (set! (array-ref classes base) 0)
    (set! (array-ref classes (+ base 1)) 0)
    (set! (array-ref classes (+ base 2)) 0)
    (set! (array-ref classes (+ base 3)) 0)
    (set! st.class-count (+ cid 1))
    cid))

(define (rx-class-set
  [classes : (&mut classes (Slice u64))]
  [cid : i64]
  [b : i64]) : unit
  (let
    [w : i64 (+ (* cid 4) (shr b 6))]
    [bit : u64 (shl (cast 1 : u64) (cast (bit-and b 63) : u64))]
    (set! (array-ref classes w) (bit-or (array-ref classes w) bit))))

(define (rx-class-set-range
  [classes : (&mut classes (Slice u64))]
  [cid : i64]
  [lo : i64]
  [hi : i64]) : unit
  (let
    [b : i64 lo]
    (while (<= b hi)
      (rx-class-set classes cid b)
      (set! b (+ b 1)))))

(define (rx-class-negate [classes : (&mut classes (Slice u64))] [cid : i64]) : unit
  (let
    [base : i64 (* cid 4)]
    [i : i64 0]
    (while (< i 4)
      (set!
        (array-ref classes (+ base i))
        (bit-not (array-ref classes (+ base i))))
      (set! i (+ i 1)))))

(define (rx-class-test
  [classes : (& classes (Slice u64))]
  [cid : i64]
  [b : i64]) : bool
  (let
    [w : i64 (+ (* cid 4) (shr b 6))]
    [word : u64 (array-ref classes w)]
    (!= (bit-and (shr word (cast (bit-and b 63) : u64)) 1) 0)))

(define (rx-class-add-digit [classes : (&mut classes (Slice u64))] [cid : i64]) : unit
  (rx-class-set-range classes cid 48 57))

(define (rx-class-add-word [classes : (&mut classes (Slice u64))] [cid : i64]) : unit
  (rx-class-set-range classes cid 48 57)
  (rx-class-set-range classes cid 65 90)
  (rx-class-set-range classes cid 97 122)
  (rx-class-set classes cid 95))

(define (rx-class-add-space [classes : (&mut classes (Slice u64))] [cid : i64]) : unit
  (rx-class-set classes cid 32)
  (rx-class-set classes cid 9)
  (rx-class-set classes cid 13)
  (rx-class-set classes cid 10))

(define (rx-pat-byte [pat : (& pat str)] [pos : i64]) : i64
  (cast (string.string-ref pat pos) : i64))

(define (rx-parse-escape-byte [pat : (& pat str)] [st : (&mut st CompileState)]) : i64
  (when (>= st.pos st.plen) (set! st.err 1) (return 0))
  (let
    [c : i64 (rx-pat-byte pat st.pos)]
    (set! st.pos (+ st.pos 1))
    (cond [(= c 110) 10] [(= c 116) 9] [(= c 114) 13] [else c])))

(define (rx-parse-class
  [pat : (& pat str)]
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [classes : (&mut classes (Slice u64))]) : unit
  (let
    [cid : i64 (rx-class-new st classes)]
    [negated : bool false]
    [first : bool true]
    (set! st.pos (+ st.pos 1))
    (when
      (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 94))
      (set! negated true)
      (set! st.pos (+ st.pos 1)))
    (while (and (< st.pos st.plen) (or first (!= (rx-pat-byte pat st.pos) 93)))
      (set! first false)
      (let
        [c : i64 (rx-pat-byte pat st.pos)]
        [single : i64 -1]
        (set! st.pos (+ st.pos 1))
        (if (= c 92)
          (if (< st.pos st.plen)
            (let
              [ec : i64 (rx-pat-byte pat st.pos)]
              (cond
                [(= ec 100)
                  (set! st.pos (+ st.pos 1))
                  (rx-class-add-digit classes cid)]
                [(= ec 119)
                  (set! st.pos (+ st.pos 1))
                  (rx-class-add-word classes cid)]
                [(= ec 115)
                  (set! st.pos (+ st.pos 1))
                  (rx-class-add-space classes cid)]
                [else (set! single (rx-parse-escape-byte pat st))]))
            (set! st.err 1))
          (set! single c))
        (when
          (>= single 0)
          (if (and
            (< (+ st.pos 1) st.plen)
            (= (rx-pat-byte pat st.pos) 45)
            (!= (rx-pat-byte pat (+ st.pos 1)) 93))
            (let
              [hi : i64 0]
              (set! st.pos (+ st.pos 1))
              (if (= (rx-pat-byte pat st.pos) 92)
                (begin
                  (set! st.pos (+ st.pos 1))
                  (set! hi (rx-parse-escape-byte pat st)))
                (begin
                  (set! hi (rx-pat-byte pat st.pos))
                  (set! st.pos (+ st.pos 1))))
              (rx-class-set-range classes cid single hi))
            (rx-class-set classes cid single)))))
    (if (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 93))
      (set! st.pos (+ st.pos 1))
      (set! st.err 1))
    (when negated (rx-class-negate classes cid))
    (rx-emit st prog rx-op-class cid (+ st.prog-len 1) 0)
    unit))

(define (rx-parse-uint [pat : (& pat str)] [st : (&mut st CompileState)]) : i64
  (let
    [val : i64 0]
    [digits : i64 0]
    (while (and
      (< st.pos st.plen)
      (>= (rx-pat-byte pat st.pos) 48)
      (<= (rx-pat-byte pat st.pos) 57))
      (set! val (+ (* val 10) (- (rx-pat-byte pat st.pos) 48)))
      (set! st.pos (+ st.pos 1))
      (set! digits (+ digits 1)))
    (when (= digits 0) (set! st.err 1))
    val))

(define (rx-parse-atom
  [pat : (& pat str)]
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [classes : (&mut classes (Slice u64))]) : unit
  (when (>= st.pos st.plen) (set! st.err 1) (return unit))
  (let
    [c : i64 (rx-pat-byte pat st.pos)]
    (cond
      [(= c 40)
        (set! st.pos (+ st.pos 1))
        (if (and
          (< (+ st.pos 1) st.plen)
          (= (rx-pat-byte pat st.pos) 63)
          (= (rx-pat-byte pat (+ st.pos 1)) 58))
          (begin
            (set! st.pos (+ st.pos 2))
            (rx-parse-alt pat st prog classes)
            (if (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 41))
              (set! st.pos (+ st.pos 1))
              (set! st.err 1)))
          (let
            [gid : i64 st.num-groups]
            (when
              (>= gid rx-max-groups)
              (io.panic "regex_pikevm: too many capture groups"))
            (set! st.num-groups (+ gid 1))
            (rx-emit st prog rx-op-save (* gid 2) (+ st.prog-len 1) 0)
            (rx-parse-alt pat st prog classes)
            (if (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 41))
              (set! st.pos (+ st.pos 1))
              (set! st.err 1))
            (rx-emit st prog rx-op-save (+ (* gid 2) 1) (+ st.prog-len 1) 0)
            unit))]
      [(= c 91) (rx-parse-class pat st prog classes)]
      [(= c 94)
        (set! st.pos (+ st.pos 1))
        (rx-emit st prog rx-op-bol 0 (+ st.prog-len 1) 0)
        unit]
      [(= c 36)
        (set! st.pos (+ st.pos 1))
        (rx-emit st prog rx-op-eol 0 (+ st.prog-len 1) 0)
        unit]
      [(= c 46)
        (set! st.pos (+ st.pos 1))
        (rx-emit st prog rx-op-any 0 (+ st.prog-len 1) 0)
        unit]
      [(= c 92)
        (set! st.pos (+ st.pos 1))
        (if (< st.pos st.plen)
          (let
            [ec : i64 (rx-pat-byte pat st.pos)]
            (cond
              [(= ec 100)
                (let
                  [cid : i64 (rx-class-new st classes)]
                  (set! st.pos (+ st.pos 1))
                  (rx-class-add-digit classes cid)
                  (rx-emit st prog rx-op-class cid (+ st.prog-len 1) 0)
                  unit)]
              [(= ec 119)
                (let
                  [cid : i64 (rx-class-new st classes)]
                  (set! st.pos (+ st.pos 1))
                  (rx-class-add-word classes cid)
                  (rx-emit st prog rx-op-class cid (+ st.prog-len 1) 0)
                  unit)]
              [(= ec 115)
                (let
                  [cid : i64 (rx-class-new st classes)]
                  (set! st.pos (+ st.pos 1))
                  (rx-class-add-space classes cid)
                  (rx-emit st prog rx-op-class cid (+ st.prog-len 1) 0)
                  unit)]
              [else
                (let
                  [eb : i64 (rx-parse-escape-byte pat st)]
                  (rx-emit st prog rx-op-char eb (+ st.prog-len 1) 0)
                  unit)]))
          (set! st.err 1))]
      [else
        (set! st.pos (+ st.pos 1))
        (rx-emit st prog rx-op-char c (+ st.prog-len 1) 0)
        unit])))

(define (rx-parse-quant
  [pat : (& pat str)]
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [classes : (&mut classes (Slice u64))]) : unit
  (let
    [a-start : i64 st.prog-len]
    [a-end : i64 0]
    (rx-parse-atom pat st prog classes)
    (set! a-end st.prog-len)
    (when
      (and (= st.err 0) (< st.pos st.plen))
      (let
        [q : i64 (rx-pat-byte pat st.pos)]
        (cond
          [(= q 42)
            (let
              [lazy : bool false]
              (set! st.pos (+ st.pos 1))
              (when
                (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 63))
                (set! lazy true)
                (set! st.pos (+ st.pos 1)))
              (rx-shift-slice st prog a-start a-end 1)
              (rx-emit st prog rx-op-jmp 0 a-start 0)
              (if lazy
                (set!
                  (array-ref prog a-start)
                  (rx-pack rx-op-split 0 (+ a-end 2) (+ a-start 1)))
                (set!
                  (array-ref prog a-start)
                  (rx-pack rx-op-split 0 (+ a-start 1) (+ a-end 2)))))]
          [(= q 43)
            (let
              [lazy : bool false]
              (set! st.pos (+ st.pos 1))
              (when
                (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 63))
                (set! lazy true)
                (set! st.pos (+ st.pos 1)))
              (if lazy
                (rx-emit st prog rx-op-split 0 (+ a-end 1) a-start)
                (rx-emit st prog rx-op-split 0 a-start (+ a-end 1)))
              unit)]
          [(= q 63)
            (let
              [lazy : bool false]
              (set! st.pos (+ st.pos 1))
              (when
                (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 63))
                (set! lazy true)
                (set! st.pos (+ st.pos 1)))
              (rx-shift-slice st prog a-start a-end 1)
              (if lazy
                (set!
                  (array-ref prog a-start)
                  (rx-pack rx-op-split 0 (+ a-end 1) (+ a-start 1)))
                (set!
                  (array-ref prog a-start)
                  (rx-pack rx-op-split 0 (+ a-start 1) (+ a-end 1)))))]
          [(= q 123)
            (let
              [min-rep : i64 0]
              [max-rep : i64 0]
              (set! st.pos (+ st.pos 1))
              (set! min-rep (rx-parse-uint pat st))
              (set! max-rep min-rep)
              (when
                (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 44))
                (set! st.pos (+ st.pos 1))
                (set! max-rep (rx-parse-uint pat st)))
              (if (and (< st.pos st.plen) (= (rx-pat-byte pat st.pos) 125))
                (set! st.pos (+ st.pos 1))
                (set! st.err 1))
              (when (or (< min-rep 1) (< max-rep min-rep)) (set! st.err 1))
              (when
                (= st.err 0)
                (let
                  [k : i64 1]
                  (while (< k min-rep)
                    (rx-copy-slice st prog a-start a-end)
                    (set! k (+ k 1)))
                  (while (< k max-rep)
                    (let
                      [sp-pc : i64
                        (rx-emit st prog rx-op-split 0 (+ st.prog-len 1) 0)]
                      (rx-copy-slice st prog a-start a-end)
                      (set!
                        (array-ref prog sp-pc)
                        (rx-pack rx-op-split 0 (+ sp-pc 1) st.prog-len)))
                    (set! k (+ k 1))))))]
          [else unit])))))

(define (rx-parse-concat
  [pat : (& pat str)]
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [classes : (&mut classes (Slice u64))]) : unit
  (while (and
    (= st.err 0)
    (< st.pos st.plen)
    (!= (rx-pat-byte pat st.pos) 124)
    (!= (rx-pat-byte pat st.pos) 41))
    (rx-parse-quant pat st prog classes)))

(define (rx-parse-alt
  [pat : (& pat str)]
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [classes : (&mut classes (Slice u64))]) : unit
  (let
    [start : i64 st.prog-len]
    (rx-parse-concat pat st prog classes)
    (while (and
      (= st.err 0)
      (< st.pos st.plen)
      (= (rx-pat-byte pat st.pos) 124))
      (set! st.pos (+ st.pos 1))
      (rx-shift-slice st prog start st.prog-len 1)
      (let
        [jmp-pc : i64 (rx-emit st prog rx-op-jmp 0 0 0)]
        [rhs-start : i64 st.prog-len]
        (set!
          (array-ref prog start)
          (rx-pack rx-op-split 0 (+ start 1) rhs-start))
        (rx-parse-concat pat st prog classes)
        (set! (array-ref prog jmp-pc) (rx-pack rx-op-jmp 0 st.prog-len 0))))))

(define (rx-compile
  [pat : (& pat str)]
  [st : (&mut st CompileState)]
  [prog : (&mut prog (Slice u64))]
  [classes : (&mut classes (Slice u64))]) : unit
  (set! st.pos 0)
  (set! st.plen (string.string-length pat))
  (set! st.prog-len 0)
  (set! st.class-count 0)
  (set! st.num-groups 1)
  (set! st.err 0)
  (rx-emit st prog rx-op-save 0 1 0)
  (rx-parse-alt pat st prog classes)
  (rx-emit st prog rx-op-save 1 (+ st.prog-len 1) 0)
  (rx-emit st prog rx-op-match 0 0 0)
  (when
    (or (!= st.err 0) (!= st.pos st.plen) (<= st.prog-len 0))
    (io.panic "regex_pikevm: pattern compile failed")))

(define (rx-add-thread
  [prog : (& (Slice u64))]
  [text : (& (Slice u8))]
  [text-len : i64]
  [pc0 : i64]
  [sp : i64]
  [num-slots : i64]
  [src-slots : (& (Slice i32))]
  [src-base : i64]
  [tmp-slots : (&mut (Slice i32))]
  [dst-dense : (&mut (Slice i32))]
  [dst-slots : (&mut (Slice i32))]
  [vis-dense : (&mut (Slice i32))]
  [vis-sparse : (&mut (Slice i32))]
  [stk-kind : (&mut (Slice i32))]
  [stk-a : (&mut (Slice i32))]
  [stk-b : (&mut (Slice i32))]
  [counts : (&mut ListCounts)]) : unit
  (let
    [k : i64 0]
    [top : i64 1]
    (while (< k num-slots)
      (set! (array-ref tmp-slots k) (array-ref src-slots (+ src-base k)))
      (set! k (+ k 1)))
    (set! (array-ref stk-kind 0) rx-frame-explore)
    (set! (array-ref stk-a 0) (cast pc0 : i32))
    (set! (array-ref stk-b 0) 0)
    (while (> top 0)
      (set! top (- top 1))
      (let
        [kind : i32 (array-ref stk-kind top)]
        [fa : i64 (cast (array-ref stk-a top) : i64)]
        [fb : i32 (array-ref stk-b top)]
        (if (= kind rx-frame-restore)
          (set! (array-ref tmp-slots fa) fb)
          (let
            [pc : i64 fa]
            [vidx : i64 (cast (array-ref vis-sparse pc) : i64)]
            [already : bool
              (and
                (< vidx counts.vis-len)
                (= (cast (array-ref vis-dense vidx) : i64) pc))]
            (when
              (not already)
              (set! (array-ref vis-dense counts.vis-len) (cast pc : i32))
              (set! (array-ref vis-sparse pc) (cast counts.vis-len : i32))
              (set! counts.vis-len (+ counts.vis-len 1))
              (let
                [ins : u64 (array-ref prog pc)]
                [op : u64 (rx-inst-op ins)]
                (cond
                  [(= op rx-op-jmp)
                    (when
                      (>= top rx-max-stack)
                      (io.panic "pikevm stack overflow"))
                    (set! (array-ref stk-kind top) rx-frame-explore)
                    (set! (array-ref stk-a top) (cast (rx-inst-out1 ins) : i32))
                    (set! (array-ref stk-b top) 0)
                    (set! top (+ top 1))]
                  [(= op rx-op-split)
                    (when
                      (>= (+ top 1) rx-max-stack)
                      (io.panic "pikevm stack overflow"))
                    (set! (array-ref stk-kind top) rx-frame-explore)
                    (set! (array-ref stk-a top) (cast (rx-inst-out2 ins) : i32))
                    (set! (array-ref stk-b top) 0)
                    (set! top (+ top 1))
                    (set! (array-ref stk-kind top) rx-frame-explore)
                    (set! (array-ref stk-a top) (cast (rx-inst-out1 ins) : i32))
                    (set! (array-ref stk-b top) 0)
                    (set! top (+ top 1))]
                  [(= op rx-op-save)
                    (let
                      [slot : i64 (rx-inst-arg ins)]
                      [old-val : i32 (array-ref tmp-slots slot)]
                      (when
                        (>= (+ top 1) rx-max-stack)
                        (io.panic "pikevm stack overflow"))
                      (set! (array-ref stk-kind top) rx-frame-restore)
                      (set! (array-ref stk-a top) (cast slot : i32))
                      (set! (array-ref stk-b top) old-val)
                      (set! top (+ top 1))
                      (set! (array-ref tmp-slots slot) (cast sp : i32))
                      (set! (array-ref stk-kind top) rx-frame-explore)
                      (set!
                        (array-ref stk-a top)
                        (cast (rx-inst-out1 ins) : i32))
                      (set! (array-ref stk-b top) 0)
                      (set! top (+ top 1)))]
                  [(= op rx-op-bol)
                    (when
                      (or (= sp 0) (= (array-ref text (- sp 1)) 10))
                      (when
                        (>= top rx-max-stack)
                        (io.panic "pikevm stack overflow"))
                      (set! (array-ref stk-kind top) rx-frame-explore)
                      (set!
                        (array-ref stk-a top)
                        (cast (rx-inst-out1 ins) : i32))
                      (set! (array-ref stk-b top) 0)
                      (set! top (+ top 1)))]
                  [(= op rx-op-eol)
                    (when
                      (or (= sp text-len) (= (array-ref text sp) 10))
                      (when
                        (>= top rx-max-stack)
                        (io.panic "pikevm stack overflow"))
                      (set! (array-ref stk-kind top) rx-frame-explore)
                      (set!
                        (array-ref stk-a top)
                        (cast (rx-inst-out1 ins) : i32))
                      (set! (array-ref stk-b top) 0)
                      (set! top (+ top 1)))]
                  [else
                    (let
                      [didx : i64 counts.dst-len]
                      [dbase : i64 (* didx rx-max-slots)]
                      [s : i64 0]
                      (set! (array-ref dst-dense didx) (cast pc : i32))
                      (while (< s num-slots)
                        (set!
                          (array-ref dst-slots (+ dbase s))
                          (array-ref tmp-slots s))
                        (set! s (+ s 1)))
                      (set! counts.dst-len (+ didx 1)))])))))))))

(define (rx-pikevm-step
  [prog : (& (Slice u64))]
  [classes : (& (Slice u64))]
  [text : (& (Slice u8))]
  [text-len : i64]
  [sp : i64]
  [num-slots : i64]
  [init-slots : (& (Slice i32))]
  [tmp-slots : (&mut (Slice i32))]
  [best-slots : (&mut (Slice i32))]
  [cur-dense : (&mut (Slice i32))]
  [cur-slots : (&mut cur-slots (Slice i32))]
  [nxt-dense : (&mut (Slice i32))]
  [nxt-slots : (&mut (Slice i32))]
  [vis-dense : (&mut (Slice i32))]
  [vis-sparse : (&mut (Slice i32))]
  [stk-kind : (&mut (Slice i32))]
  [stk-a : (&mut (Slice i32))]
  [stk-b : (&mut (Slice i32))]
  [step : (&mut StepState)]) : unit
  (let
    [counts : ListCounts (ListCounts step.cur-len step.vis-len)]
    (when
      (not step.matched)
      (rx-add-thread
        prog
        text
        text-len
        0
        sp
        num-slots
        init-slots
        0
        tmp-slots
        cur-dense
        cur-slots
        vis-dense
        vis-sparse
        stk-kind
        stk-a
        stk-b
        (&mut counts)))
    (let
      [cur-len : i64 counts.dst-len]
      [cur-slots-ro : (& cur-slots (Slice i32))
        (slice-view cur-slots 0 (length cur-slots))]
      [i : i64 0]
      (set! counts.dst-len 0)
      (set! counts.vis-len 0)
      (while (< i cur-len)
        (let
          [pc : i64 (cast (array-ref cur-dense i) : i64)]
          [ins : u64 (array-ref prog pc)]
          [op : u64 (rx-inst-op ins)]
          [cbase : i64 (* i rx-max-slots)]
          (cond
            [(= op rx-op-match)
              (let
                [s : i64 0]
                (while (< s num-slots)
                  (set!
                    (array-ref best-slots s)
                    (array-ref cur-slots-ro (+ cbase s)))
                  (set! s (+ s 1))))
              (set! step.matched true)
              (break)]
            [(< sp text-len)
              (let
                [ch : i64 (cast (array-ref text sp) : i64)]
                [ok : bool false]
                (cond
                  [(= op rx-op-char) (set! ok (= ch (rx-inst-arg ins)))]
                  [(= op rx-op-any) (set! ok (!= ch 10))]
                  [(= op rx-op-class)
                    (set! ok (rx-class-test classes (rx-inst-arg ins) ch))]
                  [else unit])
                (when
                  ok
                  (rx-add-thread
                    prog
                    text
                    text-len
                    (rx-inst-out1 ins)
                    (+ sp 1)
                    num-slots
                    cur-slots-ro
                    cbase
                    tmp-slots
                    nxt-dense
                    nxt-slots
                    vis-dense
                    vis-sparse
                    stk-kind
                    stk-a
                    stk-b
                    (&mut counts))))]
            [else unit]))
        (set! i (+ i 1)))
      (set! step.cur-len counts.dst-len)
      (set! step.vis-len counts.vis-len))))

(define (rx-mask-test [mask : (& (Slice u64))] [b : i64]) : bool
  (let
    [word : u64 (array-ref mask (shr b 6))]
    (!= (bit-and (shr word (cast (bit-and b 63) : u64)) 1) 0)))

(define (rx-compute-start-mask
  [prog : (& (Slice u64))]
  [classes : (& (Slice u64))]
  [vis-dense : (&mut (Slice i32))]
  [vis-sparse : (&mut (Slice i32))]
  [stk-a : (&mut (Slice i32))]
  [mask : (&mut (Slice u64))]) : unit
  (let
    [vis-len : i64 0]
    [top : i64 1]
    [all-bits : u64 (bit-not (cast 0 : u64))]
    (set! (array-ref mask 0) 0)
    (set! (array-ref mask 1) 0)
    (set! (array-ref mask 2) 0)
    (set! (array-ref mask 3) 0)
    (set! (array-ref stk-a 0) 0)
    (while (> top 0)
      (set! top (- top 1))
      (let
        [pc : i64 (cast (array-ref stk-a top) : i64)]
        [vidx : i64 (cast (array-ref vis-sparse pc) : i64)]
        [already : bool
          (and (< vidx vis-len) (= (cast (array-ref vis-dense vidx) : i64) pc))]
        (when
          (not already)
          (set! (array-ref vis-dense vis-len) (cast pc : i32))
          (set! (array-ref vis-sparse pc) (cast vis-len : i32))
          (set! vis-len (+ vis-len 1))
          (let
            [ins : u64 (array-ref prog pc)]
            [op : u64 (rx-inst-op ins)]
            (cond
              [(or (= op rx-op-jmp) (= op rx-op-save) (= op rx-op-bol))
                (set! (array-ref stk-a top) (cast (rx-inst-out1 ins) : i32))
                (set! top (+ top 1))]
              [(= op rx-op-split)
                (set! (array-ref stk-a top) (cast (rx-inst-out2 ins) : i32))
                (set! top (+ top 1))
                (set! (array-ref stk-a top) (cast (rx-inst-out1 ins) : i32))
                (set! top (+ top 1))]
              [(= op rx-op-char)
                (let
                  [b : i64 (rx-inst-arg ins)]
                  [w : i64 (shr b 6)]
                  [bit : u64 (shl (cast 1 : u64) (cast (bit-and b 63) : u64))]
                  (set! (array-ref mask w) (bit-or (array-ref mask w) bit)))]
              [(= op rx-op-any)
                (set!
                  (array-ref mask 0)
                  (bit-or
                    (array-ref mask 0)
                    (bit-and all-bits (bit-not (shl (cast 1 : u64) 10)))))
                (set! (array-ref mask 1) all-bits)
                (set! (array-ref mask 2) all-bits)
                (set! (array-ref mask 3) all-bits)]
              [(= op rx-op-class)
                (let
                  [cbase : i64 (* (rx-inst-arg ins) 4)]
                  (set!
                    (array-ref mask 0)
                    (bit-or (array-ref mask 0) (array-ref classes cbase)))
                  (set!
                    (array-ref mask 1)
                    (bit-or (array-ref mask 1) (array-ref classes (+ cbase 1))))
                  (set!
                    (array-ref mask 2)
                    (bit-or (array-ref mask 2) (array-ref classes (+ cbase 2))))
                  (set!
                    (array-ref mask 3)
                    (bit-or (array-ref mask 3) (array-ref classes (+ cbase 3)))))]
              [else
                (set! (array-ref mask 0) all-bits)
                (set! (array-ref mask 1) all-bits)
                (set! (array-ref mask 2) all-bits)
                (set! (array-ref mask 3) all-bits)])))))))

(define (rx-pikevm-find-next
  [prog : (& (Slice u64))]
  [classes : (& (Slice u64))]
  [start-mask : (& (Slice u64))]
  [text : (& (Slice u8))]
  [text-len : i64]
  [start-pos : i64]
  [num-slots : i64]
  [init-slots : (& (Slice i32))]
  [tmp-slots : (&mut (Slice i32))]
  [best-slots : (&mut (Slice i32))]
  [dense-a : (&mut (Slice i32))]
  [slots-a : (&mut (Slice i32))]
  [dense-b : (&mut (Slice i32))]
  [slots-b : (&mut (Slice i32))]
  [vis-dense : (&mut (Slice i32))]
  [vis-sparse : (&mut (Slice i32))]
  [stk-kind : (&mut (Slice i32))]
  [stk-a : (&mut (Slice i32))]
  [stk-b : (&mut (Slice i32))]) : bool
  (let
    [step : StepState (StepState 0 0 false)]
    [parity : i64 0]
    [sp : i64 start-pos]
    (while (<= sp text-len)
      (when
        (and (not step.matched) (= step.cur-len 0))
        (while (and
          (< sp text-len)
          (not (rx-mask-test start-mask (cast (array-ref text sp) : i64))))
          (set! sp (+ sp 1))))
      (if (= parity 0)
        (begin
          (rx-pikevm-step
            prog
            classes
            text
            text-len
            sp
            num-slots
            init-slots
            tmp-slots
            best-slots
            dense-a
            slots-a
            dense-b
            slots-b
            vis-dense
            vis-sparse
            stk-kind
            stk-a
            stk-b
            (&mut step))
          (set! parity 1))
        (begin
          (rx-pikevm-step
            prog
            classes
            text
            text-len
            sp
            num-slots
            init-slots
            tmp-slots
            best-slots
            dense-b
            slots-b
            dense-a
            slots-a
            vis-dense
            vis-sparse
            stk-kind
            stk-a
            stk-b
            (&mut step))
          (set! parity 0)))
      (when (and step.matched (= step.cur-len 0)) (break))
      (set! sp (+ sp 1)))
    step.matched))

(define (rx-push-str [dst : (&mut dst (Slice u8))] [pos : i64] [s : (& s str)]) : i64
  (let
    [slen : i64 (string.string-length s)]
    [i : i64 0]
    [p : i64 pos]
    (while (< i slen)
      (set! (array-ref dst p) (cast (string.string-ref s i) : u8))
      (set! p (+ p 1))
      (set! i (+ i 1)))
    p))

(define (rx-push-u64-fixed
  [dst : (&mut dst (Slice u8))]
  [pos : i64]
  [val : u64]
  [width : i64]) : i64
  (let
    [v : u64 val]
    [i : i64 (- width 1)]
    (while (>= i 0)
      (set! (array-ref dst (+ pos i)) (cast (+ 48 (% v 10)) : u8))
      (set! v (/ v 10))
      (set! i (- i 1)))
    (+ pos width)))

(define (rx-push-u64 [dst : (&mut dst (Slice u8))] [pos : i64] [val : u64]) : i64
  (if (= val 0)
    (begin
      (set! (array-ref dst pos) 48)
      (+ pos 1))
    (let
      [digits : (Array u8 24) (make-array u8 24)]
      [v : u64 val]
      [cnt : i64 0]
      [p : i64 pos]
      (while (> v 0)
        (set! (array-ref digits cnt) (cast (+ 48 (% v 10)) : u8))
        (set! v (/ v 10))
        (set! cnt (+ cnt 1)))
      (while (> cnt 0)
        (set! cnt (- cnt 1))
        (set! (array-ref dst p) (array-ref digits cnt))
        (set! p (+ p 1)))
      p)))

(define (rx-push-hex
  [dst : (&mut dst (Slice u8))]
  [pos : i64]
  [val : u64]
  [width : i64]) : i64
  (let
    [v : u64 val]
    [i : i64 (- width 1)]
    (while (>= i 0)
      (let
        [nib : u64 (bit-and v 15)]
        [ch : u8
          (if (< nib 10)
            (cast (+ 48 nib) : u8)
            (cast (+ 87 nib) : u8))]
        (set! (array-ref dst (+ pos i)) ch)
        (set! v (shr v 4)))
      (set! i (- i 1)))
    (+ pos width)))

(define (rx-fill-corpus
  [dst : (&mut dst (Slice u8))]
  [n : i64]
  [cc : (&mut cc CorpusCounts)]) : unit
  (let
    [methods : (Array String 4) (array "GET" "POST" "PUT" "DELETE")]
    [paths : (Array String 4)
      (array
        "/api/v2/orders/"
        "/api/v2/users/"
        "/v1/billing/inv-"
        "/v2/metrics/node-")]
    [queries : (Array String 4)
      (array "?fmt=json&v=2" "?limit=50" "?dry_run=1" "")]
    [users : (Array String 4)
      (array "alice.smith" "bob_j9" "carol-ops" "dave.k2")]
    [domains : (Array String 4)
      (array "corp.example.org" "cloud-svc.com" "edge.internal.net" "app.io")]
    [errs : (Array String 4)
      (array "token_expired" "invalid_scope" "mfa_required" "session_revoked")]
    [msgs : (Array String 4)
      (array
        "timeout after 250ms"
        "disk flush retry 3"
        "peer reset connection"
        "wal checksum mismatch")]
    [tags : (Array String 4)
      (array
        "prod,us-east,v2"
        "stage,eu-west,v1"
        "canary,ap-1,v3"
        "prod,core,v4")]
    [state : u64 0x9e3779b97f4a7c15]
    [pos : i64 0]
    [rec : i64 0]
    (set! cc.type0 0)
    (set! cc.type1 0)
    (set! cc.type2 0)
    (set! cc.type3 0)
    (while (<= (+ pos 160) n)
      (set! state (+ (* state 6364136223846793005) 1442695040888963407))
      (let
        [r : u64 (shr state 16)]
        [kind : i64 (bit-and rec 3)]
        [sec : u64 (% r 60)]
        [min : u64 (% (shr r 6) 60)]
        [hr : u64 (% (shr r 12) 24)]
        [day : u64 (+ 1 (% (shr r 17) 28))]
        (set! pos (rx-push-str dst pos "2026-11-"))
        (set! pos (rx-push-u64-fixed dst pos day 2))
        (set! (array-ref dst pos) 84)
        (set! pos (+ pos 1))
        (set! pos (rx-push-u64-fixed dst pos hr 2))
        (set! (array-ref dst pos) 58)
        (set! pos (+ pos 1))
        (set! pos (rx-push-u64-fixed dst pos min 2))
        (set! (array-ref dst pos) 58)
        (set! pos (+ pos 1))
        (set! pos (rx-push-u64-fixed dst pos sec 2))
        (set! (array-ref dst pos) 90)
        (set! pos (+ pos 1))
        (cond
          [(= kind 0)
            (let
              [mi : i64 (cast (bit-and (shr r 22) 3) : i64)]
              [pi : i64 (cast (bit-and (shr r 24) 3) : i64)]
              [qi : i64 (cast (bit-and (shr r 26) 3) : i64)]
              [st-code : u64
                (if (= (bit-and (shr r 28) 3) 0)
                  503
                  200)]
              (set! pos (rx-push-str dst pos " INFO host=api-0"))
              (set! (array-ref dst pos) (cast (+ 48 (bit-and rec 7)) : u8))
              (set! pos (+ pos 1))
              (set! pos (rx-push-str dst pos " ip=10."))
              (set! pos (rx-push-u64 dst pos (bit-and (shr r 20) 255)))
              (set! (array-ref dst pos) 46)
              (set! pos (+ pos 1))
              (set! pos (rx-push-u64 dst pos (bit-and (shr r 28) 255)))
              (set! (array-ref dst pos) 46)
              (set! pos (+ pos 1))
              (set! pos (rx-push-u64 dst pos (+ 1 (bit-and (shr r 36) 254))))
              (set! pos (rx-push-str dst pos " req=\""))
              (set! pos (rx-push-str dst pos (array-ref methods mi)))
              (set! (array-ref dst pos) 32)
              (set! pos (+ pos 1))
              (set! pos (rx-push-str dst pos (array-ref paths pi)))
              (set! pos (rx-push-u64 dst pos (+ 1000 (% (shr r 30) 9000))))
              (set! pos (rx-push-str dst pos (array-ref queries qi)))
              (set! pos (rx-push-str dst pos "\" status="))
              (set! pos (rx-push-u64 dst pos st-code))
              (set! pos (rx-push-str dst pos " ms="))
              (set! pos (rx-push-u64 dst pos (+ 1 (% (shr r 34) 240))))
              (set! (array-ref dst pos) 46)
              (set! pos (+ pos 1))
              (set! pos (rx-push-u64 dst pos (% (shr r 40) 10)))
              (set! (array-ref dst pos) 10)
              (set! pos (+ pos 1))
              (set! cc.type0 (+ cc.type0 1)))]
          [(= kind 1)
            (set! state (+ (* state 6364136223846793005) 1442695040888963407))
            (let
              [u2 : u64 state]
              [ui : i64 (cast (bit-and (shr r 22) 3) : i64)]
              [di : i64 (cast (bit-and (shr r 24) 3) : i64)]
              [ei : i64 (cast (bit-and (shr r 26) 3) : i64)]
              (set! pos (rx-push-str dst pos " WARN host=auth-0"))
              (set! (array-ref dst pos) (cast (+ 48 (bit-and rec 7)) : u8))
              (set! pos (+ pos 1))
              (set! pos (rx-push-str dst pos " user="))
              (set! pos (rx-push-str dst pos (array-ref users ui)))
              (set! (array-ref dst pos) 64)
              (set! pos (+ pos 1))
              (set! pos (rx-push-str dst pos (array-ref domains di)))
              (set! pos (rx-push-str dst pos " trace="))
              (set! pos (rx-push-hex dst pos (shr r 16) 8))
              (set! (array-ref dst pos) 45)
              (set! pos (+ pos 1))
              (set! pos (rx-push-hex dst pos (shr r 32) 4))
              (set! (array-ref dst pos) 45)
              (set! pos (+ pos 1))
              (set! pos (rx-push-hex dst pos (shr u2 48) 4))
              (set! (array-ref dst pos) 45)
              (set! pos (+ pos 1))
              (set! pos (rx-push-hex dst pos (shr u2 32) 4))
              (set! (array-ref dst pos) 45)
              (set! pos (+ pos 1))
              (set! pos (rx-push-hex dst pos u2 12))
              (set! pos (rx-push-str dst pos " err=\""))
              (set! pos (rx-push-str dst pos (array-ref errs ei)))
              (set! (array-ref dst pos) 34)
              (set! pos (+ pos 1))
              (set! (array-ref dst pos) 10)
              (set! pos (+ pos 1))
              (set! cc.type1 (+ cc.type1 1)))]
          [(= kind 2)
            (let
              [mi : i64 (cast (bit-and (shr r 22) 3) : i64)]
              (set! pos (rx-push-str dst pos " ERROR host=db-0"))
              (set! (array-ref dst pos) (cast (+ 48 (bit-and rec 7)) : u8))
              (set! pos (+ pos 1))
              (set! pos (rx-push-str dst pos " ip=192.168."))
              (set! pos (rx-push-u64 dst pos (bit-and (shr r 24) 63)))
              (set! (array-ref dst pos) 46)
              (set! pos (+ pos 1))
              (set! pos (rx-push-u64 dst pos (+ 1 (bit-and (shr r 30) 254))))
              (set! pos (rx-push-str dst pos " op=write_wal retries="))
              (set! pos (rx-push-u64 dst pos (+ 1 (bit-and (shr r 38) 7))))
              (set! pos (rx-push-str dst pos " msg=\""))
              (set! pos (rx-push-str dst pos (array-ref msgs mi)))
              (set! (array-ref dst pos) 34)
              (set! pos (+ pos 1))
              (set! (array-ref dst pos) 10)
              (set! pos (+ pos 1))
              (set! cc.type2 (+ cc.type2 1)))]
          [else
            (let
              [ti : i64 (cast (bit-and (shr r 22) 3) : i64)]
              (set! pos (rx-push-str dst pos " DEBUG host=worker-0"))
              (set! (array-ref dst pos) (cast (+ 48 (bit-and rec 7)) : u8))
              (set! pos (+ pos 1))
              (set! pos (rx-push-str dst pos " metric=cache.hit_rate val=0."))
              (set!
                pos
                (rx-push-u64-fixed dst pos (+ 1000 (% (shr r 24) 9000)) 4))
              (set! pos (rx-push-str dst pos " tags=["))
              (set! pos (rx-push-str dst pos (array-ref tags ti)))
              (set! (array-ref dst pos) 93)
              (set! pos (+ pos 1))
              (set! (array-ref dst pos) 10)
              (set! pos (+ pos 1))
              (set! cc.type3 (+ cc.type3 1)))])
        (set! rec (+ rec 1))))
    (when
      (< pos n)
      (set! (array-ref dst pos) 35)
      (set! pos (+ pos 1))
      (while (< (+ pos 1) n)
        (set! (array-ref dst pos) 120)
        (set! pos (+ pos 1)))
      (when (< pos n) (set! (array-ref dst pos) 10) (set! pos (+ pos 1))))))

(define (rx-zero-u8 [n : i64]) : u8vec.Vec
  (let
    [v : u8vec.Vec (u8vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u8vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (rx-zero-i32 [n : i64]) : i32vec.Vec
  (let
    [v : i32vec.Vec (i32vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i32vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (rx-zero-u64 [n : i64]) : u64vec.Vec
  (let
    [v : u64vec.Vec (u64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (rx-bench [n : i64] [rounds : i64]) : u64
  (let
    [patterns : (Array String 7)
      (array
        "^(\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z) (INFO|WARN|ERROR|DEBUG)"
        "ip=(\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3})"
        "([a-z][a-z0-9._-]*)@([a-z0-9-]+(?:\\.[a-z0-9-]+)*\\.(?:org|com|net|io))"
        "\"(GET|POST|PUT|DELETE) (/[a-z0-9_/-]*)(\\?[a-z0-9_=&-]+)?\""
        "trace=([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})"
        "(?:err|msg)=\"([^\"\\n]+)\"|tags=\\[([a-z0-9,-]+)\\]$"
        "(status|ms|val)=(\\d+(?:\\.\\d+)?)")]
    [text : u8vec.Vec (rx-zero-u8 n)]
    [prog : u64vec.Vec (rx-zero-u64 rx-max-prog)]
    [classes : u64vec.Vec (rx-zero-u64 (* rx-max-classes 4))]
    [dense-a : i32vec.Vec (rx-zero-i32 rx-max-prog)]
    [slots-a : i32vec.Vec (rx-zero-i32 (* rx-max-prog rx-max-slots))]
    [dense-b : i32vec.Vec (rx-zero-i32 rx-max-prog)]
    [slots-b : i32vec.Vec (rx-zero-i32 (* rx-max-prog rx-max-slots))]
    [vis-dense : i32vec.Vec (rx-zero-i32 rx-max-prog)]
    [vis-sparse : i32vec.Vec (rx-zero-i32 rx-max-prog)]
    [stk-kind : i32vec.Vec (rx-zero-i32 rx-max-stack)]
    [stk-a : i32vec.Vec (rx-zero-i32 rx-max-stack)]
    [stk-b : i32vec.Vec (rx-zero-i32 rx-max-stack)]
    [init-slots : (Array i32 8) (array -1 -1 -1 -1 -1 -1 -1 -1)]
    [tmp-slots : (Array i32 8) (make-array i32 8)]
    [best-slots : (Array i32 8) (make-array i32 8)]
    [start-mask : (Array u64 4) (make-array u64 4)]
    [cc : CorpusCounts (CorpusCounts 0 0 0 0)]
    [expected : (Array i64 7) (make-array i64 7)]
    [acc : u64 rx-hash-basis]
    [round : i64 0]
    (rx-fill-corpus (u8vec.view-mut (&mut text)) n (&mut cc))
    (set!
      (array-ref expected 0)
      (+ (+ cc.type0 cc.type1) (+ cc.type2 cc.type3)))
    (set! (array-ref expected 1) (+ cc.type0 cc.type2))
    (set! (array-ref expected 2) cc.type1)
    (set! (array-ref expected 3) cc.type0)
    (set! (array-ref expected 4) cc.type1)
    (set! (array-ref expected 5) (+ cc.type1 (+ cc.type2 cc.type3)))
    (set! (array-ref expected 6) (+ (* 2 cc.type0) cc.type3))
    (while (< round rounds)
      (let
        [tv : (&mut text (Slice u8)) (u8vec.view-mut (&mut text))]
        [p : i64 (bit-and (* round 17) 31)]
        (while (< p n)
          (let
            [b : i64 (cast (array-ref tv p) : i64)]
            (when
              (and (>= b 48) (<= b 57))
              (set! (array-ref tv p) (cast (+ 48 (% (+ (- b 48) 1) 10)) : u8))))
          (set! p (+ p 32))))
      (let
        [pidx : i64 0]
        [cst : CompileState (CompileState 0 0 0 0 0 0)]
        (while (< pidx 7)
          (rx-compile
            (array-ref patterns pidx)
            (&mut cst)
            (u64vec.view-mut (&mut prog))
            (u64vec.view-mut (&mut classes)))
          (rx-compute-start-mask
            (u64vec.view (& prog))
            (u64vec.view (& classes))
            (i32vec.view-mut (&mut vis-dense))
            (i32vec.view-mut (&mut vis-sparse))
            (i32vec.view-mut (&mut stk-a))
            (&mut start-mask))
          (set! acc (rx-mix acc (cast cst.prog-len : u64)))
          (let
            [num-slots : i64 (* cst.num-groups 2)]
            [pos : i64 0]
            [matches : i64 0]
            [tv : (& text (Slice u8)) (u8vec.view (& text))]
            [pv : (& prog (Slice u64)) (u64vec.view (& prog))]
            [cv : (& classes (Slice u64)) (u64vec.view (& classes))]
            (while (<= pos n)
              (let
                [found : bool
                  (rx-pikevm-find-next
                    pv
                    cv
                    (& start-mask)
                    tv
                    n
                    pos
                    num-slots
                    (& init-slots)
                    (&mut tmp-slots)
                    (&mut best-slots)
                    (i32vec.view-mut (&mut dense-a))
                    (i32vec.view-mut (&mut slots-a))
                    (i32vec.view-mut (&mut dense-b))
                    (i32vec.view-mut (&mut slots-b))
                    (i32vec.view-mut (&mut vis-dense))
                    (i32vec.view-mut (&mut vis-sparse))
                    (i32vec.view-mut (&mut stk-kind))
                    (i32vec.view-mut (&mut stk-a))
                    (i32vec.view-mut (&mut stk-b)))]
                (when (not found) (break))
                (let
                  [s0 : i64 (cast (array-ref best-slots 0) : i64)]
                  [e0 : i64 (cast (array-ref best-slots 1) : i64)]
                  [g : i64 1]
                  (when
                    (or (< s0 pos) (< e0 s0) (> e0 n))
                    (io.panic "regex_pikevm: invalid match span"))
                  (set! matches (+ matches 1))
                  (set! acc (rx-mix acc (cast s0 : u64)))
                  (set! acc (rx-mix acc (cast e0 : u64)))
                  (when
                    (< s0 e0)
                    (set! acc (rx-mix acc (cast (array-ref tv s0) : u64)))
                    (set!
                      acc
                      (rx-mix acc (cast (array-ref tv (shr (+ s0 e0) 1)) : u64)))
                    (set! acc (rx-mix acc (cast (array-ref tv (- e0 1)) : u64))))
                  (while (< g cst.num-groups)
                    (let
                      [gs : i64 (cast (array-ref best-slots (* g 2)) : i64)]
                      [ge : i64
                        (cast (array-ref best-slots (+ (* g 2) 1)) : i64)]
                      (when
                        (and
                          (not (and (= gs -1) (= ge -1)))
                          (or (< gs s0) (< ge gs) (> ge e0)))
                        (io.panic "regex_pikevm: invalid capture group span"))
                      (set! acc (rx-mix acc (cast (+ gs 1) : u64)))
                      (set! acc (rx-mix acc (cast (+ ge 1) : u64))))
                    (set! g (+ g 1)))
                  (if (> e0 s0)
                    (set! pos e0)
                    (set! pos (+ e0 1))))))
            (when
              (!= matches (array-ref expected pidx))
              (io.panic "regex_pikevm: match count invariant failed"))
            (set! acc (rx-mix acc (cast matches : u64))))
          (set! pidx (+ pidx 1))))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [n : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (rx-bench n rounds))
    0))