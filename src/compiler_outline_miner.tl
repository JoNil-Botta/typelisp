;; compiler_outline_miner.tl - Repeated-run mining and selection for the machine
;; outliners. A client fills `CompilerBackendOutline` with its token sequence
;; (`seq`/`seq-line`, token sizes) and reads the chosen helpers and the edits
;; per line back: the legacy text outliner (compiler_backend_peephole) over
;; assembly lines, the typed MIR outliner (compiler_x64_mir_shrink) over
;; `MirInstr`s.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as backend_label_i64_map)
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector i64 core) as outline_i64s)

(define (has-bits? [flags : i64] [mask : i64]) : bool
  (!= (bit-and flags mask) 0))

(defstruct CompilerBackendOutline
  (start outline_i64s.Vec)
  (first outline_i64s.Vec)
  (last outline_i64s.Vec)
  (kind outline_i64s.Vec)
  (block outline_i64s.Vec)
  (token outline_i64s.Vec)
  (edit outline_i64s.Vec)
  (mark outline_i64s.Vec)
  (token-line outline_i64s.Vec)
  (token-bytes outline_i64s.Vec)
  (token-helper outline_i64s.Vec)
  (token-tail outline_i64s.Vec)
  (tokens backend_label_i64_map.Map)
  (fn-flags outline_i64s.Vec)
  (fn-block outline_i64s.Vec)
  (block-fn outline_i64s.Vec)
  (block-term outline_i64s.Vec)
  (block-target outline_i64s.Vec)
  (block-flags outline_i64s.Vec)
  (labels backend_label_i64_map.Map)
  (taken backend_label_i64_map.Map)
  (seq outline_i64s.Vec)
  (seq-line outline_i64s.Vec)
  (helper-pos outline_i64s.Vec)
  (helper-len outline_i64s.Vec)
  (helper-stdlib outline_i64s.Vec)
  (fn-xdata outline_i64s.Vec)
  (tail-base i64)
  (tails i64)
  (size i64))

(define compiler-backend-outline-fn-stdlib : i64
  64)
(define compiler-backend-outline-max-run : i64
  24)

(define (compiler-backend-outline-empty) : CompilerBackendOutline
  (CompilerBackendOutline
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 4096)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (backend_label_i64_map.with-capacity 4096)
    (outline_i64s.with-capacity 256)
    (outline_i64s.with-capacity 256)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (backend_label_i64_map.with-capacity 4096)
    (backend_label_i64_map.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 1024)
    (outline_i64s.with-capacity 64)
    (outline_i64s.with-capacity 64)
    (outline_i64s.with-capacity 64)
    (outline_i64s.with-capacity 256)
    0
    0
    0))

(define (compiler-backend-outline-at [v : (& outline_i64s.Vec)] [i : i64]) : i64
  (outline_i64s.get v i 0))

(define (compiler-backend-outline-last
  [v : (& outline_i64s.Vec)]
  [fallback : i64]) : i64
  (outline_i64s.get v (- v.len 1) fallback))

(define (compiler-backend-outline-filled [n : i64] [value : i64]) : outline_i64s.Vec
  (let
    [v : outline_i64s.Vec (outline_i64s.with-capacity (+ n 1))]
    (for [_ (iterator.range 0 n)]
      (outline_i64s.push-ref! (&mut v) value))
    v))

(define (compiler-backend-outline-separate!
  [st : (&mut CompilerBackendOutline)]) : unit
  (when
    (and (> st.seq.len 0) (>= (compiler-backend-outline-last (& st.seq) -1) 0))
    (outline_i64s.push-ref! (&mut st.seq) -1)
    (outline_i64s.push-ref! (&mut st.seq-line) -1)))

;; osC candidates: repeated n-grams of the runs, with their occurrences.
(defstruct CompilerBackendOutlineCands
  (occ outline_i64s.Vec)
  (off outline_i64s.Vec)
  (count outline_i64s.Vec)
  (len outline_i64s.Vec)
  (bytes outline_i64s.Vec)
  (helper outline_i64s.Vec))

;; One mining level: the occurrences of each repeated n-gram, grouped.
(defstruct CompilerBackendOutlineLevel
  (pos outline_i64s.Vec)
  (off outline_i64s.Vec)
  (bytes outline_i64s.Vec)
  (helper outline_i64s.Vec))

(define (compiler-backend-outline-level-clear!
  [lv : (&mut CompilerBackendOutlineLevel)]) : unit
  (set! lv.pos.len 0)
  (set! lv.off.len 0)
  (set! lv.bytes.len 0)
  (set! lv.helper.len 0)
  (outline_i64s.push-ref! (&mut lv.off) 0))

(define (compiler-backend-outline-benefit
  [n : i64]
  [bytes : i64]
  [helper : i64]) : i64
  (- (* n (- bytes 5)) (+ helper 1)))

;; Groups raw groups `raw` of the pairs (group, position) with two or more
;; members into `next`, recording each profitable n-gram of `len` tokens.
(define (compiler-backend-outline-regroup!
  [pair-g : (& outline_i64s.Vec)]
  [pair-p : (& outline_i64s.Vec)]
  [raw-bytes : (& outline_i64s.Vec)]
  [raw-helper : (& outline_i64s.Vec)]
  [next : (&mut CompilerBackendOutlineLevel)]
  [cands : (&mut CompilerBackendOutlineCands)]
  [len : i64]) : unit
  (let
    [nraw : i64 raw-bytes.len]
    [count : outline_i64s.Vec (compiler-backend-outline-filled nraw 0)]
    [group : outline_i64s.Vec (compiler-backend-outline-filled nraw -1)]
    [cursor : outline_i64s.Vec (outline_i64s.with-capacity 64)]
    (compiler-backend-outline-level-clear! next)
    (for [i (iterator.range 0 pair-g.len)]
      (let
        [g : i64 (compiler-backend-outline-at pair-g i)]
        (outline_i64s.set-ref!
          (&mut count)
          g
          (+ (compiler-backend-outline-at (& count) g) 1))))
    (for [r (iterator.range 0 nraw)]
      (let
        [n : i64 (compiler-backend-outline-at (& count) r)]
        (when
          (>= n 2)
          (let
            [start : i64 (compiler-backend-outline-last (& next.off) 0)]
            (outline_i64s.set-ref! (&mut group) r next.bytes.len)
            (outline_i64s.push-ref! (&mut cursor) start)
            (outline_i64s.push-ref! (&mut next.off) (+ start n))
            (outline_i64s.push-ref!
              (&mut next.bytes)
              (compiler-backend-outline-at raw-bytes r))
            (outline_i64s.push-ref!
              (&mut next.helper)
              (compiler-backend-outline-at raw-helper r))))))
    (for [_ (iterator.range 0 (compiler-backend-outline-last (& next.off) 0))]
      (outline_i64s.push-ref! (&mut next.pos) 0))
    (for [i (iterator.range 0 pair-g.len)]
      (let
        [g : i64
          (compiler-backend-outline-at
            (& group)
            (compiler-backend-outline-at pair-g i))]
        (when
          (>= g 0)
          (let
            [at : i64 (compiler-backend-outline-at (& cursor) g)]
            (outline_i64s.set-ref!
              (&mut next.pos)
              at
              (compiler-backend-outline-at pair-p i))
            (outline_i64s.set-ref! (&mut cursor) g (+ at 1))))))
    (when
      (>= len 2)
      (for [g (iterator.range 0 next.bytes.len)]
        (let
          [lo : i64 (compiler-backend-outline-at (& next.off) g)]
          [hi : i64 (compiler-backend-outline-at (& next.off) (+ g 1))]
          [bytes : i64 (compiler-backend-outline-at (& next.bytes) g)]
          [helper : i64 (compiler-backend-outline-at (& next.helper) g)]
          (when
            (and
              (> bytes 5)
              (> (compiler-backend-outline-benefit (- hi lo) bytes helper) 0))
            (outline_i64s.push-ref! (&mut cands.off) cands.occ.len)
            (outline_i64s.push-ref! (&mut cands.count) (- hi lo))
            (outline_i64s.push-ref! (&mut cands.len) len)
            (outline_i64s.push-ref! (&mut cands.bytes) bytes)
            (outline_i64s.push-ref! (&mut cands.helper) helper)
            (for [i (iterator.range lo hi)]
              (outline_i64s.push-ref!
                (&mut cands.occ)
                (compiler-backend-outline-at (& next.pos) i)))))))))

;; Level-wise mining: a repeated (n+1)-gram extends a repeated n-gram, so each
;; level only revisits the occurrences the previous one kept.
(define (compiler-backend-outline-mine [st : (& CompilerBackendOutline)]) : CompilerBackendOutlineCands
  (let
    [cands : CompilerBackendOutlineCands
      (CompilerBackendOutlineCands
        (outline_i64s.with-capacity 1024)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256))]
    [cur : CompilerBackendOutlineLevel
      (CompilerBackendOutlineLevel
        (outline_i64s.with-capacity 1024)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256))]
    [next : CompilerBackendOutlineLevel
      (CompilerBackendOutlineLevel
        (outline_i64s.with-capacity 1024)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256)
        (outline_i64s.with-capacity 256))]
    [pair-g : outline_i64s.Vec (outline_i64s.with-capacity 1024)]
    [pair-p : outline_i64s.Vec (outline_i64s.with-capacity 1024)]
    [raw-bytes : outline_i64s.Vec (outline_i64s.with-capacity 1024)]
    [raw-helper : outline_i64s.Vec (outline_i64s.with-capacity 1024)]
    [keys : backend_label_i64_map.Map
      (backend_label_i64_map.with-capacity 4096)]
    [k : i64 (+ st.token-line.len 1)]
    [nseq : i64 st.seq.len]
    [len : i64 1]
    ;; Level 1: the raw groups are the tokens themselves.
    (for [tok (iterator.range 0 st.token-line.len)]
      (outline_i64s.push-ref!
        (&mut raw-bytes)
        (compiler-backend-outline-at (& st.token-bytes) tok))
      (outline_i64s.push-ref!
        (&mut raw-helper)
        (compiler-backend-outline-at (& st.token-helper) tok)))
    (for [p (iterator.range 0 nseq)]
      (let
        [tok : i64 (compiler-backend-outline-at (& st.seq) p)]
        (when
          (>= tok 0)
          (outline_i64s.push-ref! (&mut pair-g) tok)
          (outline_i64s.push-ref! (&mut pair-p) p))))
    (compiler-backend-outline-regroup!
      (& pair-g)
      (& pair-p)
      (& raw-bytes)
      (& raw-helper)
      (&mut cur)
      (&mut cands)
      1)
    (while (and (> cur.bytes.len 0) (< len compiler-backend-outline-max-run))
      (set! pair-g.len 0)
      (set! pair-p.len 0)
      (set! raw-bytes.len 0)
      (set! raw-helper.len 0)
      (backend_label_i64_map.clear-ref! (&mut keys))
      (for [g (iterator.range 0 cur.bytes.len)]
        (for [i
          (iterator.range
            (compiler-backend-outline-at (& cur.off) g)
            (compiler-backend-outline-at (& cur.off) (+ g 1)))]
          (let
            [p : i64 (compiler-backend-outline-at (& cur.pos) i)]
            [q : i64 (+ p len)]
            [tok : i64
              (if (< q nseq)
                (compiler-backend-outline-at (& st.seq) q)
                -1)]
            (when
              (>= tok 0)
              (let
                [key : i64 (+ (* g k) tok)]
                [raw : i64 (backend_label_i64_map.get-value-or (& keys) key 0)]
                (when
                  (= raw 0)
                  (outline_i64s.push-ref!
                    (&mut raw-bytes)
                    (+
                      (compiler-backend-outline-at (& cur.bytes) g)
                      (compiler-backend-outline-at (& st.token-bytes) tok)))
                  (outline_i64s.push-ref!
                    (&mut raw-helper)
                    (+
                      (compiler-backend-outline-at (& cur.helper) g)
                      (compiler-backend-outline-at (& st.token-helper) tok)))
                  (set! raw raw-bytes.len)
                  (backend_label_i64_map.insert-ref! (&mut keys) key raw))
                (outline_i64s.push-ref! (&mut pair-g) (- raw 1))
                (outline_i64s.push-ref! (&mut pair-p) p))))))
      (+= len 1)
      (compiler-backend-outline-regroup!
        (& pair-g)
        (& pair-p)
        (& raw-bytes)
        (& raw-helper)
        (&mut next)
        (&mut cands)
        len)
      (compiler-backend-outline-level-copy! (& next) (&mut cur)))
    cands))

(define (compiler-backend-outline-copy-into!
  [from : (& outline_i64s.Vec)]
  [to : (&mut outline_i64s.Vec)]) : unit
  (set! to.len 0)
  (for [i (iterator.range 0 from.len)]
    (outline_i64s.push-ref! to (compiler-backend-outline-at from i))))

(define (compiler-backend-outline-level-copy!
  [from : (& CompilerBackendOutlineLevel)]
  [to : (&mut CompilerBackendOutlineLevel)]) : unit
  (compiler-backend-outline-copy-into! (& from.pos) (&mut to.pos))
  (compiler-backend-outline-copy-into! (& from.off) (&mut to.off))
  (compiler-backend-outline-copy-into! (& from.bytes) (&mut to.bytes))
  (compiler-backend-outline-copy-into! (& from.helper) (&mut to.helper)))

;; Candidate ids fit below 2^28; the benefit sits above them.
(define compiler-backend-outline-heap-shift : i64
  268435456)

(define (compiler-backend-outline-heap-push!
  [heap : (&mut outline_i64s.Vec)]
  [x : i64]) : unit
  (outline_i64s.push-ref! heap x)
  (let
    [i : i64 (- heap.len 1)]
    (while (> i 0)
      (let
        [parent : i64 (/ (- i 1) 2)]
        [pv : i64 (compiler-backend-outline-at heap parent)]
        (if (< pv x)
          (begin
            (outline_i64s.set-ref! heap i pv)
            (outline_i64s.set-ref! heap parent x)
            (set! i parent))
          (set! i 0))))))

(define (compiler-backend-outline-heap-pop! [heap : (&mut outline_i64s.Vec)]) : i64
  (let
    [top : i64 (compiler-backend-outline-at heap 0)]
    [n : i64 (- heap.len 1)]
    [x : i64 (compiler-backend-outline-at heap n)]
    [i : i64 0]
    (set! heap.len n)
    (when
      (> n 0)
      (outline_i64s.set-ref! heap 0 x)
      (while (< (+ (* i 2) 1) n)
        (let
          [l : i64 (+ (* i 2) 1)]
          [c : i64
            (if (and
              (< (+ l 1) n)
              (>
                (compiler-backend-outline-at heap (+ l 1))
                (compiler-backend-outline-at heap l)))
              (+ l 1)
              l)]
          [cv : i64 (compiler-backend-outline-at heap c)]
          (if (> cv x)
            (begin
              (outline_i64s.set-ref! heap i cv)
              (outline_i64s.set-ref! heap c x)
              (set! i c))
            (set! i n)))))
    top))

;; The occurrences of `c` still free, taken left to right without overlap;
;; with `apply?` they are claimed for helper `helper`.
(define (compiler-backend-outline-claim!
  [st : (&mut CompilerBackendOutline)]
  [cands : (& CompilerBackendOutlineCands)]
  [used : (&mut outline_i64s.Vec)]
  [c : i64]
  [apply? : bool]
  [helper : i64]) : i64
  (let
    [len : i64 (compiler-backend-outline-at (& cands.len) c)]
    [lo : i64 (compiler-backend-outline-at (& cands.off) c)]
    [hi : i64 (+ lo (compiler-backend-outline-at (& cands.count) c))]
    [last-end : i64 -1]
    [n : i64 0]
    (for [i (iterator.range lo hi)]
      (let
        [p : i64 (compiler-backend-outline-at (& cands.occ) i)]
        (when
          (and
            (>= p last-end)
            (all? [q (iterator.range p (+ p len))]
              (= (compiler-backend-outline-at used q) 0)))
          (+= n 1)
          (set! last-end (+ p len))
          (when
            apply?
            (when
              (= n 1)
              (outline_i64s.push-ref! (&mut st.helper-pos) p)
              (outline_i64s.push-ref! (&mut st.helper-len) len)
              (outline_i64s.push-ref! (&mut st.helper-stdlib) 1))
            (let
              [line : i64 (compiler-backend-outline-at (& st.seq-line) p)]
              [b : i64 (compiler-backend-outline-at (& st.block) line)]
              [f : i64 (compiler-backend-outline-at (& st.block-fn) b)]
              (when
                (not
                  (has-bits?
                    (compiler-backend-outline-at (& st.fn-flags) f)
                    compiler-backend-outline-fn-stdlib))
                (outline_i64s.set-ref! (&mut st.helper-stdlib) (- helper 1) 0)))
            (for [q (iterator.range p (+ p len))]
              (outline_i64s.set-ref! used q 1)
              (outline_i64s.set-ref!
                (&mut st.edit)
                (compiler-backend-outline-at (& st.seq-line) q)
                (if (= q p)
                  (+ 3 (* 4 helper))
                  1)))))))
    n))

;; Greedy selection by benefit, re-evaluated lazily as occurrences are taken.
(define (compiler-backend-outline-select! [st : (&mut CompilerBackendOutline)]) : unit
  (let
    [cands : CompilerBackendOutlineCands (compiler-backend-outline-mine st)]
    [used : outline_i64s.Vec (compiler-backend-outline-filled st.seq.len 0)]
    [heap : outline_i64s.Vec (outline_i64s.with-capacity (+ cands.len.len 1))]
    (for [c (iterator.range 0 cands.len.len)]
      (compiler-backend-outline-heap-push!
        (&mut heap)
        (+
          (*
            (compiler-backend-outline-benefit
              (compiler-backend-outline-at (& cands.count) c)
              (compiler-backend-outline-at (& cands.bytes) c)
              (compiler-backend-outline-at (& cands.helper) c))
            compiler-backend-outline-heap-shift)
          c)))
    (while (> heap.len 0)
      (let
        [top : i64 (compiler-backend-outline-heap-pop! (&mut heap))]
        [old : i64 (/ top compiler-backend-outline-heap-shift)]
        [c : i64 (- top (* old compiler-backend-outline-heap-shift))]
        [n : i64
          (compiler-backend-outline-claim! st (& cands) (&mut used) c false 0)]
        [ben : i64
          (compiler-backend-outline-benefit
            n
            (compiler-backend-outline-at (& cands.bytes) c)
            (compiler-backend-outline-at (& cands.helper) c))]
        (cond
          [(<= ben 0) unit]
          [(< ben old)
            (compiler-backend-outline-heap-push!
              (&mut heap)
              (+ (* ben compiler-backend-outline-heap-shift) c))]
          [else
            (compiler-backend-outline-claim!
              st
              (& cands)
              (&mut used)
              c
              true
              (+ st.helper-pos.len 1))
            unit])))))