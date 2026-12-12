;; diff-fuzzer - seeded, reproducible TypeLisp differential fuzzer generator.
;;
;; usage:
;;   diff-fuzzer <seed> [--mode <auto|arith|loops|borrow|arena|spmd|mixed|
;;     closures|views|cleanup|enums|traps|generic|fill|neg|neg-control>]
;;   diff-fuzzer --batch <seed-start> <count> <out-dir> [classic|valid|fill|neg|all]
;;
;; Emits valid, bounded, deterministic TypeLisp programs exercising arithmetic,
;; if/match, nested while/for with continue/break (including multi-latch loops),
;; Box, __tl_dyn-array (array-ref/set!/array-length/__tl_array-push!), structs,
;; &/&mut borrows, scoped with-arena/with-scratch with tl_arena_poison_enable,
;; first-class arenas (arena.make/in-arena/with-escape/destroy-safe!), closures
;; (scalar, reference and &mut captures, immediate invocation, struct-field
;; function values), nested slice views with explicit (& view) weakening,
;; implicit cleanups (with across early-return/if/match/loop, let discharge),
;; SPMD foreach/spmd-reduce kernels, enums with owning payloads moved through
;; match arms, runtime traps (division, shift count, bounds), comptime-type
;; template functions over owned and borrowed arguments, and counted fills of
;; fresh vectors.
;;
;; The negative mode (`neg`) takes a valid arena or closures seed and injects
;; one probe function committing exactly one named ownership violation; the
;; checker must reject it with one of the ownership/region diagnostic codes
;; the manifest records for that violation kind. `neg-control` is the same
;; program without the violation and must be accepted.
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.random)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)

(defstruct GenState
  (seed i64)
  (chunks svec.Vec)
  (hook String)
  (label String)
  (expect i64)
  (codes String))

;; Expected verdicts recorded in the batch manifest.
(define expect-run : i64
  0)
(define expect-trap : i64
  1)
(define expect-reject : i64
  2)

(define (gen-init [seed : i64]) : GenState
  (let
    [mixed : i64
      (+
        (*
          (%
            (if (< seed 0)
              (neg seed)
              seed)
            2000000)
          1009)
        17)]
    [s0 : random.RandomState (random.seed mixed)]
    [d1 : random.RandomDraw (random.next s0)]
    [d2 : random.RandomDraw (random.next (random.draw-state d1))]
    [d3 : random.RandomDraw (random.next (random.draw-state d2))]
    (GenState
      (random.state-seed (random.draw-state d3))
      (svec.new)
      ""
      ""
      expect-run
      "-")))

(define (gen-next! [g : (&mut g GenState)]) : i64
  (let
    [draw : random.RandomDraw (random.next (random.seed g.seed))]
    (set! g.seed (random.state-seed (random.draw-state draw)))
    (random.draw-value draw)))

(define (gen-range! [g : (&mut g GenState)] [lo : i64] [hi : i64]) : i64
  (let
    [span : i64 (- hi lo)]
    (if (<= span 0)
      lo
      (+ lo (% (gen-next! g) span)))))

(define (emit! [g : (&mut g GenState)] [text : String]) : unit
  (svec.push-ref! (&mut g.chunks) text))

(define (emit-ln! [g : (&mut g GenState)] [text : String]) : unit
  (svec.push-ref! (&mut g.chunks) text)
  (svec.push-ref! (&mut g.chunks) "\n"))

(define (emit-hook! [g : (&mut g GenState)]) : unit
  (when
    (> (string.string-length (& g.hook)) 0)
    (emit-ln! g (string.copy (& g.hook)))))

(define (gen-render [g : (& g GenState)]) : String
  (let
    [buf : text_buf.TextBuf (text_buf.empty)]
    [n : i64 (svec.len (& g.chunks))]
    [i : i64 0]
    (while (< i n)
      (text_buf.append! buf (svec.get (& g.chunks) i ""))
      (+= i 1))
    (text_buf.render buf)))

(define (gen-arith-expr
  [g : (&mut g GenState)]
  [depth : i64]
  [v1 : String]
  [v2 : String]
  [v3 : String]) : String
  (if (<= depth 0)
    (let
      [pick : i64 (gen-range! g 0 6)]
      (cond
        [(= pick 0) v1]
        [(= pick 1) v2]
        [(= pick 2) v3]
        [(= pick 3)
          (str_cat.str-cat
            "(cast "
            (string.int->string (gen-range! g 1 29))
            " : i64)")]
        [(= pick 4)
          (str_cat.str-cat
            "(neg (cast "
            (string.int->string (gen-range! g 1 17))
            " : i64))")]
        [else (str_cat.str-cat "(bit-and " v1 " 255)")]))
    (let
      [op : i64 (gen-range! g 0 10)]
      [lhs : String
        (gen-arith-expr
          g
          (- depth 1)
          (string.copy v1)
          (string.copy v2)
          (string.copy v3))]
      [rhs : String (gen-arith-expr g (- depth 1) v2 v3 v1)]
      (cond
        [(= op 0) (str_cat.str-cat "(bit-and (+ " lhs " " rhs ") 1048575)")]
        [(= op 1) (str_cat.str-cat "(bit-and (- " lhs " " rhs ") 1048575)")]
        [(= op 2)
          (str_cat.str-cat
            "(bit-and (* (bit-and "
            lhs
            " 1023) (bit-and "
            rhs
            " 1023)) 1048575)")]
        [(= op 3) (str_cat.str-cat "(/ " lhs " (+ (bit-and " rhs " 7) 1))")]
        [(= op 4) (str_cat.str-cat "(% " lhs " (+ (bit-and " rhs " 7) 1))")]
        [(= op 5) (str_cat.str-cat "(bit-xor " lhs " " rhs ")")]
        [(= op 6)
          (str_cat.str-cat
            "(bit-or (bit-and "
            lhs
            " 4095) (bit-and "
            rhs
            " 4095))")]
        [(= op 7)
          (str_cat.str-cat "(shl (bit-and " lhs " 4095) (bit-and " rhs " 3))")]
        [(= op 8)
          (str_cat.str-cat "(shr (bit-and " lhs " 65535) (bit-and " rhs " 3))")]
        [else
          (str_cat.str-cat
            "(if (< "
            (string.copy lhs)
            " "
            (string.copy rhs)
            ") (bit-and (+ "
            lhs
            " 3) 1048575) (bit-and (- "
            rhs
            " 1) 1048575))")]))))

(define (emit-report-helper [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.runtime)")
  (emit-ln! g "")
  (emit-ln! g "(define (write-str [s : (& s str)]) : unit")
  (emit-ln! g "  (let [len : i64 (runtime.string-length s)]")
  (emit-ln! g "    (unsafe (runtime.os-write 1 (string-data s) len))")
  (emit-ln! g "    unit))")
  (emit-ln! g "")
  (emit-ln! g "(define (report-out [out : i64] [aux : i64]) : unit")
  (emit-ln!
    g
    "  (let [s1 : String (runtime.int-to-string out)] [s2 : String (runtime.int-to-string aux)]")
  (emit-ln! g "    (write-str \"out=\")")
  (emit-ln! g "    (write-str (& s1))")
  (emit-ln! g "    (write-str \" aux=\")")
  (emit-ln! g "    (write-str (& s2))")
  (emit-ln! g "    (write-str \"\\n\")))")
  (emit-ln! g ""))

(define (emit-common-types [g : (&mut g GenState)]) : unit
  (emit-report-helper g)
  (emit-ln! g "(defstruct AccPair (a i64) (b i64))")
  (emit-ln!
    g
    "(defstruct BoxedState (pair AccPair) (cell (Box i64)) (hits i64))")
  (emit-ln! g "(defenum OpKind (Add i64) (Mix i64 i64) (Invert) (Skip))")
  (emit-ln!
    g
    "(defenum TreeNode (Leaf i64) (Fork (Box TreeNode) (Box TreeNode)))")
  (emit-ln! g "")
  (emit-ln! g "(define (tree-sum [t : (& t TreeNode)]) : i64")
  (emit-ln! g "  (match t")
  (emit-ln! g "    [(Leaf v) v]")
  (emit-ln!
    g
    "    [(Fork l r) (bit-and (+ (tree-sum l) (tree-sum r)) 1048575)]))")
  (emit-ln! g "")
  (emit-ln!
    g
    "(define (apply-op [op : OpKind] [st : (&mut st BoxedState)] [bias : i64]) : i64")
  (emit-ln! g "  (match op")
  (emit-ln! g "    [(Add n)")
  (emit-ln!
    g
    "      (set! st.pair.a (bit-and (+ st.pair.a (+ n bias)) 1048575))")
  (emit-ln! g "      (set! st.hits (+ st.hits 1))")
  (emit-ln! g "      st.pair.a]")
  (emit-ln! g "    [(Mix x y)")
  (emit-ln!
    g
    "      (set! (deref st.cell) (bit-and (+ (deref st.cell) (bit-xor x y)) 1048575))")
  (emit-ln! g "      (set! st.pair.b (bit-and (+ st.pair.b x) 1048575))")
  (emit-ln! g "      (deref st.cell)]")
  (emit-ln! g "    [(Invert)")
  (emit-ln! g "      (let [tmp : i64 st.pair.a]")
  (emit-ln! g "        (set! st.pair.a st.pair.b)")
  (emit-ln! g "        (set! st.pair.b (bit-and (+ tmp 7) 1048575))")
  (emit-ln! g "        st.pair.b)]")
  (emit-ln! g "    [(Skip) (bit-and (+ st.hits bias) 1048575)]))")
  (emit-ln! g "")
  (emit-ln! g "(define (read-state [st : (& st BoxedState)]) : i64")
  (emit-ln!
    g
    "  (bit-and (+ (+ st.pair.a st.pair.b) (+ (deref st.cell) (* st.hits 13))) 1048575))")
  (emit-ln! g "")
  (emit-ln!
    g
    "(define (reborrow-probe [st : (&mut st BoxedState)] [delta : i64]) : i64")
  (emit-ln! g "  (let [before : i64 (read-state st)]")
  (emit-ln! g "    (set! st.pair.a (bit-and (+ st.pair.a delta) 1048575))")
  (emit-ln! g "    (bit-and (+ before (read-state st)) 1048575)))")
  (emit-ln! g ""))

(define (emit-dyn-array-helpers [g : (&mut g GenState)]) : unit
  (emit-ln!
    g
    "(define (push-and-mix [xs : (&mut xs (__tl_dyn-array i64))] [v : i64] [k : i64]) : i64")
  (emit-ln! g "  (__tl_array-push! xs v)")
  (emit-ln! g "  (let [n : i64 (array-length xs)]")
  (emit-ln! g "    (if (> n 0)")
  (emit-ln! g "      (let [idx : i64 (% (bit-and k 255) n)]")
  (emit-ln!
    g
    "        (set! (array-ref xs idx) (bit-and (+ (array-ref xs idx) v) 1048575))")
  (emit-ln! g "        (array-ref xs idx))")
  (emit-ln! g "      0)))")
  (emit-ln! g "")
  (emit-ln! g "(define (sum-slice [view : (& view (Slice i64))]) : i64")
  (emit-ln! g "  (let [acc : i64 0] [n : i64 (array-length view)] [i : i64 0]")
  (emit-ln! g "    (while (< i n)")
  (emit-ln!
    g
    "      (set! acc (bit-and (+ (* acc 3) (array-ref view i)) 1048575))")
  (emit-ln! g "      (+= i 1))")
  (emit-ln! g "    acc))")
  (emit-ln! g "")
  (emit-ln!
    g
    "(define (bump-slice [view : (&mut view (Slice i64))] [delta : i64]) : i64")
  (emit-ln! g "  (let [acc : i64 0] [n : i64 (array-length view)] [i : i64 0]")
  (emit-ln! g "    (while (< i n)")
  (emit-ln!
    g
    "      (set! (array-ref view i) (bit-and (+ (array-ref view i) (+ delta i)) 1048575))")
  (emit-ln! g "      (set! acc (bit-and (+ acc (array-ref view i)) 1048575))")
  (emit-ln! g "      (+= i 1))")
  (emit-ln! g "    acc))")
  (emit-ln! g "")
  (emit-ln! g "(define (echo [view : (& view (Slice i64))]) : i64")
  (emit-ln! g "  (let [n : i64 (array-length view)]")
  (emit-ln! g "    (if (> n 0) (array-ref view 0) 0)))")
  (emit-ln! g ""))

(define (emit-closure-helpers [g : (&mut g GenState)]) : unit
  (emit-ln! g "(defstruct Kernel (fn (-> i64 i64)) (bias i64))")
  (emit-ln! g "")
  (emit-ln! g "(define (read-acc [p : (& p AccPair)]) : i64")
  (emit-ln! g "  (bit-and (+ p.a p.b) 1048575))")
  (emit-ln! g "")
  (emit-ln! g "(define (apply2 [f : (-> i64 i64)] [a : i64] [b : i64]) : i64")
  (emit-ln! g "  (bit-and (+ (f a) (f b)) 1048575))")
  (emit-ln! g "")
  (emit-ln! g "(define (each-range [f : (-> i64)] [lo : i64] [hi : i64]) : i64")
  (emit-ln! g "  (let [i : i64 lo] [acc : i64 0]")
  (emit-ln! g "    (while (< i hi)")
  (emit-ln! g "      (set! acc (bit-and (+ acc (f)) 1048575))")
  (emit-ln! g "      (+= i 1))")
  (emit-ln! g "    acc))")
  (emit-ln! g ""))

(define (emit-cleanup-helpers [g : (&mut g GenState)]) : unit
  (emit-ln! g "(define cleanup-hits : i64 0)")
  (emit-ln! g "")
  (emit-ln! g "(define (drop-i64 [v : i64]) : unit")
  (emit-ln! g "  (set! cleanup-hits (+ cleanup-hits v))")
  (emit-ln! g "  unit)")
  (emit-ln! g "")
  (emit-ln!
    g
    "(defstruct Res (:cleanup auto-drop-res) (v i64 (:cleanup drop-i64)))")
  (emit-ln! g "")
  (emit-ln! g "(define (read-res [r : (& r Res)]) : i64 r.v)")
  (emit-ln! g ""))

;; Profile 0: Deep arithmetic, casts, if/cond, enums/match, recursive Box Tree, borrows.
(define (emit-profile-arith [g : (&mut g GenState)]) : unit
  (emit-common-types g)
  (let
    [e1 : String (gen-arith-expr g 3 "x" "y" "z")]
    [e2 : String (gen-arith-expr g 3 "y" "z" "x")]
    [e3 : String (gen-arith-expr g 2 "x" "y" "z")]
    [c1 : i64 (gen-range! g 1 40)]
    [c2 : i64 (gen-range! g 1 40)]
    [c3 : i64 (gen-range! g 1 40)]
    [steps : i64 (gen-range! g 6 18)]
    (emit-ln! g "(define (eval-core [x : i64] [y : i64] [z : i64]) : i64")
    (emit-ln! g "  (let")
    (emit! g "    [r1 : i64 ")
    (emit-ln! g (str_cat.str-cat e1 "]"))
    (emit! g "    [r2 : i64 ")
    (emit-ln! g (str_cat.str-cat e2 "]"))
    (emit! g "    [r3 : i64 ")
    (emit-ln! g (str_cat.str-cat e3 "]"))
    (emit-ln! g "    [narrow : i32 (cast (bit-and (+ r1 r2) 65535) : i32)]")
    (emit-ln! g "    [wide : u64 (cast (bit-and (+ r2 r3) 65535) : u64)]")
    (emit-ln! g "    [flt : f64 (+ (cast (bit-and r1 255) : f64) 1.5)]")
    (emit-ln!
      g
      "    (bit-and (+ (+ (cast narrow : i64) (cast wide : i64)) (cast flt : i64)) 1048575)))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [st : BoxedState (BoxedState (AccPair "
        (string.int->string c1)
        " "
        (string.int->string c2)
        ") (box "
        (string.int->string c3)
        ") 0)]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [tree : TreeNode (Fork (box (Fork (box (Leaf "
        (string.int->string c1)
        ")) (box (Leaf "
        (string.int->string c2)
        ")))) (box (Leaf "
        (string.int->string c3)
        ")))]"))
    (emit-ln! g "    [acc : i64 (tree-sum (& tree))]")
    (emit-ln! g "    [i : i64 0]")
    (emit-ln!
      g
      (str_cat.str-cat "    (while (< i " (string.int->string steps) ")"))
    (emit-ln! g "      (let [k : i64 (% (+ i st.pair.a) 4)]")
    (emit-ln! g "        [v : i64 (eval-core (+ acc i) st.pair.a st.pair.b)]")
    (emit-ln! g "        [op : OpKind")
    (emit-ln! g "          (cond")
    (emit-ln! g "            [(= k 0) (OpKind.Add v)]")
    (emit-ln! g "            [(= k 1) (OpKind.Mix v (+ i 3))]")
    (emit-ln! g "            [(= k 2) (OpKind.Invert)]")
    (emit-ln! g "            [else (OpKind.Skip)])]")
    (emit-ln!
      g
      "        (set! acc (bit-and (+ acc (apply-op op (&mut st) i)) 1048575))")
    (emit-ln!
      g
      "        (when (= (% i 3) 1) (set! acc (bit-and (+ acc (reborrow-probe (&mut st) 5)) 1048575))))")
    (emit-ln! g "      (+= i 1))")
    (emit-ln! g "    (let [detail : i64 (read-state (& st))]")
    (emit-ln! g "      (report-out acc detail)")
    (emit-ln! g "      (bit-and (+ acc detail) 63))))")))

;; Profile 1: Nested while/for with multi-latch continue and break, dyn-array, Box, structs.
(define (emit-profile-loops [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.iterator)")
  (emit-ln! g "")
  (emit-common-types g)
  (emit-dyn-array-helpers g)
  (let
    [outer-n : i64 (gen-range! g 6 16)]
    [inner-n : i64 (gen-range! g 5 14)]
    [skip-mod1 : i64 (gen-range! g 2 5)]
    [skip-mod2 : i64 (gen-range! g 3 7)]
    [break-cut : i64 (gen-range! g 4 12)]
    [init-len : i64 (gen-range! g 3 8)]
    [seed-a : i64 (gen-range! g 1 31)]
    [seed-b : i64 (gen-range! g 1 31)]
    [latch-style : i64 (gen-range! g 0 3)]
    (emit-ln!
      g
      "(define (multi-latch-while [xs : (&mut xs (__tl_dyn-array i64))] [st : (&mut st BoxedState)] [limit : i64]) : i64")
    (emit-ln! g "  (let [acc : i64 0] [idx : i64 0] [b : (Box i64) (box 7)]")
    (emit-ln! g "    (while (< idx limit)")
    (if (= latch-style 0)
      (begin
        ;; Counter-before-body multi-latch shape (like `for` lowering) with 2 continues + 1 break.
        (emit-ln! g "      (let [i : i64 idx]")
        (emit-ln! g "        (set! idx (+ idx 1))")
        (emit-ln! g "        (let [n : i64 (array-length xs)]")
        (emit-ln! g "          [slot : i64 (% i n)]")
        (emit-ln! g "          [cur : i64 (array-ref xs slot)]")
        (emit-ln!
          g
          (str_cat.str-cat
            "          (when (= (% (+ i cur) "
            (string.int->string skip-mod1)
            ") 0)"))
        (emit-ln!
          g
          "            (set! (array-ref xs slot) (bit-and (+ cur 3) 1048575))")
        (emit-ln! g "            (set! acc (bit-and (+ acc (+ i 1)) 1048575))")
        (emit-ln! g "            (continue))")
        (emit-ln!
          g
          (str_cat.str-cat
            "          (when (= (% (+ i st.pair.a) "
            (string.int->string skip-mod2)
            ") 1)"))
        (emit-ln!
          g
          "            (set! (deref b) (bit-and (+ (deref b) cur) 1048575))")
        (emit-ln!
          g
          "            (set! st.pair.a (bit-and (+ st.pair.a 5) 1048575))")
        (emit-ln! g "            (continue))")
        (emit-ln!
          g
          (str_cat.str-cat
            "          (when (and (> i "
            (string.int->string break-cut)
            ") (= (% cur 5) 0))"))
        (emit-ln!
          g
          "            (set! acc (bit-and (+ acc (deref b)) 1048575))")
        (emit-ln! g "            (break))")
        (emit-ln!
          g
          "          (set! (array-ref xs slot) (bit-and (+ cur (+ (deref b) i)) 1048575))")
        (emit-ln!
          g
          "          (set! acc (bit-and (+ acc (array-ref xs slot)) 1048575)))))"))
      (begin
        ;; Explicit-step before each continue + nested inner loop with continue/break.
        (emit-ln! g "      (let [n : i64 (array-length xs)]")
        (emit-ln! g "        [slot : i64 (% idx n)]")
        (emit-ln! g "        [cur : i64 (array-ref xs slot)]")
        (emit-ln!
          g
          (str_cat.str-cat
            "        (when (= (% idx "
            (string.int->string skip-mod1)
            ") 0)"))
        (emit-ln!
          g
          "          (set! (array-ref xs slot) (bit-and (+ cur 11) 1048575))")
        (emit-ln! g "          (+= idx 1)")
        (emit-ln! g "          (continue))")
        (emit-ln! g "        (let [j : i64 0]")
        (emit-ln!
          g
          (str_cat.str-cat
            "          (while (< j "
            (string.int->string inner-n)
            ")"))
        (emit-ln! g "            (+= j 1)")
        (emit-ln!
          g
          (str_cat.str-cat
            "            (when (= (% (+ idx j) "
            (string.int->string skip-mod2)
            ") 0) (continue))"))
        (emit-ln!
          g
          (str_cat.str-cat
            "            (when (> j "
            (string.int->string break-cut)
            ") (break))"))
        (emit-ln!
          g
          "            (set! acc (bit-and (+ acc (+ (array-ref xs slot) j)) 1048575))")
        (emit-ln!
          g
          "            (set! (deref b) (bit-and (+ (deref b) j) 1048575))))")
        (emit-ln!
          g
          "        (set! st.pair.b (bit-and (+ st.pair.b (deref b)) 1048575))")
        (emit-ln! g "        (when (and (> idx 4) (= (% acc 7) 0)) (break))")
        (emit-ln! g "        (+= idx 1)))")))
    (emit-ln! g "    (bit-and (+ acc (+ idx (deref b))) 1048575)))")
    (emit-ln! g "")
    (emit-ln!
      g
      "(define (nested-for-loops [xs : (&mut xs (__tl_dyn-array i64))] [outer : i64] [inner : i64]) : i64")
    (emit-ln! g "  (let [total : i64 0]")
    (emit-ln! g "    (for [i (iterator.range 0 outer)]")
    (emit-ln!
      g
      (str_cat.str-cat
        "      (when (= (% i "
        (string.int->string skip-mod1)
        ") 0) (continue))"))
    (emit-ln! g "      (for [j (iterator.range-inclusive 0 inner)]")
    (emit-ln!
      g
      (str_cat.str-cat
        "        (when (= (% (+ i j) "
        (string.int->string skip-mod2)
        ") 0) (continue))"))
    (emit-ln!
      g
      (str_cat.str-cat
        "        (when (> j "
        (string.int->string break-cut)
        ") (break))"))
    (emit-ln! g "        (let [n : i64 (array-length xs)]")
    (emit-ln! g "          [idx : i64 (% (+ i j) n)]")
    (emit-ln! g "          [old : i64 (array-ref xs idx)]")
    (emit-ln!
      g
      "          (set! (array-ref xs idx) (bit-and (+ old (+ i (* j 2))) 1048575))")
    (emit-ln!
      g
      "          (set! total (bit-and (+ total (array-ref xs idx)) 1048575))))")
    (emit-ln! g "      (when (and (> i 3) (= (% total 11) 0)) (break)))")
    (emit-ln! g "    (for [elem (& xs)]")
    (emit-ln! g "      (when (= (% (deref elem) 4) 0) (continue))")
    (emit-ln! g "      (set! total (bit-and (+ total (deref elem)) 1048575)))")
    (emit-ln! g "    total))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [xs : (__tl_dyn-array i64) (__tl_make-array i64 "
        (string.int->string init-len)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [st : BoxedState (BoxedState (AccPair "
        (string.int->string seed-a)
        " "
        (string.int->string seed-b)
        ") (box 19) 0)]"))
    (emit-ln! g "    (for [k (iterator.range 0 (array-length xs))]")
    (emit-ln!
      g
      (str_cat.str-cat
        "      (set! (array-ref xs k) (+ (* k 7) "
        (string.int->string seed-a)
        ")))"))
    (emit-ln! g "    (for [k (iterator.range 0 5)]")
    (emit-ln! g "      (push-and-mix (&mut xs) (+ (* k 5) 3) k))")
    (emit-ln!
      g
      (str_cat.str-cat
        "    (let [r1 : i64 (multi-latch-while (&mut xs) (&mut st) "
        (string.int->string outer-n)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "      [r2 : i64 (nested-for-loops (&mut xs) "
        (string.int->string outer-n)
        " "
        (string.int->string inner-n)
        ")]"))
    (emit-ln!
      g
      "      [r3 : i64 (sum-slice (slice-view xs 0 (array-length xs)))]")
    (emit-ln! g "      [out : i64 (bit-and (+ (+ r1 r2) r3) 1048575)]")
    (emit-ln!
      g
      "      [aux : i64 (bit-and (+ (read-state (& st)) (array-length xs)) 1048575)]")
    (emit-ln! g "      (report-out out aux)")
    (emit-ln! g "      (bit-and (+ out aux) 63))))")))

;; Profile 2: Structs, Box, __tl_dyn-array growth, slice-view/slice-mut-view, &/&mut borrows.
(define (emit-profile-borrow [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.iterator)")
  (emit-ln! g "")
  (emit-common-types g)
  (emit-dyn-array-helpers g)
  (let
    [push-n : i64 (gen-range! g 4 14)]
    [bias : i64 (gen-range! g 1 37)]
    [mul : i64 (gen-range! g 2 9)]
    (emit-ln!
      g
      "(defstruct Bucket (tag i64) (items (__tl_dyn-array i64)) (meta (Box AccPair)))")
    (emit-ln! g "")
    (emit-ln!
      g
      "(define (mutate-slice [view : (&mut view (Slice i64))] [bias : i64]) : i64")
    (emit-ln! g "  (let [n : i64 (array-length view)] [acc : i64 0]")
    (emit-ln! g "    (for [i (iterator.range 0 n)]")
    (emit-ln!
      g
      "      (let [v : i64 (bit-and (+ (array-ref view i) (+ (* i 3) bias)) 1048575)]")
    (emit-ln! g "        (set! (array-ref view i) v)")
    (emit-ln!
      g
      "        (when (= (% i 2) 0) (set! acc (bit-and (+ acc v) 1048575)))))")
    (emit-ln! g "    acc))")
    (emit-ln! g "")
    (emit-ln!
      g
      "(define (bucket-step [b : (&mut b Bucket)] [step : i64]) : i64")
    (emit-ln!
      g
      (str_cat.str-cat
        "  (let [v : i64 (bit-and (+ (* step "
        (string.int->string mul)
        ") "
        (string.int->string bias)
        ") 1048575)]"))
    (emit-ln! g "    (__tl_array-push! b.items v)")
    (emit-ln!
      g
      "    (set! (deref b.meta).a (bit-and (+ (deref b.meta).a v) 1048575))")
    (emit-ln!
      g
      "    (set! (deref b.meta).b (bit-and (+ (deref b.meta).b (array-length b.items)) 1048575))")
    (emit-ln! g "    (let [n : i64 (array-length b.items)]")
    (emit-ln! g "      (if (>= n 2)")
    (emit-ln!
      g
      "        (mutate-slice (slice-mut-view b.items 1 (- n 1)) step)")
    (emit-ln! g "        v))))")
    (emit-ln! g "")
    (emit-ln! g "(define (bucket-checksum [b : (& b Bucket)]) : i64")
    (emit-ln! g "  (let [n : i64 (array-length b.items)]")
    (emit-ln! g "    [s : i64 (sum-slice (slice-view b.items 0 n))]")
    (emit-ln!
      g
      "    (bit-and (+ (+ s b.tag) (+ (deref b.meta).a (deref b.meta).b)) 1048575)))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [b : Bucket (Bucket "
        (string.int->string bias)
        " (__tl_make-array i64 2) (box (AccPair 3 5)))]"))
    (emit-ln! g "    [st : BoxedState (BoxedState (AccPair 11 13) (box 17) 0)]")
    (emit-ln! g "    [acc : i64 0]")
    (emit-ln! g "    (set! (array-ref b.items 0) 9)")
    (emit-ln! g "    (set! (array-ref b.items 1) 14)")
    (emit-ln!
      g
      (str_cat.str-cat
        "    (for [i (iterator.range 0 "
        (string.int->string push-n)
        ")]"))
    (emit-ln! g "      (when (= (% i 5) 4) (continue))")
    (emit-ln!
      g
      "      (set! acc (bit-and (+ acc (bucket-step (&mut b) i)) 1048575))")
    (emit-ln!
      g
      "      (set! acc (bit-and (+ acc (apply-op (if (= (% i 2) 0) (OpKind.Add i) (OpKind.Mix i acc)) (&mut st) 1)) 1048575)))")
    (emit-ln! g "    (let [chk : i64 (bucket-checksum (& b))]")
    (emit-ln!
      g
      "      [aux : i64 (bit-and (+ (reborrow-probe (&mut st) 7) (array-length b.items)) 1048575)]")
    (emit-ln! g "      (report-out (bit-and (+ acc chk) 1048575) aux)")
    (emit-ln! g "      (bit-and (+ (+ acc chk) aux) 63))))")))

;; Profile 3: Scoped with-arena / with-scratch with tl_arena_poison_enable at main entry,
;; first-class arenas (arena.make / in-arena / with-escape / destroy-safe!), and
;; profile.alloc-live balance folded into the reported result.
(define (emit-profile-arena [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.arena)")
  (emit-ln! g "(import stdlib.iterator)")
  (emit-ln! g "(import stdlib.profile)")
  (emit-ln! g "(import stdlib.string)")
  (emit-common-types g)
  (emit-ln! g "(extern (tl_arena_poison_enable) : unit)")
  (emit-ln! g "")
  (emit-dyn-array-helpers g)
  (let
    [rounds : i64 (gen-range! g 4 12)]
    [inner-k : i64 (gen-range! g 3 9)]
    [base-a : i64 (gen-range! g 2 29)]
    [base-b : i64 (gen-range! g 3 31)]
    (emit-ln!
      g
      "(defstruct ArenaRecord (label String) (score i64) (boxed (Box i64)))")
    (emit-ln! g "")
    (emit-ln! g "(define (live-balanced [iter : i64] [k : i64]) : i64")
    (emit-ln! g "  (let")
    (emit-ln! g "    [before : i64 (profile.alloc-live)]")
    (emit-ln! g "    [v : i64")
    (emit-ln! g "      (with-arena ra")
    (emit-ln! g "        (let")
    (emit-ln!
      g
      "          [s : String (string.append \"a\" (string.int->string (+ iter k)))]")
    (emit-ln! g "          [n : i64 (string.string-length (& s))]")
    (emit-ln! g "          (with-arena rb")
    (emit-ln! g "            (let")
    (emit-ln!
      g
      "              [t : String (string.append s (string.int->string n))]")
    (emit-ln! g "              (with-arena rc")
    (emit-ln! g "                (let [u : String (string.append t \"z\")]")
    (emit-ln! g "                  (string.string-length (& u))))))))]")
    (emit-ln! g "    [after : i64 (profile.alloc-live)]")
    (emit-ln! g "    (bit-and (+ v (- after before)) 1048575)))")
    (emit-ln! g "")
    (emit-ln! g "(define (first-class-arena [n : i64] [base : i64]) : i64")
    (emit-ln! g "  (let")
    (emit-ln! g "    [owner : arena.Arena (arena.make)]")
    (emit-ln! g "    [label : String")
    (emit-ln!
      g
      "      (in-arena owner (string.append \"own-\" (string.int->string (+ n base))))]")
    (emit-ln! g "    [len : i64 (string.string-length (& label))]")
    (emit-ln! g "    (let")
    (emit-ln! g "      [kept : String")
    (emit-ln!
      g
      "        (with-escape owner (string.append \"keep-\" (string.int->string len)))]")
    (emit-ln! g "      [klen : i64 (string.string-length (& kept))]")
    (emit-ln! g "      (arena.destroy-safe! owner)")
    (emit-ln! g "      (bit-and (+ len klen) 1048575))))")
    (emit-ln! g "")
    (emit-ln! g "(define (scratch-round [iter : i64] [seed-v : i64]) : i64")
    (emit-ln! g "  (with-scratch")
    (emit-ln! g "    (let")
    (emit-ln! g "      [xs : (__tl_dyn-array i64) (__tl_make-array i64 2)]")
    (emit-ln! g "      [b : (Box AccPair) (box (AccPair iter seed-v))]")
    (emit-ln! g "      [acc : i64 0]")
    (emit-ln! g "      (set! (array-ref xs 0) (+ iter 1))")
    (emit-ln! g "      (set! (array-ref xs 1) (+ seed-v 3))")
    (emit-ln!
      g
      (str_cat.str-cat
        "      (for [j (iterator.range 0 "
        (string.int->string inner-k)
        ")]"))
    (emit-ln! g "        (when (= (% (+ iter j) 3) 0) (continue))")
    (emit-ln!
      g
      "        (set! acc (bit-and (+ acc (push-and-mix (&mut xs) (+ j seed-v) j)) 1048575))")
    (emit-ln!
      g
      "        (set! (deref b).a (bit-and (+ (deref b).a j) 1048575)))")
    (emit-ln!
      g
      "      (let [tag : String (string.append \"r-\" (string.int->string acc))]")
    (emit-ln!
      g
      "        (bit-and (+ (+ acc (string.string-length (& tag))) (+ (deref b).a (array-length xs))) 1048575)))))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (tl_arena_poison_enable)")
    (emit-ln! g "  (let [grand : i64 0] [surviving : i64 0]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [fclass : i64 (first-class-arena "
        (string.int->string base-a)
        " "
        (string.int->string base-b)
        ")]"))
    (emit-hook! g)
    (emit-ln! g "    (with-arena outer")
    (emit-ln! g "      (let")
    (emit-ln!
      g
      "        [kept-str : String (with-scratch (string.append \"keep-\" (string.int->string (+ 10 32))))]")
    (emit-ln!
      g
      (str_cat.str-cat
        "        [kept-box : (Box i64) (with-scratch (box "
        (string.int->string base-a)
        "))]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "        [rec : ArenaRecord (ArenaRecord (string.copy kept-str) "
        (string.int->string base-b)
        " (box (+ "
        (string.int->string base-a)
        " "
        (string.int->string base-b)
        ")))]"))
    (emit-ln!
      g
      "        [outer-arr : (__tl_dyn-array i64) (__tl_make-array i64 2)]")
    (emit-ln! g "        [probe : i64")
    (emit-ln! g "          ((lambda ([p : (& p ArenaRecord)]) : i64")
    (emit-ln! g "             (bit-and (+ p.score (deref p.boxed)) 1048575))")
    (emit-ln! g "           (& rec))]")
    (emit-ln! g "        (set! (array-ref outer-arr 0) (deref kept-box))")
    (emit-ln! g "        (set! (array-ref outer-arr 1) rec.score)")
    (emit-ln!
      g
      (str_cat.str-cat
        "        (for [i (iterator.range 0 "
        (string.int->string rounds)
        ")]"))
    (emit-ln! g "          (let [step : i64 (scratch-round i (+ grand i))]")
    (emit-ln! g "            (with-arena inner")
    (emit-ln! g "              (let [tmp : (Box i64) (box (+ step i))]")
    (emit-ln!
      g
      "                (set! grand (bit-and (+ grand (deref tmp)) 1048575))))")
    (emit-ln! g "            (__tl_array-push! outer-arr step)")
    (emit-ln! g "            (when (= (% i 4) 3) (continue))")
    (emit-ln!
      g
      (str_cat.str-cat
        "            (set! grand (bit-and (+ grand (live-balanced i "
        (string.int->string inner-k)
        ")) 1048575))"))
    (emit-ln!
      g
      "            (set! (deref rec.boxed) (bit-and (+ (deref rec.boxed) step) 1048575))))")
    (emit-ln! g "        (let [olen : i64 (array-length (& outer-arr))]")
    (emit-ln! g "          (set! surviving")
    (emit-ln!
      g
      "            (bit-and (+ (+ (+ (string.string-length (& rec.label)) (deref kept-box)) (+ (deref rec.boxed) (sum-slice (slice-view outer-arr 0 olen)))) (+ (+ fclass probe) grand)) 1048575)))))")
    (emit-ln! g "    (report-out grand surviving)")
    (emit-ln! g "    (bit-and (+ grand surviving) 63)))")))

;; Profile 4: SPMD kernels comparing --backend-mode scalar vs --backend-mode avx2.
(define (emit-profile-spmd [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.iterator)")
  (emit-ln! g "")
  (emit-report-helper g)
  (let
    [sizes : (Array i64 12) (array 0 1 3 4 7 8 9 15 16 17 23 33)]
    [n1 : i64 (array-ref sizes (gen-range! g 1 12))]
    [n2 : i64 (array-ref sizes (gen-range! g 0 12))]
    [c-mul : i64 (gen-range! g 2 9)]
    [c-add : i64 (gen-range! g 1 19)]
    [cut : i64 (gen-range! g 4 24)]
    [variant : i64 (gen-range! g 0 3)]
    (emit-ln! g "(define (spmd-i64-kernel")
    (emit-ln! g "  [a : (& a (__tl_dyn-array i64))]")
    (emit-ln! g "  [b : (& b (__tl_dyn-array i64))]")
    (emit-ln! g "  [ix : (& ix (__tl_dyn-array i64))]")
    (emit-ln! g "  [out : (&mut out (__tl_dyn-array i64))]")
    (emit-ln! g "  [n : i64]) : unit")
    (cond
      [(= variant 0)
        (emit-ln! g "  (foreach ([i : i64 0 n])")
        (emit-ln!
          g
          (str_cat.str-cat
            "    (let [av : i64 (array-ref a i)] [bv : i64 (array-ref b i)]"
            "\n      (if (< av "
            (string.int->string cut)
            ")"
            "\n        (set! (array-ref out i) (+ (* av "
            (string.int->string c-mul)
            ") bv))"
            "\n        (set! (array-ref out i) (- (+ av bv) "
            (string.int->string c-add)
            "))))))"))]
      [(= variant 1)
        (emit-ln! g "  (foreach ([i : i64 0 n])")
        (emit-ln!
          g
          (str_cat.str-cat
            "    (set! (array-ref out i) (+ (* (array-ref a i) "
            (string.int->string c-mul)
            ") (+ (array-ref b i) "
            (string.int->string c-add)
            ")))))"))]
      [else
        (emit-ln!
          g
          "  (let [gathered : (__tl_dyn-array i64) (__tl_make-array i64 36)]")
        (emit-ln! g "    (foreach ([i : i64 0 n])")
        (emit-ln!
          g
          "      (set! (array-ref gathered i) (array-ref b (array-ref ix i))))")
        (emit-ln! g "    (foreach ([i : i64 0 n])")
        (emit-ln!
          g
          (str_cat.str-cat
            "      (set! (array-ref out i) (bit-xor (+ (array-ref a i) (array-ref gathered i)) "
            (string.int->string c-add)
            ")))))"))])
    (emit-ln! g "")
    (emit-ln! g "(define (spmd-i32-and-bool")
    (emit-ln! g "  [src : (& src (__tl_dyn-array i32))]")
    (emit-ln! g "  [dst : (&mut dst (__tl_dyn-array i32))]")
    (emit-ln! g "  [flags : (&mut flags (__tl_dyn-array bool))]")
    (emit-ln! g "  [n : i64]) : unit")
    (emit-ln! g "  (foreach ([i : i64 0 n])")
    (emit-ln! g "    (set! (array-ref dst i) (+ (* (array-ref src i) 3) 5)))")
    (emit-ln! g "  (foreach ([i : i64 0 n])")
    (emit-ln! g "    (set! (array-ref flags i) (< (array-ref src i) 10))))")
    (emit-ln! g "")
    (emit-ln! g "(define (spmd-f64-kernel")
    (emit-ln! g "  [a : (& a (Array f64 36))]")
    (emit-ln! g "  [b : (& b (Array f64 36))]")
    (emit-ln! g "  [out : (&mut out (Array f64 36))]")
    (emit-ln! g "  [n : i64]) : unit")
    (emit-ln! g "  (foreach ([i : i64 0 n])")
    (emit-ln! g "    (let [x : f64 (array-ref a i)] [y : f64 (array-ref b i)]")
    (emit-ln! g "      (if (< x y)")
    (emit-ln! g "        (set! (array-ref out i) (+ (* x 2.0) y))")
    (emit-ln! g "        (set! (array-ref out i) (- x (* y 0.5)))))))")
    (emit-ln! g "")
    (emit-ln!
      g
      "(define (spmd-sum-reduce [xs : (& xs (__tl_dyn-array i64))] [n : i64]) : i64")
    (emit-ln!
      g
      (str_cat.str-cat
        "  (spmd-reduce sum ([i : i64 0 n]) 0 (+ (array-ref xs i) "
        (string.int->string c-add)
        ")))"))
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln! g (str_cat.str-cat "    [n1 : i64 " (string.int->string n1) "]"))
    (emit-ln! g (str_cat.str-cat "    [n2 : i64 " (string.int->string n2) "]"))
    (emit-ln! g "    [a : (__tl_dyn-array i64) (__tl_make-array i64 36)]")
    (emit-ln! g "    [b : (__tl_dyn-array i64) (__tl_make-array i64 36)]")
    (emit-ln! g "    [ix : (__tl_dyn-array i64) (__tl_make-array i64 36)]")
    (emit-ln! g "    [out : (__tl_dyn-array i64) (__tl_make-array i64 36)]")
    (emit-ln! g "    [s32 : (__tl_dyn-array i32) (__tl_make-array i32 36)]")
    (emit-ln! g "    [d32 : (__tl_dyn-array i32) (__tl_make-array i32 36)]")
    (emit-ln! g "    [flags : (__tl_dyn-array bool) (__tl_make-array bool 36)]")
    (emit-ln! g "    [fa : (Array f64 36) (make-array f64 36)]")
    (emit-ln! g "    [fb : (Array f64 36) (make-array f64 36)]")
    (emit-ln! g "    [fout : (Array f64 36) (make-array f64 36)]")
    (emit-ln! g "    [acc : i64 0]")
    (emit-ln! g "    (for [i (iterator.range 0 36)]")
    (emit-ln!
      g
      (str_cat.str-cat
        "      (set! (array-ref a i) (+ (* i 3) "
        (string.int->string c-add)
        "))"))
    (emit-ln!
      g
      (str_cat.str-cat
        "      (set! (array-ref b i) (+ (* i 5) "
        (string.int->string c-mul)
        "))"))
    (emit-ln! g "      (set! (array-ref ix i) (% (+ (* i 7) 3) 36))")
    (emit-ln! g "      (set! (array-ref s32 i) (cast (- (* i 2) 10) : i32))")
    (emit-ln! g "      (set! (array-ref fa i) (* (cast i : f64) 1.5))")
    (emit-ln! g "      (set! (array-ref fb i) (* (cast (+ i 2) : f64) 0.5)))")
    (emit-ln! g "    (spmd-i64-kernel (& a) (& b) (& ix) (&mut out) n1)")
    (emit-ln! g "    (spmd-i32-and-bool (& s32) (&mut d32) (&mut flags) n2)")
    (emit-ln! g "    (spmd-f64-kernel (& fa) (& fb) (&mut fout) n1)")
    (emit-ln! g "    (for [i (iterator.range 0 n1)]")
    (emit-ln!
      g
      "      (set! acc (bit-and (+ (* acc 3) (+ (array-ref out i) (cast (* (array-ref fout i) 4.0) : i64))) 1048575)))")
    (emit-ln!
      g
      "    (let [aux : i64 (bit-and (spmd-sum-reduce (& out) n1) 1048575)]")
    (emit-ln! g "      (for [i (iterator.range 0 n2)]")
    (emit-ln!
      g
      "        (set! aux (bit-and (+ aux (+ (cast (array-ref d32 i) : i64) (if (array-ref flags i) 7 1))) 1048575)))")
    (emit-ln! g "      (report-out acc aux)")
    (emit-ln! g "      (bit-and (+ acc aux) 63))))")))

;; Profile 5: Kitchen-sink combining arena poison, multi-latch loops, Box, dyn-array, borrows, match, and SPMD.
(define (emit-profile-mixed [g : (&mut g GenState)] [with-spmd : bool]) : unit
  (emit-ln! g "(import stdlib.iterator)")
  (emit-ln! g "(import stdlib.string)")
  (emit-common-types g)
  (emit-ln! g "(extern (tl_arena_poison_enable) : unit)")
  (emit-ln! g "")
  (emit-dyn-array-helpers g)
  (let
    [n : i64 (gen-range! g 5 18)]
    [mod-skip : i64 (gen-range! g 2 5)]
    [cut : i64 (gen-range! g 4 14)]
    [bias : i64 (gen-range! g 1 23)]
    (when
      with-spmd
      (emit-ln!
        g
        "(define (mix-spmd [src : (& src (__tl_dyn-array i64))] [dst : (&mut dst (__tl_dyn-array i64))] [n : i64]) : i64")
      (emit-ln! g "  (foreach ([i : i64 0 n])")
      (emit-ln!
        g
        (str_cat.str-cat
          "    (let [v : i64 (array-ref src i)] (set! (array-ref dst i) (if (< v "
          (string.int->string cut)
          ") (+ (* v 2) 3) (- v 1)))))"))
      (emit-ln! g "  (spmd-reduce sum ([i : i64 0 n]) 0 (array-ref dst i)))")
      (emit-ln! g ""))
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (tl_arena_poison_enable)")
    (emit-ln! g "  (let [acc : i64 0] [aux : i64 0]")
    (emit-ln! g "    (with-arena work")
    (emit-ln! g "      (let")
    (emit-ln!
      g
      (str_cat.str-cat
        "        [st : BoxedState (BoxedState (AccPair "
        (string.int->string bias)
        " 9) (box 13) 0)]"))
    (emit-ln! g "        [xs : (__tl_dyn-array i64) (__tl_make-array i64 3)]")
    (emit-ln! g "        [ys : (__tl_dyn-array i64) (__tl_make-array i64 18)]")
    (emit-ln! g "        [idx : i64 0]")
    (emit-ln! g "        (set! (array-ref xs 0) 4)")
    (emit-ln! g "        (set! (array-ref xs 1) 7)")
    (emit-ln! g "        (set! (array-ref xs 2) 11)")
    (emit-ln!
      g
      (str_cat.str-cat "        (while (< idx " (string.int->string n) ")"))
    (emit-ln! g "          (let [i : i64 idx]")
    (emit-ln! g "            (set! idx (+ idx 1))")
    (emit-ln!
      g
      "            (let [s : i64 (with-scratch (let [t : String (string.append \"k\" (string.int->string i))] (+ (string.string-length (& t)) i)))]")
    (emit-ln!
      g
      "              (__tl_array-push! xs (bit-and (+ s st.pair.a) 1048575))")
    (emit-ln!
      g
      (str_cat.str-cat
        "              (when (= (% i "
        (string.int->string mod-skip)
        ") 0)"))
    (emit-ln!
      g
      "                (set! st.pair.a (bit-and (+ st.pair.a s) 1048575))")
    (emit-ln!
      g
      "                (set! acc (bit-and (+ acc (+ st.pair.a i)) 1048575))")
    (emit-ln! g "                (continue))")
    (emit-ln! g "              (when (and (> i 9) (= (% acc 7) 0)) (break))")
    (emit-ln!
      g
      "              (set! (deref st.cell) (bit-and (+ (deref st.cell) (bit-xor s i)) 1048575))")
    (emit-ln!
      g
      "              (set! acc (bit-and (+ acc (deref st.cell)) 1048575)))))")
    (emit-ln! g "        (let [xlen : i64 (array-length (& xs))]")
    (emit-ln! g "          (for [k (iterator.range 0 xlen)]")
    (emit-ln! g "            (when (= (% k 4) 0) (continue))")
    (emit-ln!
      g
      "            (set! aux (bit-and (+ aux (array-ref xs k)) 1048575)))")
    (when
      with-spmd
      (emit-ln! g "          (let [spmd-n : i64 (if (< xlen 18) xlen 18)]")
      (emit-ln!
        g
        "            (set! aux (bit-and (+ aux (mix-spmd (& xs) (&mut ys) spmd-n)) 1048575)))"))
    (emit-ln!
      g
      "          (set! aux (bit-and (+ aux (+ st.pair.a (+ st.pair.b (deref st.cell)))) 1048575)))))")
    (emit-ln! g "    (report-out acc aux)")
    (emit-ln! g "    (bit-and (+ acc aux) 63)))")))

;; Profile 6: Closures: scalar, reference and &mut captures, immediate
;; invocation, struct-field function values, and higher-order calls.
(define (emit-profile-closures [g : (&mut g GenState)]) : unit
  (emit-common-types g)
  (emit-closure-helpers g)
  (let
    [base : i64 (gen-range! g 3 31)]
    [scale : i64 (gen-range! g 2 9)]
    [kadd : i64 (gen-range! g 1 23)]
    [kbias : i64 (gen-range! g 2 29)]
    [a1 : i64 (gen-range! g 1 19)]
    [a2 : i64 (gen-range! g 2 23)]
    [span : i64 (gen-range! g 2 7)]
    [arg : i64 (gen-range! g 1 17)]
    [delta : i64 (gen-range! g 1 11)]
    (emit-ln!
      g
      "(define (mut-capture-probe [p : (&mut p AccPair)] [d : i64]) : i64")
    (emit-ln! g "  (let [bump")
    (emit-ln! g "    (lambda () : i64")
    (emit-ln! g "      (begin")
    (emit-ln! g "        (set! p.a (bit-and (+ p.a d) 1048575))")
    (emit-ln! g "        p.a))]")
    (emit-ln! g "    (bump)))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln!
      g
      (str_cat.str-cat "    [base : i64 " (string.int->string base) "]"))
    (emit-hook! g)
    (emit-ln!
      g
      (str_cat.str-cat
        "    [acc : AccPair (AccPair "
        (string.int->string a1)
        " "
        (string.int->string a2)
        ")]"))
    (emit-ln! g "    [racc : (& acc AccPair) (& acc)]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [k : Kernel (Kernel (lambda ([v : i64]) : i64 (bit-and (+ v "
        (string.int->string kadd)
        ") 1048575)) "
        (string.int->string kbias)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [scaled : (-> i64) (lambda () : i64 (bit-and (* (+ base "
        (string.int->string scale)
        ") 3) 1048575))]"))
    (emit-ln!
      g
      "    [adder : (-> i64 i64) (lambda ([x : i64]) : i64 (bit-and (+ x base) 1048575))]")
    (emit-ln! g "    [peek (lambda () : i64 (read-acc racc))]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [imm : i64 ((lambda ([x : i64]) : i64 (bit-and (* x "
        (string.int->string scale)
        ") 1048575)) base)]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [s1 : i64 (apply2 adder (scaled) (each-range scaled 0 "
        (string.int->string span)
        "))]"))
    (emit-ln! g "    [kfn : (-> i64 i64) k.fn]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [s2 : i64 (bit-and (+ (peek) (kfn "
        (string.int->string arg)
        ")) 1048575)]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [s3 : i64 (mut-capture-probe (&mut acc) "
        (string.int->string delta)
        ")]"))
    (emit-ln!
      g
      "    [out : i64 (bit-and (+ (+ s1 s2) (+ (+ s3 imm) (+ base k.bias))) 1048575)]")
    (emit-ln!
      g
      "    (report-out out (bit-and (+ (read-acc (& acc)) base) 1048575))")
    (emit-ln! g "    (bit-and (+ out imm) 63)))")))

;; Profile 7: Nested slice views, mutable view reborrows, explicit (& view)
;; weakening, and for-loop mutable then shared iteration.
(define (emit-profile-views [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.iterator)")
  (emit-report-helper g)
  (emit-dyn-array-helpers g)
  (let
    [mul : i64 (gen-range! g 2 9)]
    [delta : i64 (gen-range! g 1 17)]
    [rx : i64 (gen-range! g 1 23)]
    [ry : i64 (gen-range! g 2 29)]
    [px : i64 (gen-range! g 3 37)]
    [py : i64 (gen-range! g 1 41)]
    [v0 : i64 (gen-range! g 1 43)]
    [v1 : i64 (gen-range! g 2 43)]
    [v2 : i64 (gen-range! g 3 43)]
    [v3 : i64 (gen-range! g 4 43)]
    [v4 : i64 (gen-range! g 5 43)]
    [v5 : i64 (gen-range! g 6 43)]
    (emit-ln! g "(defstruct ViewPair (x i64) (y i64))")
    (emit-ln! g "")
    (emit-ln! g "(define (read-pair [p : (& p ViewPair)]) : i64")
    (emit-ln! g "  (bit-and (+ p.x p.y) 1048575))")
    (emit-ln! g "")
    (emit-ln! g "(define (bump-pair [p : (&mut p ViewPair)] [d : i64]) : i64")
    (emit-ln! g "  (set! p.x (bit-and (+ p.x d) 1048575))")
    (emit-ln! g "  (bit-and (+ p.x p.y) 1048575))")
    (emit-ln! g "")
    (emit-ln! g "(define (dyn-round [x : i64] [y : i64]) : i64")
    (emit-ln! g "  (let [dv : (__tl_dyn-array i64) (__tl_make-array i64 4)]")
    (emit-ln! g "    (set! (array-ref dv 0) x)")
    (emit-ln! g "    (set! (array-ref dv 1) y)")
    (emit-ln! g "    (for [item (&mut dv)]")
    (emit-ln!
      g
      (str_cat.str-cat
        "      (set! (deref item) (bit-and (* (deref item) "
        (string.int->string mul)
        ") 1048575)))"))
    (emit-ln! g "    (let [acc : i64 0]")
    (emit-ln! g "      (for [item (& dv)]")
    (emit-ln! g "        (set! acc (bit-and (+ acc (deref item)) 1048575)))")
    (emit-ln! g "      (+ acc (echo (slice-view dv 0 (array-length dv)))))))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [xs : (Array i64 6) (array "
        (string.int->string v0)
        " "
        (string.int->string v1)
        " "
        (string.int->string v2)
        " "
        (string.int->string v3)
        " "
        (string.int->string v4)
        " "
        (string.int->string v5)
        ")]"))
    (emit-ln!
      g
      "    [a : i64 (sum-slice (slice-view (slice-view xs 1 5) 1 3))]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [b : i64 (bump-slice (slice-mut-view (slice-mut-view xs 1 5) 0 3) "
        (string.int->string delta)
        ")]"))
    (emit-ln! g "    [c : i64")
    (emit-ln!
      g
      "      (let [mv : (&mut xs (Slice i64)) (slice-mut-view xs 2 3)]")
    (emit-ln!
      g
      "        (bit-and (+ (sum-slice (& mv)) (echo (& mv))) 1048575))]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [d : i64 (dyn-round "
        (string.int->string rx)
        " "
        (string.int->string ry)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [p : ViewPair (ViewPair "
        (string.int->string px)
        " "
        (string.int->string py)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [e : i64 (bit-and (+ (read-pair (& p)) (bump-pair (&mut p) "
        (string.int->string delta)
        ")) 1048575)]"))
    (emit-ln! g "    [out : i64 (bit-and (+ (+ a b) (+ (+ c d) e)) 1048575)]")
    (emit-ln!
      g
      "    (report-out out (bit-and (+ (array-ref xs 1) (array-ref xs 2)) 1048575))")
    (emit-ln! g "    (bit-and (+ out d) 63)))")))

;; Profile 8: Implicit cleanups: with scopes across early-return, match arms,
;; loops with continue/break and nesting, plus an explicit let discharge. The
;; reported aux is the exact cleanup-hits count.
(define (emit-profile-cleanup [g : (&mut g GenState)]) : unit
  (emit-report-helper g)
  (emit-cleanup-helpers g)
  (let
    [flag : bool (= (% (gen-range! g 0 2) 2) 0)]
    [a1 : i64 (gen-range! g 1 9)]
    [b1 : i64 (gen-range! g 1 11)]
    [a2 : i64 (gen-range! g 2 13)]
    [b2 : i64 (gen-range! g 1 7)]
    [km : i64 (gen-range! g 0 9)]
    [a3 : i64 (gen-range! g 1 17)]
    [b3 : i64 (gen-range! g 2 15)]
    [a4 : i64 (gen-range! g 1 19)]
    [ln : i64 (gen-range! g 3 9)]
    [stop : i64 (gen-range! g 2 8)]
    [a5 : i64 (gen-range! g 1 23)]
    [b5 : i64 (gen-range! g 2 21)]
    [a6 : i64 (gen-range! g 1 27)]
    [b6 : i64 (gen-range! g 3 25)]
    [match-extra : i64
      (if (= (% km 3) 1)
        b3
        0)]
    [want : i64
      (+
        (+ (+ a1 b1) (+ a2 b2))
        (+ (+ (+ a3 match-extra) a4) (+ (+ a5 b5) (+ a6 b6))))]
    (emit-ln!
      g
      "(define (cleanup-early [flag : bool] [a : i64] [b : i64]) : i64")
    (emit-ln! g "  (with ([r (Res a) auto-drop-res] [s (Res b) auto-drop-res])")
    (emit-ln! g "    (if flag")
    (emit-ln! g "      (return (bit-and (+ (read-res (& r)) 1) 1048575))")
    (emit-ln! g "      unit)")
    (emit-ln! g "    (bit-and (+ (read-res (& r)) (read-res (& s))) 1048575)))")
    (emit-ln! g "")
    (emit-ln! g "(define (cleanup-match [k : i64] [a : i64] [b : i64]) : i64")
    (emit-ln! g "  (with ([r (Res a) auto-drop-res])")
    (emit-ln! g "    (match (% k 3)")
    (emit-ln! g "      [0 (bit-and (* (read-res (& r)) 2) 1048575)]")
    (emit-ln! g "      [1")
    (emit-ln! g "        (with ([s (Res b) auto-drop-res])")
    (emit-ln!
      g
      "          (bit-and (+ (read-res (& r)) (read-res (& s))) 1048575))]")
    (emit-ln! g "      [_ (bit-and (+ (read-res (& r)) 5) 1048575)])))")
    (emit-ln! g "")
    (emit-ln! g "(define (cleanup-loop [n : i64] [a : i64] [stop : i64]) : i64")
    (emit-ln! g "  (with ([r (Res a) auto-drop-res])")
    (emit-ln! g "    (let [acc : i64 0] [i : i64 0]")
    (emit-ln! g "      (while (< i n)")
    (emit-ln! g "        (+= i 1)")
    (emit-ln! g "        (when (= (% i 3) 0) (continue))")
    (emit-ln! g "        (when (>= i stop) (break))")
    (emit-ln!
      g
      "        (set! acc (bit-and (+ acc (read-res (& r))) 1048575)))")
    (emit-ln! g "      acc)))")
    (emit-ln! g "")
    (emit-ln! g "(define (cleanup-nested [a : i64] [b : i64]) : i64")
    (emit-ln! g "  (with ([o (Res a) auto-drop-res])")
    (emit-ln! g "    (with ([i (Res b) auto-drop-res])")
    (emit-ln!
      g
      "      (bit-and (+ (read-res (& o)) (read-res (& i))) 1048575))))")
    (emit-ln! g "")
    (emit-ln! g "(define (cleanup-discharge [a : i64] [b : i64]) : i64")
    (emit-ln! g "  (let [r : Res (Res a)]")
    (emit-ln! g "    (let [v : i64 (read-res (& r))]")
    (emit-ln! g "      (auto-drop-res r)")
    (emit-ln! g "      (with ([s (Res b) auto-drop-res])")
    (emit-ln! g "        (bit-and (+ v (read-res (& s))) 1048575)))))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [e1 : i64 (cleanup-early "
        (if flag
          "true"
          "false")
        " "
        (string.int->string a1)
        " "
        (string.int->string b1)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [e2 : i64 (cleanup-early "
        (if flag
          "false"
          "true")
        " "
        (string.int->string a2)
        " "
        (string.int->string b2)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [m : i64 (cleanup-match "
        (string.int->string km)
        " "
        (string.int->string a3)
        " "
        (string.int->string b3)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [l : i64 (cleanup-loop "
        (string.int->string ln)
        " "
        (string.int->string a4)
        " "
        (string.int->string stop)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [nn : i64 (cleanup-nested "
        (string.int->string a5)
        " "
        (string.int->string b5)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [dd : i64 (cleanup-discharge "
        (string.int->string a6)
        " "
        (string.int->string b6)
        ")]"))
    (emit-ln! g "    [hits : i64 cleanup-hits]")
    (emit-ln!
      g
      (str_cat.str-cat "    [want : i64 " (string.int->string want) "]"))
    (emit-ln! g "    [drift : i64 (if (= hits want) 0 1)]")
    (emit-ln!
      g
      "    (report-out (bit-and (+ (+ e1 e2) (+ (+ m l) (+ nn dd))) 1048575) (+ hits (* drift 1000)))")
    (emit-ln! g "    (bit-and drift 63)))")))

;; Replace every occurrence of `old` in `text` with `new` (`new` must not
;; contain `old`).
(define (subst [text : String] [old : (& old str)] [new : (& new str)]) : String
  (let
    [out : String text]
    (while (string.contains (& out) old)
      (set! out (string.replace out (string.copy old) (string.copy new))))
    out))

(define (pick-str [violate : bool] [bad : String] [good : String]) : String
  (if violate
    bad
    good))

;; Profile 9: enums with owning payloads (String, Box, struct, nested Box enum)
;; moved through match arms, catch-all binders, early returns and struct
;; envelopes; the allocation balance must return to zero.
(define (emit-profile-enums [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.iterator)")
  (emit-ln! g "(import stdlib.profile)")
  (emit-ln! g "(import stdlib.string)")
  (emit-report-helper g)
  (emit-ln! g "(defstruct EHolder (text String) (n i64))")
  (emit-ln!
    g
    "(defenum Payload (Text String) (Boxed (Box i64)) (Rec EHolder) (Pair String (Box i64)) (Nested (Box Payload)) (Nothing))")
  (emit-ln! g "(defstruct Envelope (tag i64) (body Payload))")
  (emit-ln! g "")
  (emit-ln!
    g
    "(define (sink-str [s : String]) : i64 (string.string-length (& s)))")
  (emit-ln! g "")
  (emit-ln! g "(define (sink-holder [h : EHolder]) : i64")
  (emit-ln!
    g
    "  (match h [(EHolder t k) (bit-and (+ (sink-str t) k) 1048575)]))")
  (emit-ln! g "")
  (emit-ln! g "(define (make-payload [k : i64] [v : i64]) : Payload")
  (emit-ln! g "  (cond")
  (emit-ln! g "    [(= (% k 6) 0) (Text (string.int->string v))]")
  (emit-ln! g "    [(= (% k 6) 1) (Boxed (box v))]")
  (emit-ln!
    g
    "    [(= (% k 6) 2) (Rec (EHolder (string.int->string (* v 3)) v))]")
  (emit-ln!
    g
    "    [(= (% k 6) 3) (Pair (string.int->string (+ v 7)) (box (- v 1)))]")
  (emit-ln!
    g
    "    [(= (% k 6) 4) (Nested (box (Text (string.int->string v))))]")
  (emit-ln! g "    [else (Nothing)]))")
  (emit-ln! g "")
  (emit-ln! g "(define (consume [p : Payload]) : i64")
  (emit-ln! g "  (match p")
  (emit-ln! g "    [(Text s) (sink-str s)]")
  (emit-ln! g "    [(Boxed b) (bit-and (deref b) 1048575)]")
  (emit-ln! g "    [(Rec h) (sink-holder h)]")
  (emit-ln! g "    [(Pair s b) (bit-and (+ (sink-str s) (deref b)) 1048575)]")
  (emit-ln!
    g
    "    [(Nested inner) (bit-and (+ 100 (consume (deref inner))) 1048575)]")
  (emit-ln! g "    [(Nothing) 0]))")
  (emit-ln! g "")
  (emit-ln! g "(define (peek [p : (& Payload)]) : i64")
  (emit-ln! g "  (match p")
  (emit-ln! g "    [(Text s) (string.string-length s)]")
  (emit-ln! g "    [(Boxed b) (bit-and (deref b) 1048575)]")
  (emit-ln! g "    [(Rec h) h.n]")
  (emit-ln! g "    [(Pair s b) (bit-and (deref b) 1048575)]")
  (emit-ln! g "    [(Nested inner) (bit-and (+ 50 (peek inner)) 1048575)]")
  (emit-ln! g "    [(Nothing) 1]))")
  (emit-ln! g "")
  (emit-ln! g "(define (rewrap [p : Payload] [d : i64]) : Payload")
  (emit-ln! g "  (match p")
  (emit-ln! g "    [(Text s) (Rec (EHolder s d))]")
  (emit-ln! g "    [(Boxed b) (Pair (string.int->string d) b)]")
  (emit-ln! g "    [(Rec h) (match h [(EHolder t k) (Pair t (box (+ k d)))])]")
  (emit-ln! g "    [(Pair s b) (Nested (box (Text s)))]")
  (emit-ln! g "    [(Nested inner) (deref inner)]")
  (emit-ln! g "    [(Nothing) (Boxed (box d))]))")
  (emit-ln! g "")
  (emit-ln! g "(define (wrap-nested [p : Payload]) : Payload")
  (emit-ln! g "  (match p [(Nothing) (Nothing)] [_ (Nested (box p))]))")
  (emit-ln! g "")
  (emit-ln! g "(define (unwrap [p : Payload]) : Payload")
  (emit-ln! g "  (match p [(Nested inner) (deref inner)] [_ p]))")
  (emit-ln! g "")
  (emit-ln! g "(define (open-env [e : Envelope]) : Payload")
  (emit-ln! g "  (match e [(Envelope t b) (rewrap b t)]))")
  (emit-ln! g "")
  (emit-ln! g "(define (route [p : Payload] [lim : i64]) : i64")
  (emit-ln! g "  (match p")
  (emit-ln! g "    [(Text s)")
  (emit-ln! g "      (when (> (string.string-length (& s)) lim)")
  (emit-ln! g "        (return (sink-str s)))")
  (emit-ln! g "      (sink-str (string.append (& s) \"!\"))]")
  (emit-ln! g "    [(Pair s b)")
  (emit-ln! g "      (when (> (deref b) lim)")
  (emit-ln! g "        (return (bit-and (deref b) 1048575)))")
  (emit-ln! g "      (+ (sink-str s) 1)]")
  (emit-ln! g "    [_ (consume p)]))")
  (emit-ln! g "")
  (let
    [rounds : i64 (gen-range! g 3 14)]
    [k0 : i64 (gen-range! g 0 6)]
    [k1 : i64 (gen-range! g 1 40)]
    [chain : i64 (gen-range! g 1 6)]
    [lim : i64 (gen-range! g 1 12)]
    [final : i64 (gen-range! g 0 4)]
    [step : i64 1]
    (emit-ln! g "(define (enum-round [i : i64]) : i64")
    (emit-ln! g "  (let")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [p0 : Payload (make-payload (+ i "
        (string.int->string k0)
        ") (+ i "
        (string.int->string k1)
        "))]"))
    (while (<= step chain)
      (let
        [op : i64 (gen-range! g 0 5)]
        [d : String (string.int->string (gen-range! g 1 30))]
        [prev : String (str_cat.str-cat "p" (string.int->string (- step 1)))]
        [call : String
          (cond
            [(= op 0)
              (str_cat.str-cat
                "(rewrap "
                (string.copy (& prev))
                " "
                (string.copy (& d))
                ")")]
            [(= op 1)
              (str_cat.str-cat "(wrap-nested " (string.copy (& prev)) ")")]
            [(= op 2) (str_cat.str-cat "(unwrap " (string.copy (& prev)) ")")]
            [(= op 3)
              (str_cat.str-cat
                "(open-env (Envelope "
                (string.copy (& d))
                " "
                (string.copy (& prev))
                "))")]
            [else
              (str_cat.str-cat
                "(match "
                (string.copy (& prev))
                " [(Boxed b) (Boxed (box (+ (deref b) "
                (string.copy (& d))
                ")))] [(Text s) (Text s)] [_ (rewrap "
                (string.copy (& prev))
                " "
                (string.copy (& d))
                ")])")])]
        (emit-ln!
          g
          (str_cat.str-cat
            "    [p"
            (string.int->string step)
            " : Payload "
            call
            "]"))
        (+= step 1)))
    (let
      [last : String (str_cat.str-cat "p" (string.int->string chain))]
      (emit-ln!
        g
        (str_cat.str-cat "    [pk : i64 (peek (& " (string.copy (& last)) "))]"))
      (emit-ln!
        g
        (cond
          [(= final 0)
            (str_cat.str-cat
              "    (bit-and (+ pk (consume "
              last
              ")) 1048575)))")]
          [(= final 1)
            (str_cat.str-cat
              "    (bit-and (+ pk (route "
              last
              " "
              (string.int->string lim)
              ")) 1048575)))")]
          [(= final 2)
            (str_cat.str-cat
              "    (bit-and (+ pk (consume (unwrap (wrap-nested "
              last
              ")))) 1048575)))")]
          [else
            (str_cat.str-cat
              "    (bit-and (+ pk (match "
              (string.copy (& last))
              " [(Pair s b) (+ (sink-str s) (deref b))] [_ (consume "
              (string.copy (& last))
              ")])) 1048575)))")])))
    (emit-ln! g "")
    (emit-ln! g "(extern (tl_arena_poison_enable) : unit)")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (tl_arena_poison_enable)")
    (emit-ln! g "  (let [before : i64 (profile.alloc-live)] [acc : i64 0]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    (for [i (iterator.range 0 "
        (string.int->string rounds)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "      (set! acc (bit-and (+ (* acc 3) "
        (if (= (gen-range! g 0 2) 0)
          "(with-arena er (enum-round i))"
          "(with-scratch (enum-round i))")
        ") 1048575)))"))
    (emit-ln! g "    (let [after : i64 (profile.alloc-live)]")
    (emit-ln! g "      (report-out acc (- after before))")
    (emit-ln! g "      (when (!= after before) (write-str \"leak=1\\n\"))")
    (emit-ln! g "      (bit-and acc 63))))")))

(define (trap-kind-name [kind : i64]) : String
  (cond
    [(= kind 0) "div-zero"]
    [(= kind 1) "rem-zero"]
    [(= kind 2) "div-min-neg1"]
    [(= kind 3) "shl-count"]
    [(= kind 4) "shr-negative"]
    [(= kind 5) "array-index"]
    [(= kind 6) "array-negative"]
    [(= kind 7) "slice-range"]
    [(= kind 8) "slice-index"]
    [(= kind 9) "dyn-array-write"]
    [else "array-write"]))

;; Profile 10: wrapping i64/i32/u8 arithmetic, then one runtime trap (integer
;; division/remainder, shift count, array/slice/dyn-array bounds) or its
;; in-bounds near miss. Exit status and output must match at every opt level.
(define (emit-profile-traps [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.iterator)")
  (emit-report-helper g)
  (let
    [kind : i64 (gen-range! g 0 11)]
    [trap : bool (> (gen-range! g 0 4) 0)]
    [len : i64 (gen-range! g 3 9)]
    [loops : i64 (gen-range! g 2 11)]
    [x : i64 (gen-range! g 1 999)]
    [y : i64 (gen-range! g 1 999)]
    [off : String
      (if trap
        "1"
        "0")]
    [ls : String (string.int->string loops)]
    [ns : String (string.int->string len)]
    [elems : text_buf.TextBuf (text_buf.empty)]
    [i : i64 0]
    (set!
      g.expect
      (if trap
        expect-trap
        expect-run))
    (set!
      g.label
      (str_cat.str-cat
        "traps."
        (trap-kind-name kind)
        (if trap
          ".trap"
          ".miss")))
    (while (< i len)
      (text_buf.append!
        elems
        (str_cat.str-cat " " (string.int->string (gen-range! g 1 500))))
      (+= i 1))
    (emit-ln! g "(define (wrap-mix [x : i64] [y : i64]) : i64")
    (emit-ln! g "  (let")
    (emit-ln! g "    [a : i64 (* (+ 4611686018427387000 x) (+ 3 y))]")
    (emit-ln!
      g
      "    [b : i64 (cast (* (cast (+ 65000 x) : i32) (cast (+ 40000 y) : i32)) : i64)]")
    (emit-ln!
      g
      "    [c : i64 (cast (+ (cast (+ 200 x) : u8) (cast (+ 100 y) : u8)) : i64)]")
    (emit-ln!
      g
      "    [d : i64 (- (- (neg 9223372036854775807) (bit-and x 1)) y)]")
    (emit-ln! g "    (bit-xor (bit-xor a b) (bit-xor c d))))")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (let")
    (emit-ln! g "    [t : i64 0]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    [acc : i64 (wrap-mix "
        (string.int->string x)
        " "
        (string.int->string y)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [arr : (Array i64 "
        (string.copy (& ns))
        ") (array"
        (text_buf.render elems)
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [xs : (__tl_dyn-array i64) (__tl_make-array i64 "
        (string.copy (& ns))
        ")]"))
    (emit-ln!
      g
      (str_cat.str-cat
        "    (for [i (iterator.range 0 "
        (string.copy (& ls))
        ")]"))
    (emit-ln! g "      (set! t (+ t 1))")
    (emit-ln! g "      (set! acc (bit-xor acc (* i 7))))")
    (emit-ln! g "    (report-out acc t)")
    (emit-ln!
      g
      (str_cat.str-cat
        "    (let [r : i64 "
        (cond
          [(= kind 0)
            (str_cat.str-cat
              "(/ acc (- t (- "
              (string.copy (& ls))
              " (- 1 "
              (string.copy (& off))
              "))))")]
          [(= kind 1)
            (str_cat.str-cat
              "(% acc (- t (- "
              (string.copy (& ls))
              " (- 1 "
              (string.copy (& off))
              "))))")]
          [(= kind 2)
            (str_cat.str-cat
              "(/ (- (neg 9223372036854775807) 1) (- (- "
              (string.copy (& ls))
              " t) (- 2 "
              (string.copy (& off))
              ")))")]
          [(= kind 3)
            (str_cat.str-cat
              "(shl (bit-and acc 65535) (+ t (- (+ 63 "
              (string.copy (& off))
              ") "
              (string.copy (& ls))
              ")))")]
          [(= kind 4)
            (str_cat.str-cat
              "(shr (bit-and acc 65535) (- t (+ "
              (string.copy (& ls))
              " "
              (string.copy (& off))
              ")))")]
          [(= kind 5)
            (str_cat.str-cat
              "(let [s : i64 0] (for [j (iterator.range 0 (+ "
              (string.copy (& ns))
              " (* "
              (string.copy (& off))
              " (+ (- t "
              (string.copy (& ls))
              ") 1))))] (set! s (bit-and (+ s (array-ref arr j)) 1048575))) s)")]
          [(= kind 6)
            (str_cat.str-cat
              "(array-ref arr (- t (+ "
              (string.copy (& ls))
              " "
              (string.copy (& off))
              ")))")]
          [(= kind 7)
            (str_cat.str-cat
              "(echo (slice-view arr 1 (+ (* "
              (string.copy (& off))
              " (+ (- t "
              (string.copy (& ls))
              ") 1)) (- "
              (string.copy (& ns))
              " 1))))")]
          [(= kind 8)
            (str_cat.str-cat
              "(array-ref (slice-view arr 1 (- "
              (string.copy (& ns))
              " 1)) (+ (- t "
              (string.copy (& ls))
              ") (- "
              (string.copy (& ns))
              " (- 2 "
              (string.copy (& off))
              "))))")]
          [(= kind 9)
            (str_cat.str-cat
              "(begin (set! (array-ref xs (+ (- t "
              (string.copy (& ls))
              ") (- "
              (string.copy (& ns))
              " (- 1 "
              (string.copy (& off))
              ")))) 5) (array-length xs))")]
          [else
            (str_cat.str-cat
              "(begin (set! (array-ref arr (+ (- t "
              (string.copy (& ls))
              ") (- "
              (string.copy (& ns))
              " (- 1 "
              (string.copy (& off))
              ")))) 5) (array-ref arr 0))")])
        "]"))
    (emit-ln! g "      (report-out r (array-length xs))")
    (emit-ln! g "      (bit-and r 63))))")
    (emit-ln! g "")
    (emit-ln! g "(define (echo [view : (& view (Slice i64))]) : i64")
    (emit-ln! g "  (let [n : i64 (array-length view)]")
    (emit-ln! g "    (if (> n 0) (array-ref view (- n 1)) 0)))")))

;; ZERO-FILL in src/compiler_lower.tl: `fill` counts a fresh vector up with
;; pushes. An exact zero fill (`fill.hit`) must lose its loop from -O1 up, and
;; its mutation in one place (`fill.miss`) must behave like the loop it is. The
;; storage comes from a rewound arena that held ones.
(define (emit-profile-fill [g : (&mut g GenState)]) : unit
  (let
    [ty : i64 (gen-range! g 0 5)]
    [miss : i64
      (if (= (gen-range! g 0 2) 0)
        -1
        (gen-range! g 0 13))]
    [type-name : String
      (cond
        [(= ty 0) "u8"]
        [(= ty 1) "i32"]
        [(= ty 2) "f32"]
        [(= ty 3) "f64"]
        [else "i64"])]
    [zero : String
      (str_cat.str-cat
        (if (or (= ty 2) (= ty 3))
          "(ann 0.0 : "
          "(ann 0 : ")
        (string.copy (& type-name))
        ")")]
    [one : String
      (str_cat.str-cat "(cast 1 : " (string.copy (& type-name)) ")")]
    [named? : bool (or (= miss 4) (= (gen-range! g 0 2) 0))]
    [element : String
      (cond
        [(= miss 0)
          (if (= ty 4)
            "i"
            (str_cat.str-cat "(cast i : " (string.copy (& type-name)) ")"))]
        [(= miss 12) (string.copy (& one))]
        [named? "z"]
        [else (string.copy (& zero))])]
    [counter : String
      (if (= miss 1)
        " [i : i64 1]"
        " [i : i64 0]")]
    [named : String
      (str_cat.str-cat
        " [z : "
        (string.copy (& type-name))
        " "
        (string.copy (& zero))
        "]"
        (if (= miss 4)
          (str_cat.str-cat
            " [z : "
            (string.copy (& type-name))
            " "
            (string.copy (& one))
            "]")
          ""))]
    [push : String
      (str_cat.str-cat
        (if (= (gen-range! g 0 2) 0)
          "(V.push! v "
          "(V.push-ref! (&mut v) ")
        element
        ")")]
    [loop : String
      (str_cat.str-cat
        (if (= miss 11)
          "(set! i 1) "
          "")
        (if (= miss 3)
          "(while (<= i n) "
          "(while (< i n) ")
        (string.copy (& push))
        (cond
          [(= miss 6) " (set! n (- n 1))"]
          [(= miss 7) " (unsafe (ptr-write! p 3))"]
          [(= miss 9) (str_cat.str-cat " " (string.copy (& push)))]
          [else ""])
        (if (= miss 2)
          " (set! i (+ i 2)))"
          " (set! i (+ i 1)))"))]
    [after : String
      (cond
        [(= (gen-range! g 0 3) 0)
          (str_cat.str-cat
            " (V.set-ref! (&mut v) (- i 2) "
            (string.copy (& one))
            ")")]
        [(= (gen-range! g 0 2) 0) " (set! i (+ i n)) (set! n (* n 3))"]
        [else " (unsafe (ptr-write! (ptr-addr-of i) (+ i 5)))"])]
    [body : String
      (str_cat.str-cat
        "(let [v : V.Vec (V.with-capacity n)]"
        (cond
          [(= miss 5) " [n : i64 2]"]
          [(= miss 7) " [p : (MutPtr i64) (unsafe (ptr-addr-of n))]"]
          [(= miss 8) " [side : i64 (bump! 1)]"]
          [else ""])
        (if (= (gen-range! g 0 2) 0)
          (str_cat.str-cat named counter)
          (str_cat.str-cat counter named))
        (if (= miss 10)
          " [i : i64 2] "
          " ")
        loop
        after
        " (+ (* i 1000003) (* n 8191) bumps (hash (& v))))")]
    [wrap : i64 (gen-range! g 0 4)]
    (set!
      g.label
      (if (< miss 0)
        "fill.hit"
        "fill.miss"))
    (emit-ln! g "(import stdlib.arena)")
    (emit-ln! g "(import stdlib.vector)")
    (emit-ln!
      g
      (str_cat.str-cat
        "(import (vector.vector "
        (string.copy (& type-name))
        (if (= (gen-range! g 0 2) 0)
          " core) as V)"
          ") as V)")))
    (emit-report-helper g)
    (emit-ln! g "(define bumps : i64 0)")
    (emit-ln!
      g
      "(define (bump! [by : i64]) : i64 (set! bumps (+ bumps by)) bumps)")
    (emit-ln! g "(define (hash [v : (& V.Vec)]) : i64")
    (emit-ln!
      g
      "  (let [h : i64 (+ (V.len v) (* 1000 (V.capacity v)))] [j : i64 0]")
    (emit-ln! g "    (while (< j (V.len v))")
    (emit-ln!
      g
      (str_cat.str-cat
        "      (set! h (bit-and (+ (* h 33) (cast (* 1 (cast (V.get v j "
        (string.copy (& one))
        ") : i64)) : i64)) 1099511627775))"))
    (emit-ln! g "      (set! j (+ j 1)))")
    (emit-ln! g "    h))")
    (emit-ln! g "(define (fill [n : i64]) : i64")
    (emit-ln!
      g
      (str_cat.str-cat
        (cond
          [(= wrap 0) "  (+ 1 "]
          [(= wrap 1) "  (if (> n -100) "]
          [(= wrap 2) "  (let [r : i64 "]
          [else "  (begin "])
        body
        (cond [(= wrap 1) " 0))"] [(= wrap 2) "] (* r 3)))"] [else "))"])))
    (emit-ln! g "(define (dirty [n : i64]) : i64")
    (emit-ln! g "  (let [v : V.Vec (V.with-capacity n)] [i : i64 0]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    (while (< i n) (V.push! v "
        one
        ") (set! i (+ i 1)))"))
    (emit-ln! g "    (V.len (& v))))")
    (emit-ln! g "(define (main) : i64")
    (emit-ln!
      g
      "  (let [owner : arena.Arena (arena.make)] [out : i64 (fill 2)]")
    (emit-ln!
      g
      (str_cat.str-cat
        "    (for [n (array (ann 0 : i64) 1 -2 "
        (string.int->string (gen-range! g 2 40))
        " "
        (string.int->string (gen-range! g 40 600))
        ")]"))
    (emit-ln! g "      (let [phase : arena.ArenaPhase (arena.phase owner)]")
    (emit-ln! g "        (set! out (+ out (in-arena owner (dirty (+ n 16)))))")
    (emit-ln! g "        (arena.rewind-safe! phase))")
    (emit-ln! g "      (let [phase : arena.ArenaPhase (arena.phase owner)]")
    (emit-ln!
      g
      "        (set! out (bit-and (+ (* out 31) (in-arena owner (fill n))) 1099511627775))")
    (emit-ln! g "        (arena.rewind-safe! phase)))")
    (emit-ln! g "    (arena.destroy-safe! owner)")
    (emit-ln! g "    (report-out out bumps)")
    (emit-ln! g "    (bit-and out 63)))")))

;; Emit one `[name : ty expr]` let binding line.
(define (emit-bind!
  [g : (&mut g GenState)]
  [name : (& name str)]
  [ty : (& ty str)]
  [expr : String]) : unit
  (emit-ln!
    g
    (str_cat.str-cat
      "    ["
      (string.copy name)
      " : "
      (string.copy ty)
      " "
      expr
      "]")))

;; Profile 11: comptime-type template functions over owned (moved) and
;; borrowed (&, &mut) arguments, instantiated at i64, String, a struct and
;; a Box; the allocation balance must return to zero.
(define (emit-profile-generic [g : (&mut g GenState)]) : unit
  (emit-ln! g "(import stdlib.profile)")
  (emit-ln! g "(import stdlib.string)")
  (emit-report-helper g)
  (emit-ln! g "(defstruct GHolder (text String) (n i64))")
  (emit-ln! g "")
  (emit-ln! g "(define (g-take [comptime T : type] [x : T]) : T x)")
  (emit-ln!
    g
    "(define (g-pick [comptime T : type] [a : T] [b : T] [first : bool]) : T (if first a b))")
  (emit-ln!
    g
    "(define (g-peek [comptime T : type] [x : (& T)] [f : (-> (& T) i64)]) : i64 (f x))")
  (emit-ln!
    g
    "(define (g-bump [comptime T : type] [x : (&mut T)] [f : (-> (&mut T) i64)]) : i64 (f x))")
  (emit-ln!
    g
    "(define (g-twice [comptime T : type] [x : T] [f : (-> T T)]) : T (f (f x)))")
  (emit-ln! g "(define (g-addn [comptime k : i64] [x : i64]) : i64 (+ x k))")
  (emit-ln! g "")
  (emit-ln! g "(define (g-hlen [h : (& GHolder)]) : i64")
  (emit-ln! g "  (bit-and (+ h.n (string.string-length (& h.text))) 1048575))")
  (emit-ln! g "")
  (emit-ln! g "(define (g-hinc [h : (&mut GHolder)]) : i64")
  (emit-ln! g "  (set! h.n (bit-and (+ h.n 3) 1048575))")
  (emit-ln! g "  h.n)")
  (emit-ln! g "")
  (emit-ln! g "(define (g-hgrow [h : GHolder]) : GHolder")
  (emit-ln!
    g
    "  (match h [(GHolder t k) (GHolder (string.append (& t) \"g\") (+ k 1))]))")
  (emit-ln! g "")
  (emit-ln!
    g
    "(define (g-sgrow [s : String]) : String (string.append (& s) \"s\"))")
  (emit-ln!
    g
    "(define (g-bgrow [b : (Box i64)]) : (Box i64) (set! (deref b) (bit-and (+ (deref b) 5) 1048575)) b)")
  (emit-ln!
    g
    "(define (g-inc [x : i64]) : i64 (bit-and (+ (* x 3) 1) 1048575))")
  (emit-ln! g "")
  (let
    [count : i64 (gen-range! g 4 13)]
    [i : i64 0]
    [names : text_buf.TextBuf (text_buf.empty)]
    (emit-ln! g "(define (g-run) : i64")
    (emit-ln! g "  (let")
    (while (< i count)
      (let
        [ty : i64 (gen-range! g 0 4)]
        [op : i64 (gen-range! g 0 5)]
        [c1 : String (string.int->string (gen-range! g 1 900))]
        [c2 : String (string.int->string (gen-range! g 1 900))]
        [first : String
          (if (= (gen-range! g 0 2) 0)
            "true"
            "false")]
        [id : String (string.int->string i)]
        [v : String (str_cat.str-cat "v" (string.copy (& id)))]
        [t : String (str_cat.str-cat "t" (string.copy (& id)))]
        [o : String (str_cat.str-cat "o" id)]
        (cond
          [(= ty 0)
            (emit-bind!
              g
              (& v)
              "i64"
              (cond
                [(= op 0) (str_cat.str-cat "(g-take (type i64) " c1 ")")]
                [(= op 1)
                  (str_cat.str-cat
                    "(g-pick (type i64) "
                    c1
                    " "
                    c2
                    " "
                    first
                    ")")]
                [(= op 2) (str_cat.str-cat "(g-twice (type i64) " c1 " g-inc)")]
                [else (str_cat.str-cat "(g-addn " c1 " " c2 ")")]))]
          [(= ty 1)
            (emit-bind!
              g
              (& t)
              "String"
              (cond
                [(= op 0)
                  (str_cat.str-cat
                    "(g-take (type String) (string.int->string "
                    c1
                    "))")]
                [(= op 1)
                  (str_cat.str-cat
                    "(g-pick (type String) (string.int->string "
                    c1
                    ") (string.int->string "
                    c2
                    ") "
                    first
                    ")")]
                [else
                  (str_cat.str-cat
                    "(g-twice (type String) (string.int->string "
                    c1
                    ") g-sgrow)")]))
            (emit-bind!
              g
              (& v)
              "i64"
              (str_cat.str-cat "(string.string-length (& " t "))"))]
          [(= ty 2)
            (emit-bind!
              g
              (& o)
              "GHolder"
              (str_cat.str-cat
                "(GHolder (string.int->string "
                (string.copy (& c1))
                ") "
                c2
                ")"))
            (cond
              [(= op 2)
                (emit-bind!
                  g
                  (& v)
                  "i64"
                  (str_cat.str-cat "(g-peek (type GHolder) (& " o ") g-hlen)"))]
              [(= op 3)
                (emit-bind!
                  g
                  (& v)
                  "i64"
                  (str_cat.str-cat
                    "(+ (g-bump (type GHolder) (&mut "
                    (string.copy (& o))
                    ") g-hinc) (g-peek (type GHolder) (& "
                    o
                    ") g-hlen))"))]
              [else
                (emit-bind!
                  g
                  (& t)
                  "GHolder"
                  (cond
                    [(= op 0) (str_cat.str-cat "(g-take (type GHolder) " o ")")]
                    [(= op 1)
                      (str_cat.str-cat
                        "(g-pick (type GHolder) "
                        o
                        " (GHolder \"x\" "
                        c1
                        ") "
                        first
                        ")")]
                    [else
                      (str_cat.str-cat "(g-twice (type GHolder) " o " g-hgrow)")]))
                (emit-bind!
                  g
                  (& v)
                  "i64"
                  (str_cat.str-cat "(g-hlen (& " t "))"))])]
          [else
            (emit-bind!
              g
              (& o)
              "(Box i64)"
              (str_cat.str-cat "(box " (string.copy (& c1)) ")"))
            (emit-bind!
              g
              (& t)
              "(Box i64)"
              (cond
                [(= op 0) (str_cat.str-cat "(g-take (type (Box i64)) " o ")")]
                [(= op 1)
                  (str_cat.str-cat
                    "(g-pick (type (Box i64)) "
                    o
                    " (box "
                    c2
                    ") "
                    first
                    ")")]
                [else
                  (str_cat.str-cat "(g-twice (type (Box i64)) " o " g-bgrow)")]))
            (emit-bind! g (& v) "i64" (str_cat.str-cat "(deref " t ")"))])
        (text_buf.append! names (str_cat.str-cat " " v))
        (+= i 1)))
    (emit-ln!
      g
      (str_cat.str-cat
        "    [vals : (Array i64 "
        (string.int->string count)
        ") (array"
        (text_buf.render names)
        ")]"))
    (emit-ln! g "    [acc : i64 0]")
    (emit-ln!
      g
      "    (for [v (& vals)] (set! acc (bit-and (+ (* acc 7) (deref v)) 1048575)))")
    (emit-ln! g "    acc))")
    (emit-ln! g "")
    (emit-ln! g "(extern (tl_arena_poison_enable) : unit)")
    (emit-ln! g "")
    (emit-ln! g "(define (main) : i64")
    (emit-ln! g "  (tl_arena_poison_enable)")
    (emit-ln!
      g
      (str_cat.str-cat
        "  (let [before : i64 (profile.alloc-live)] [acc : i64 "
        (if (= (gen-range! g 0 2) 0)
          "(with-arena gr (g-run))]"
          "(with-scratch (g-run))]")))
    (emit-ln! g "    [after : i64 (profile.alloc-live)]")
    (emit-ln! g "    (report-out acc (- after before))")
    (emit-ln! g "    (when (!= after before) (write-str \"leak=1\\n\"))")
    (emit-ln! g "    (bit-and acc 63)))")))

;; Negative (mutation) mode: a valid arena or closures seed plus one injected
;; probe function that commits exactly one named violation. The same plan with
;; the violation removed is the control program and must be accepted.
(defstruct MutPlan
  (kind i64)
  (variant i64)
  (ctx i64)
  (k i64)
  (scoped i64))

(define mut-kind-count : i64
  9)

(define (mut-variant-count [kind : i64]) : i64
  (cond [(= kind 0) 3] [(= kind 1) 2] [(= kind 4) 3] [(= kind 5) 2] [else 4]))

(define (mut-plan [seed : i64]) : MutPlan
  (let
    [m : GenState (gen-init (+ seed 7777777))]
    [kind : i64 (gen-range! (&mut m) 0 mut-kind-count)]
    [variant : i64 (gen-range! (&mut m) 0 (mut-variant-count kind))]
    [ctx : i64 (gen-range! (&mut m) 0 7)]
    [k : i64 (gen-range! (&mut m) 2 9)]
    [scoped : i64 (gen-range! (&mut m) 0 2)]
    ;; Contexts whose control program is itself invalid fall back to plain:
    ;; a channel/thread inside a lambda needs a spanning owner proof, and no
    ;; lambda may capture an owner allocated under an enclosing with-arena,
    ;; nor may a closure made there be stored globally or spawned.
    (MutPlan
      kind
      variant
      (if (or
        (and (= kind 8) (= ctx 4))
        (and
          (= ctx 5)
          (or
            (= kind 7)
            (and (= kind 2) (= variant 2))
            (and (= kind 8) (= variant 3)))))
        0
        ctx)
      k
      scoped)))

(define (mut-kind-name [kind : i64]) : String
  (cond
    [(= kind 0) "escape-return"]
    [(= kind 1) "escape-field"]
    [(= kind 2) "escape-closure"]
    [(= kind 3) "escape-callee-store"]
    [(= kind 4) "use-after-destroy"]
    [(= kind 5) "use-after-rewind"]
    [(= kind 6) "mut-capture-alias"]
    [(= kind 7) "moved-owner-capture"]
    [else "send-borrowed-arena"]))

;; The diagnostic codes a rejection of each violation kind may carry.
(define (mut-expected-codes [kind : i64]) : String
  (cond
    [(<= kind 3) "E0205"]
    [(= kind 6) "E0207"]
    [(= kind 8) "E0205,E0212,E0217"]
    [else "E0208"]))

;; Closure-capture violations (#7862) mutate a closures seed; arena
;; violations (#7861) mutate an arena seed.
(define (mut-closure-family? [kind : i64]) : bool
  (or (= kind 2) (= kind 6) (= kind 7)))

;; with-scratch clones a by-value result out, so the by-value ByteBuf result
;; variant (escape-return v1) always uses with-arena.
(define (mut-uses-scope? [plan : (& plan MutPlan)]) : bool
  (or
    (and (<= plan.kind 3) (not (and (= plan.kind 0) (= plan.variant 1))))
    (and (= plan.kind 8) (or (= plan.variant 1) (= plan.variant 3)))))

(define (mut-label [plan : (& plan MutPlan)]) : String
  (str_cat.str-cat
    "neg-"
    (mut-kind-name plan.kind)
    ".v"
    (string.int->string plan.variant)
    (cond
      [(= plan.ctx 0) ".plain"]
      [(= plan.ctx 1) ".if"]
      [(= plan.ctx 2) ".loop"]
      [(= plan.ctx 3) ".match"]
      [(= plan.ctx 4) ".lambda"]
      [(= plan.ctx 5) ".outer-arena"]
      [else ".guard"])
    (cond
      [(not (mut-uses-scope? plan)) ""]
      [(= plan.scoped 0) ".scratch"]
      [else ".arena"])))

;; Helper declarations a variant needs (both mutant and control).
(define (mut-decls [kind : i64] [variant : i64] [violate : bool]) : String
  (cond
    [(and (= kind 0) (= variant 0))
      (pick-str
        violate
        "(define (mut-leak [n : i64]) : String\n  @W(return (string.int->string n)) 0)\n  \"\")"
        "(define (mut-leak [n : i64]) : String\n  @W(string.string-length (& (string.int->string n))))\n  (string.int->string n))")]
    [(and (= kind 1) (= variant 1)) "(defstruct MutCell (b (Box i64)) (n i64))"]
    [(and (= kind 2) (= variant 1))
      (str_cat.str-cat
        "(defstruct MutFn (f (-> i64)))\n"
        (pick-str
          violate
          "(define (mut-mk [x : i64]) : (-> i64)\n  @W(let [ms : MutFn (MutFn (lambda () : i64 x))] ms.f)))"
          "(define (mut-mk [x : i64]) : (-> i64)\n  (let [ms : MutFn (MutFn (lambda () : i64 x))] ms.f))"))]
    [(and (= kind 2) (= variant 2))
      "(define (mut-zero) : i64 0)\n(define mut-slot : (-> i64) mut-zero)\n(define (mut-keep-fn [f : (-> i64)]) : i64\n  (set! mut-slot f)\n  0)"]
    [(= kind 3)
      (str_cat.str-cat
        "(define mut-kept : String \"\")\n(define (mut-keep [t : String]) : i64\n  (set! mut-kept t)\n  0)\n"
        (cond
          [(= variant 1)
            "(define (mut-stash [dst : (&mut MutHolder)] [t : String]) : unit\n  (set! dst.text t))"]
          [(= variant 2)
            "(define mut-gbox : (Box i64) (box 0))\n(define (mut-keep-box [b : (Box i64)]) : i64\n  (set! mut-gbox b)\n  0)\n(define (mut-peek-box [b : (Box i64)]) : i64 (deref b))"]
          [(= variant 3)
            "(define (mut-apply [f : (-> String i64)] [t : String]) : i64 (f t))"]
          [else ""]))]
    [(and (= kind 6) (= variant 1))
      "(define (mut-sum2 [v : (& (Array i64 2))]) : i64 (+ (array-ref v 0) (array-ref v 1)))"]
    [(and (= kind 7) (= variant 1))
      "(define (mut-consume-h [h : MutHolder]) : i64 (mut-hlen (& h)))"]
    [else ""]))

(define (mut-channel [body : String]) : String
  (str_cat.str-cat
    "(match (muttexts.create 1) [(muttexts.CreateErr _) 1] [(muttexts.CreateOk mowned) (with ([mch mowned muttexts.release]) "
    body
    ")])"))

(define (mut-send [value : String]) : String
  (str_cat.str-cat
    "(match (muttexts.send (& mch) "
    value
    ") [(muttexts.SendOk) 0] [_ 2])"))

(define (mut-spawn [value : String]) : String
  (str_cat.str-cat
    "(match (mutthr.spawn (lambda () : i64 "
    value
    ")) [(mutthr.I64SpawnErr _) 1] [(mutthr.I64SpawnOk mw) (match (mutthr.join mw) [(mutthr.I64JoinOk mjv) mjv] [(mutthr.I64JoinErr _) 2])])"))

;; The i64 probe expression holding the violation (or its control).
(define (mut-site [kind : i64] [variant : i64] [violate : bool]) : String
  (cond
    [(= kind 0)
      (cond
        [(= variant 0) "(string.string-length (& (mut-leak n)))"]
        [(= variant 1)
          (pick-str
            violate
            "(let [mb : byte_buf.ByteBuf (with-arena mr (byte_buf.push (byte_buf.new) (cast n : u8)))] (byte_buf.len (& mb)))"
            "(let [mb : i64 (with-arena mr (byte_buf.len (& (byte_buf.push (byte_buf.new) (cast n : u8)))))] mb)")]
        [else
          (pick-str
            violate
            "(let [mr : (& mh MutHolder) @W(let [mh : MutHolder (MutHolder (string.int->string n) n)] (& mh)))] mr.n)"
            "(let [mr : i64 @W(let [mh : MutHolder (MutHolder (string.int->string n) n)] (mut-hlen (& mh))))] mr)")])]
    [(= kind 1)
      (if (= variant 0)
        (str_cat.str-cat
          "(let [mh : MutHolder (MutHolder \"\" @K)] @W(set! mh."
          (pick-str
            violate
            "text (string.int->string n)"
            "n (mut-measure (string.int->string n))")
          ") 0) (mut-hlen (& mh)))")
        (str_cat.str-cat
          "(let [mc : MutCell (MutCell (box @K) 0)] @W(set! mc."
          (pick-str violate "b (box n)" "n (deref (box n))")
          ") 0) (+ mc.n (deref mc.b)))"))]
    [(= kind 2)
      (cond
        [(= variant 0)
          (str_cat.str-cat
            "(let [mk : (-> i64) (lambda () : i64 @K)] @W(let [ml : i64 (string.string-length (& (string.int->string n)))] (set! mk "
            (pick-str violate "(lambda () : i64 ml)" "(lambda () : i64 @K)")
            ")) 0) (mk))")]
        [(= variant 1) "(let [mf : (-> i64) (mut-mk n)] (mf))"]
        [(= variant 2)
          (pick-str
            violate
            "(begin @W(let [ml : i64 (string.string-length (& (string.int->string n)))] (mut-keep-fn (lambda () : i64 ml)))) (mut-slot))"
            "(begin (let [ml : i64 @W(string.string-length (& (string.int->string n))))] (mut-keep-fn (lambda () : i64 ml))) (mut-slot))")]
        [else
          (pick-str
            violate
            "(let [mk : (-> i64) @W(let [ml : i64 (string.string-length (& (string.int->string n)))] (lambda () : i64 ml)))] (mk))"
            "(let [mk : (-> i64) (let [ml : i64 @W(string.string-length (& (string.int->string n))))] (lambda () : i64 ml))] (mk))")])]
    [(= kind 3)
      (cond
        [(= variant 0)
          (str_cat.str-cat
            "@W("
            (pick-str violate "mut-keep" "mut-measure")
            " (string.int->string n)))")]
        [(= variant 1)
          (pick-str
            violate
            "(let [mh : MutHolder (MutHolder \"\" @K)] @W(mut-stash (&mut mh) (string.int->string n)) 0) (mut-hlen (& mh)))"
            "(let [mh : MutHolder (MutHolder \"\" @K)] (mut-stash (&mut mh) (string.int->string n)) @W0) (mut-hlen (& mh)))")]
        [(= variant 2)
          (str_cat.str-cat
            "(+ @W("
            (pick-str violate "mut-keep-box" "mut-peek-box")
            " (box n))) (deref mut-gbox))")]
        [else
          (str_cat.str-cat
            "@W(mut-apply "
            (pick-str violate "mut-keep" "mut-measure")
            " (string.int->string n)))")])]
    [(= kind 4)
      (let
        [tail : String
          (cond
            [(= variant 0) "[mt : String (in-arena mo (string.int->string n))]"]
            [(= variant 1) "[mb : (Box i64) (in-arena mo (box n))]"]
            [else
              "[mh : MutHolder (in-arena mo (MutHolder (string.int->string n) n))] [mhr : (& mh MutHolder) (& mh)]"])]
        [use : String
          (cond
            [(= variant 0) "(string.string-length (& mt))"]
            [(= variant 1) "(deref mb)"]
            [else "(mut-hlen mhr)"])]
        (if violate
          (str_cat.str-cat
            "(let [mo : arena.Arena (arena.make)] "
            tail
            " (arena.destroy-safe! mo) "
            use
            ")")
          (str_cat.str-cat
            "(let [mo : arena.Arena (arena.make)] "
            tail
            " [mr : i64 "
            use
            "] (arena.destroy-safe! mo) mr)")))]
    [(= kind 5)
      (let
        [bind : String
          (if (= variant 0)
            "[mb : (Box i64) (in-arena mo (box n))]"
            "[mt : String (in-arena mo (string.int->string n))]")]
        [use : String
          (if (= variant 0)
            "(deref mb)"
            "(string.string-length (& mt))")]
        (str_cat.str-cat
          "(let [mo : arena.Arena (arena.make)] [mp (arena.phase mo)] "
          bind
          (if violate
            (str_cat.str-cat
              " (arena.rewind-safe! mp) (let [mr : i64 "
              use
              "] (arena.destroy-safe! mo) mr))")
            (str_cat.str-cat
              " [mr : i64 "
              use
              "] (arena.rewind-safe! mp) (arena.destroy-safe! mo) mr)"))))]
    [(= kind 6)
      (str_cat.str-cat
        "(let [mvs : (Array i64 2) (array n @K)] [mex : (&mut mvs (Array i64 2)) (&mut mvs)] [mf : (-> i64) (lambda () : i64 (set! (array-ref mex 0) (bit-and (+ (array-ref mex 0) 1) 1048575)) (array-ref mex 0))] "
        (cond
          [(= variant 0)
            (pick-str
              violate
              "[mr : i64 (array-ref mvs 1)] (+ mr (mf)))"
              "[mx : i64 (mf)] [mr : i64 (array-ref mvs 1)] (+ mr mx))")]
          [(= variant 1)
            (pick-str
              violate
              "[mr : i64 (mut-sum2 (& mvs))] (+ mr (mf)))"
              "[mx : i64 (mf)] [mr : i64 (mut-sum2 (& mvs))] (+ mr mx))")]
          [(= variant 2)
            (pick-str
              violate
              "(set! (array-ref mvs 1) n) (mf))"
              "(mf) (set! (array-ref mvs 1) n) (array-ref mvs 0))")]
          [else
            (pick-str
              violate
              "[mc : (Array i64 2) mvs] (+ (array-ref mc 1) (mf)))"
              "[mx : i64 (mf)] [mc : (Array i64 2) mvs] (+ (array-ref mc 1) mx))")]))]
    [(= kind 7)
      (cond
        [(= variant 0)
          (str_cat.str-cat
            "(let [ms : String (string.int->string n)] [mt : String "
            (pick-str violate "ms" "(string.copy (& ms))")
            "] [mf : (-> i64) (lambda () : i64 (string.string-length (& ms)))] (+ (mf) (string.string-length (& mt))))")]
        [(= variant 1)
          (str_cat.str-cat
            "(let [mh : MutHolder (MutHolder (string.int->string n) n)] [ml : i64 (mut-consume-h "
            (pick-str violate "mh" "(MutHolder (string.copy (& mh.text)) mh.n)")
            ")] [mf : (-> i64) (lambda () : i64 (mut-hlen (& mh)))] (+ (mf) ml))")]
        [(= variant 2)
          (str_cat.str-cat
            "(let [mb : (Box i64) (box n)] [mb2 : (Box i64) "
            (pick-str violate "mb" "(box (deref mb))")
            "] [mf : (-> i64) (lambda () : i64 (deref mb))] (+ (mf) (deref mb2)))")]
        [else
          (str_cat.str-cat
            "(let [ms : String (string.int->string n)] [mw : MutHolder (MutHolder "
            (pick-str violate "ms" "(string.copy (& ms))")
            " n)] [mf : (-> i64) (lambda () : i64 (string.string-length (& ms)))] (+ (mf) (mut-hlen (& mw))))")])]
    [else
      (cond
        [(= variant 0)
          (str_cat.str-cat
            "(let [mo : arena.Arena "
            (pick-str violate "(arena.make)" "(arena.make-atomic)")
            "] "
            (mut-channel (mut-send "(in-arena mo (string.int->string n))"))
            ")")]
        [(= variant 1)
          (str_cat.str-cat
            "(let [mo : arena.Arena (arena.make-atomic)] "
            (mut-channel
              (str_cat.str-cat
                "@W"
                (mut-send
                  (pick-str
                    violate
                    "(string.int->string n)"
                    "(in-arena mo (string.int->string n))"))
                ")"))
            ")")]
        [(= variant 2)
          (str_cat.str-cat
            "(let [mo : arena.Arena (arena.make-atomic)] "
            (mut-channel
              (str_cat.str-cat
                "(let [mm : String (in-arena mo (string.int->string n))] [msr : muttexts.SendResult (muttexts.send (& mch) mm)] "
                (pick-str violate "(arena.destroy-safe! mo) " "")
                "(match msr [(muttexts.SendOk) 0] [_ 2]))"))
            ")")]
        [else
          (if violate
            (str_cat.str-cat
              "@W(let [mn : i64 (string.string-length (& (string.int->string n)))] "
              (mut-spawn "mn")
              "))")
            (str_cat.str-cat
              "(let [mn : i64 @W(string.string-length (& (string.int->string n))))] "
              (mut-spawn "mn")
              ")"))])]))

(define (mut-wrap [ctx : i64] [site : String]) : String
  (cond
    [(= ctx 0) site]
    [(= ctx 1) (str_cat.str-cat "(if (> n @K) " site " (+ n @K))")]
    [(= ctx 2)
      (str_cat.str-cat
        "(let [macc : i64 0] (for [mi (iterator.range 0 @K)] (set! macc (bit-and (+ macc "
        site
        ") 1048575))) macc)")]
    [(= ctx 3)
      (str_cat.str-cat
        "(match (mut-classify n) [(MutSome mv) (bit-and (+ mv "
        site
        ") 1048575)] [(MutNone) @K])")]
    [(= ctx 4) (str_cat.str-cat "((lambda () : i64 " site "))")]
    [(= ctx 5) (str_cat.str-cat "(with-arena mouter " site ")")]
    [else (str_cat.str-cat "(begin (when (< n 0) (return @K)) " site ")")]))

(define (emit-mutant-imports! [g : (&mut g GenState)] [plan : (& plan MutPlan)]) : unit
  (emit-ln! g "(import stdlib.arena)")
  (emit-ln! g "(import stdlib.byte_buf)")
  (emit-ln! g "(import stdlib.iterator)")
  (emit-ln! g "(import stdlib.string)")
  (when
    (= plan.kind 8)
    (emit-ln! g "(import stdlib.sync)")
    (emit-ln! g "(import (sync.channel String) as muttexts)")
    (emit-ln! g "(import stdlib.thread)")
    (emit-ln! g "(import (thread.handle i64) as mutthr)")))

(define (emit-mutant!
  [g : (&mut g GenState)]
  [plan : (& plan MutPlan)]
  [violate : bool]) : unit
  (let
    [w : String
      (if (= plan.scoped 0)
        "(with-scratch "
        "(with-arena mr ")]
    [k : String (string.int->string plan.k)]
    [decls : String (mut-decls plan.kind plan.variant violate)]
    [probe : String
      (str_cat.str-cat
        "(define (mut-probe [n : i64]) : i64\n  "
        (mut-wrap plan.ctx (mut-site plan.kind plan.variant violate))
        ")")]
    (emit-ln! g "")
    (emit-ln!
      g
      (str_cat.str-cat
        ";; injected "
        (if violate
          "mutant: "
          "control: ")
        (mut-label plan)))
    (emit-ln! g "(defstruct MutHolder (text String) (n i64))")
    (emit-ln! g "(defenum MutOpt (MutSome i64) (MutNone))")
    (emit-ln! g "")
    (emit-ln! g "(define (mut-classify [n : i64]) : MutOpt")
    (emit-ln! g "  (if (> n 0) (MutSome n) (MutNone)))")
    (emit-ln! g "")
    (emit-ln! g "(define (mut-hlen [h : (& MutHolder)]) : i64")
    (emit-ln! g "  (+ h.n (string.string-length (& h.text))))")
    (emit-ln! g "")
    (emit-ln!
      g
      "(define (mut-measure [t : String]) : i64 (string.string-length (& t)))")
    (emit-ln! g "")
    (emit-ln! g (subst (subst decls "@W" (& w)) "@K" (& k)))
    (emit-ln! g "")
    (emit-ln! g (subst (subst probe "@W" (& w)) "@K" (& k)))))

(define (generate-negative [seed : i64] [violate : bool]) : GenState
  (let
    [plan : MutPlan (mut-plan seed)]
    [g : GenState (gen-init seed)]
    (set! g.expect expect-reject)
    (set! g.label (mut-label (& plan)))
    (set! g.codes (mut-expected-codes plan.kind))
    (set!
      g.hook
      (str_cat.str-cat
        "    [mutv : i64 (mut-probe "
        (string.int->string plan.k)
        ")]"))
    (emit-mutant-imports! (&mut g) (& plan))
    (if (mut-closure-family? plan.kind)
      (emit-profile-closures (&mut g))
      (emit-profile-arena (&mut g)))
    (emit-mutant! (&mut g) (& plan) violate)
    g))

(define profile-fill : i64
  12)
(define profile-neg : i64
  13)
(define profile-neg-control : i64
  14)

;; `classic` keeps the original nine-profile seed mapping; `valid` cycles the
;; thirteen valid profiles; `fill` is one of them alone; `neg` mutates every
;; seed; `all` mutates every fourth seed and cycles the valid profiles over the
;; rest.
(define (profile-for-campaign [seed : i64] [campaign : (& campaign str)]) : i64
  (let
    [s : i64
      (if (< seed 0)
        (neg seed)
        seed)]
    (cond
      [(string.eq campaign "valid") (% s 13)]
      [(string.eq campaign "fill") profile-fill]
      [(string.eq campaign "neg") profile-neg]
      [(string.eq campaign "all")
        (if (= (% s 4) 3)
          profile-neg
          (% (- s (/ s 4)) 13))]
      [else (% s 9)])))

(define (profile-for-seed [seed : i64] [mode : (& mode str)]) : i64
  (cond
    [(string.eq mode "arith") 0]
    [(string.eq mode "loops") 1]
    [(string.eq mode "borrow") 2]
    [(string.eq mode "arena") 3]
    [(string.eq mode "spmd") 4]
    [(string.eq mode "mixed") 5]
    [(string.eq mode "closures") 6]
    [(string.eq mode "views") 7]
    [(string.eq mode "cleanup") 8]
    [(string.eq mode "enums") 9]
    [(string.eq mode "traps") 10]
    [(string.eq mode "generic") 11]
    [(string.eq mode "fill") profile-fill]
    [(string.eq mode "neg") profile-neg]
    [(string.eq mode "neg-control") profile-neg-control]
    [else (profile-for-campaign seed "classic")]))

(define (profile-name [profile : i64]) : String
  (cond
    [(= profile 0) "arith"]
    [(= profile 1) "loops"]
    [(= profile 2) "borrow"]
    [(= profile 3) "arena"]
    [(= profile 4) "spmd"]
    [(= profile 5) "mixed"]
    [(= profile 6) "closures"]
    [(= profile 7) "views"]
    [(= profile 8) "cleanup"]
    [(= profile 9) "enums"]
    [(= profile 10) "traps"]
    [(= profile 11) "generic"]
    [(= profile profile-fill) "fill"]
    [else "neg"]))

(define (generate-state [seed : i64] [profile : i64]) : GenState
  (if (>= profile profile-neg)
    (generate-negative seed (= profile profile-neg))
    (let
      [g : GenState (gen-init seed)]
      (cond
        [(= profile 0) (emit-profile-arith (&mut g))]
        [(= profile 1) (emit-profile-loops (&mut g))]
        [(= profile 2) (emit-profile-borrow (&mut g))]
        [(= profile 3) (emit-profile-arena (&mut g))]
        [(= profile 4) (emit-profile-spmd (&mut g))]
        [(= profile 5) (emit-profile-mixed (&mut g) (= (% (/ seed 6) 2) 0))]
        [(= profile 6) (emit-profile-closures (&mut g))]
        [(= profile 7) (emit-profile-views (&mut g))]
        [(= profile 8) (emit-profile-cleanup (&mut g))]
        [(= profile 9) (emit-profile-enums (&mut g))]
        [(= profile 10) (emit-profile-traps (&mut g))]
        [(= profile profile-fill) (emit-profile-fill (&mut g))]
        [else (emit-profile-generic (&mut g))])
      (when
        (= (string.string-length (& g.label)) 0)
        (set! g.label (profile-name profile)))
      g)))

(define (generate-program [seed : i64] [profile : i64]) : String
  (let
    [g : GenState (generate-state seed profile)]
    (gen-render (& g))))

(define (expect-name [expect : i64]) : String
  (cond
    [(= expect expect-trap) "trap"]
    [(= expect expect-reject) "reject"]
    [else "run"]))

(define (is-decimal-int? [text : (& text str)]) : bool
  (let
    [len : i64 (string.string-length text)]
    [i : i64 0]
    [ok : bool (and (> len 0) (<= len 12))]
    (while (and ok (< i len))
      (let
        [c : i64 (cast (string.string-ref text i) : i64)]
        (set! ok (and (>= c 48) (<= c 57)))
        (+= i 1)))
    ok))

(define (usage) : i64
  (io.print-error
    "usage:\n  diff-fuzzer <seed> [--mode <auto|arith|loops|borrow|arena|spmd|mixed|closures|views|cleanup|enums|traps|generic|fill|neg|neg-control>]\n  diff-fuzzer --batch <seed-start> <count> <out-dir> [classic|valid|fill|neg|all]\n")
  2)

(define (write-text [path : (& path str)] [text : (& text str)]) : unit
  (io.write-file path (byte_buf.str-as-bytes text)))

(define (run-batch
  [seed-start : i64]
  [count : i64]
  [out-dir : String]
  [campaign : (& campaign str)]) : i64
  (let
    [manifest : text_buf.TextBuf (text_buf.empty)]
    [i : i64 0]
    (while (< i count)
      (let
        [seed : i64 (+ seed-start i)]
        [profile : i64 (profile-for-campaign seed campaign)]
        [has-arena : i64
          (if (or (= profile 3) (= profile 5))
            1
            0)]
        [has-spmd : i64
          (if (or (= profile 4) (and (= profile 5) (= (% (/ seed 6) 2) 0)))
            1
            0)]
        [g : GenState (generate-state seed profile)]
        [src : String (gen-render (& g))]
        [stem : String
          (str_cat.str-cat
            (string.copy out-dir)
            "/seed_"
            (string.int->string seed))]
        [path : String (str_cat.str-cat (string.copy (& stem)) ".tl")]
        (write-text (& path) (& src))
        (when
          (= profile profile-neg)
          (let
            [control : String (generate-program seed profile-neg-control)]
            [cpath : String (str_cat.str-cat (string.copy (& stem)) ".ctl.tl")]
            (write-text (& cpath) (& control))))
        (text_buf.append!
          manifest
          (str_cat.str-cat
            (string.int->string seed)
            "\t"
            (string.copy (& g.label))
            "\t"
            (string.int->string has-arena)
            "\t"
            (string.int->string has-spmd)
            "\t"
            (expect-name g.expect)
            "\t"
            (string.copy (& g.codes))
            "\t"
            path
            "\n")))
      (+= i 1))
    (let
      [manifest-path : String (str_cat.str-cat out-dir "/manifest.tsv")]
      [rendered : String (text_buf.render manifest)]
      (write-text (& manifest-path) (& rendered)))
    0))

(define (main) : i64
  (let
    [argc : i64 (io.arg-count)]
    (cond
      [(or (= argc 5) (= argc 6))
        (let
          [flag : String (io.arg 1)]
          [start-s : String (io.arg 2)]
          [count-s : String (io.arg 3)]
          [out-dir : String (io.arg 4)]
          [campaign : String
            (if (= argc 6)
              (io.arg 5)
              "classic")]
          (if (and
            (string.eq (& flag) "--batch")
            (is-decimal-int? (& start-s))
            (is-decimal-int? (& count-s))
            (or
              (string.eq (& campaign) "classic")
              (string.eq (& campaign) "valid")
              (string.eq (& campaign) "fill")
              (string.eq (& campaign) "neg")
              (string.eq (& campaign) "all")))
            (run-batch
              (string.>int (& start-s))
              (string.>int (& count-s))
              out-dir
              (& campaign))
            (usage)))]
      [(= argc 2)
        (let
          [seed-s : String (io.arg 1)]
          (if (is-decimal-int? (& seed-s))
            (let
              [seed : i64 (string.>int (& seed-s))]
              [src : String
                (generate-program seed (profile-for-seed seed "auto"))]
              (io.print-format "{}" src)
              0)
            (usage)))]
      [(= argc 4)
        (let
          [seed-s : String (io.arg 1)]
          [flag : String (io.arg 2)]
          [mode : String (io.arg 3)]
          (if (and (string.eq (& flag) "--mode") (is-decimal-int? (& seed-s)))
            (let
              [seed : i64 (string.>int (& seed-s))]
              [src : String
                (generate-program seed (profile-for-seed seed (& mode)))]
              (io.print-format "{}" src)
              0)
            (usage)))]
      [else (usage)])))