;; soundness-fuzz - seeded, replayable typed ownership soundness generator.
;;
;; usage:
;;   soundness-fuzz <seed> [valid|invalid]
;;   soundness-fuzz --batch <seed-start> <count> <out-dir>
;;   soundness-fuzz --replay-choices <file> [valid|invalid|expect]
;;   soundness-fuzz --reduce <seed> <compiler> <stdlib-root> <out-dir>
;;                  [--max-candidates N] [--max-seconds S]
;;
;; Every seed yields a VALID program and an INVALID twin. Both come from one
;; generation pass: the twin is the valid program plus exactly one injected
;; snippet of a named violation class. Programs combine nested places
;; (structs, tuples, fixed arrays, Box, enums with payloads) with partial
;; moves, reinitialization, `&`/`&mut` borrows, `replace!`, implicit cleanup
;; owners (`with`, `let` discharge), `with-arena`, and control flow
;; (if/match/while/`while true` with break/continue/early return).
;;
;; The generator tracks, per tracked place, the checker's static state
;; (initialized, moved, maybe-moved) and the run-time value, and only emits an
;; operation the static state admits. The valid program prints
;; `out=<value> hits=<cleanup-sum>`, both computed by the generator's model.
(import arena)
(import stdlib.byte_buf)
(import cleanup)
(import conc)
(import gen)
(import place_cf)
(import borrow)
(import metamorphic)
(import stdlib.io)
(import reduce)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector i64) as ivec)

;; Static place states.
(define st-init : i64
  0)
(define st-moved : i64
  1)
(define st-maybe : i64
  2)

;; Operation kinds on a Box leaf.
(define k-read : i64
  0)
(define k-deref : i64
  1)
(define k-bump : i64
  2)
(define k-take : i64
  3)
(define k-reinit : i64
  4)
(define k-share2 : i64
  5)
(define k-mutb : i64
  6)
(define k-replace : i64
  7)
(define k-take-reinit : i64
  8)
(define k-swap : i64
  9)
(define k-take-either : i64
  16)
(define k-match-struct : i64
  17)
(define k-closure-peek : i64
  19)

;; Operation kinds on the enum leaf.
(define e-peek : i64
  10)
(define e-take : i64
  11)
(define e-set-full : i64
  12)
(define e-set-empty : i64
  13)
(define e-take-reinit : i64
  14)
(define e-replace : i64
  15)

;; Leaf-free operations.
(define c-with : i64
  20)
(define c-let : i64
  21)
(define c-with-ret : i64
  22)
(define c-ret : i64
  23)
(define c-arena : i64
  24)
(define c-ret-take : i64
  25)
(define c-transfer : i64
  26)
(define c-with-from-let : i64
  27)

;; Loop-body-only operations (use the loop counter `i`).
(define l-break-take : i64
  30)
(define l-cont : i64
  31)
(define l-ret : i64
  32)
(define l-with-cont : i64
  33)
(define l-with-break : i64
  34)

;; Control signals returned by `apply-op!`.
(define sig-none : i64
  0)
(define sig-continue : i64
  1)
(define sig-break : i64
  2)
(define sig-return : i64
  3)
(define violation-class-count : i64
  20)

;; Per-scenario model: static state and run-time value of every tracked leaf.
;; Leaves [0, nbox) are Box places; leaf `nbox` is the enum local when present.
(defstruct Model
  (stat (Array i64 6))
  (vals (Array i64 6))
  (nval (Array i64 6))
  (full (Array i64 6))
  (acc i64)
  (hits i64)
  (live bool)
  (done bool)
  (ret i64))

(defstruct Scen
  (shape i64)
  (nbox i64)
  (has-enum bool)
  (k i64))

;; Recorded loop body, replayed by the model once per executed iteration.
(defstruct Body
  (kinds (Array i64 6))
  (leaves (Array i64 6))
  (as (Array i64 6))
  (bs (Array i64 6))
  (len i64))

;; ---------------------------------------------------------------------------
;; Places
(define (leaf-path [sc : Scen] [leaf : i64]) : String
  (cond
    [(and sc.has-enum (= leaf sc.nbox)) "e"]
    [(= sc.shape 0) "o"]
    [(= sc.shape 1) "o.bx"]
    [(= sc.shape 2)
      (cond
        [(= leaf 0) "o.inner.bx"]
        [(= leaf 1) "(tuple-ref o.tp 1)"]
        [(= leaf 2) "(array-ref o.arr 0)"]
        [else "(array-ref o.arr 1)"])]
    [(= sc.shape 3)
      (if (= leaf 0)
        "(tuple-ref o 1).bx"
        "(tuple-ref o 2)")]
    [else
      (if (= leaf 0)
        "(array-ref o 0).bx"
        "(array-ref o 1).bx")]))

;; The `Inner` place that owns leaf 0, or "" when the shape has none.
(define (inner-path [sc : Scen]) : String
  (cond
    [(= sc.shape 1) "o"]
    [(= sc.shape 2) "o.inner"]
    [(= sc.shape 3) "(tuple-ref o 1)"]
    [(= sc.shape 4) "(array-ref o 0)"]
    [else ""]))

;; The constant `tag` of the `Inner` that owns leaf 0 (never mutated).
(define (inner-tag [shape : i64]) : i64
  (if (or (= shape 2) (= shape 3))
    2
    1))

(define (shape-box-count [shape : i64]) : i64
  (cond [(= shape 0) 1] [(= shape 1) 1] [(= shape 2) 4] [else 2]))

(define (shape-decl [sc : Scen] [m : (&mut m Model)]) : String
  (let
    [v0 : i64 (array-ref m.vals 0)]
    [v1 : i64 (array-ref m.vals 1)]
    [v2 : i64 (array-ref m.vals 2)]
    [v3 : i64 (array-ref m.vals 3)]
    (cond
      [(= sc.shape 0)
        (str_cat.str-cat "[o : (Box i64) (box " (gen.num v0) ")]")]
      [(= sc.shape 1)
        (str_cat.str-cat "[o : Inner (Inner 1 (box " (gen.num v0) "))]")]
      [(= sc.shape 2)
        (str_cat.str-cat
          "[o : Outer (Outer 1 (Inner 2 (box "
          (gen.num v0)
          ")) (tuple 4 (box "
          (gen.num v1)
          ")) (array (box "
          (gen.num v2)
          ") (box "
          (gen.num v3)
          ")))]")]
      [(= sc.shape 3)
        (str_cat.str-cat
          "[o : (Tuple i64 Inner (Box i64)) (tuple 1 (Inner 2 (box "
          (gen.num v0)
          ")) (box "
          (gen.num v1)
          "))]")]
      [else
        (str_cat.str-cat
          "[o : (Array Inner 2) (array (Inner 1 (box "
          (gen.num v0)
          ")) (Inner 2 (box "
          (gen.num v1)
          ")))]")])))

(define (enum-leaf? [sc : Scen] [leaf : i64]) : bool
  (and sc.has-enum (= leaf sc.nbox)))

(define (leaf-count [sc : Scen]) : i64
  (if sc.has-enum
    (+ sc.nbox 1)
    sc.nbox))

;; ---------------------------------------------------------------------------
;; Model
(define (new-model) : Model
  (Model
    (make-array i64 6)
    (make-array i64 6)
    (make-array i64 6)
    (make-array i64 6)
    0
    0
    true
    false
    0))

(define (m-acc! [m : (&mut m Model)] [x : i64]) : unit
  (when m.live (set! m.acc (gen.mix m.acc x))))

(define (m-hit! [m : (&mut m Model)] [x : i64]) : unit
  (when m.live (set! m.hits (+ m.hits x))))

(define (m-return! [m : (&mut m Model)] [value : i64]) : unit
  (when m.live (set! m.ret value) (set! m.done true) (set! m.live false)))

(define (m-val [m : (&mut m Model)] [leaf : i64]) : i64
  (array-ref m.vals leaf))

(define (m-set-val! [m : (&mut m Model)] [leaf : i64] [v : i64]) : unit
  (when m.live (set! (array-ref m.vals leaf) v)))

(define (m-enum-value [m : (&mut m Model)] [leaf : i64]) : i64
  (if (= (array-ref m.full leaf) 1)
    (+ (array-ref m.vals leaf) (array-ref m.nval leaf))
    7))

(define (m-set-full! [m : (&mut m Model)] [leaf : i64] [a : i64] [b : i64]) : unit
  (when
    m.live
    (set! (array-ref m.full leaf) 1)
    (set! (array-ref m.vals leaf) a)
    (set! (array-ref m.nval leaf) b)))

(define (join-state [a : i64] [b : i64]) : i64
  (if (= a b)
    a
    st-maybe))

;; Is `kind` admitted on `leaf` by the static state? `in-loop` forbids
;; operations that change the static state, so the loop body stays invariant.
(define (op-ok?
  [m : (&mut m Model)]
  [sc : Scen]
  [kind : i64]
  [leaf : i64]
  [in-loop : bool]) : bool
  (let
    [is-enum : bool (enum-leaf? sc leaf)]
    [is-box : bool (< leaf sc.nbox)]
    [st : i64 (array-ref m.stat leaf)]
    (cond
      [(or
          (= kind k-read)
          (= kind k-deref)
          (= kind k-bump)
          (= kind k-share2)
          (= kind k-replace)
          (= kind k-swap)
          (= kind k-take-reinit))
        (and is-box (= st st-init))]
      ;; A whole register-resident local admits `&mut` only as a call
      ;; argument (SPEC 3.10), so a let-bound `&mut` needs a projected place.
      [(= kind k-mutb) (and is-box (= st st-init) (!= sc.shape 0))]
      [(= kind k-take) (and is-box (= st st-init) (not in-loop))]
      [(= kind k-take-either)
        (and
          is-box
          (>= sc.nbox 2)
          (= st st-init)
          (= (array-ref m.stat (% (+ leaf 1) sc.nbox)) st-init)
          (not in-loop))]
      [(= kind k-match-struct)
        (and is-box (= leaf 0) (!= sc.shape 0) (= st st-init) (not in-loop))]
      [(or (= kind k-closure-peek) (= kind c-ret-take))
        (and is-box (= st st-init))]
      [(= kind e-replace) (and is-enum (= st st-init))]
      [(= kind k-reinit) (and is-box (not in-loop))]
      [(or (= kind e-peek) (= kind e-take-reinit)) (and is-enum (= st st-init))]
      [(= kind e-take) (and is-enum (= st st-init) (not in-loop))]
      [(or (= kind e-set-full) (= kind e-set-empty))
        (and is-enum (not in-loop))]
      [(= kind l-break-take) (and in-loop is-box (= st st-init))]
      [(or
          (= kind l-cont)
          (= kind l-ret)
          (= kind l-with-cont)
          (= kind l-with-break))
        in-loop]
      [else true])))

;; Apply one operation to the model: static effect always, value effect only
;; on the executed path. `i` is the loop counter for loop-only operations.
(define (apply-op!
  [m : (&mut m Model)]
  [sc : Scen]
  [kind : i64]
  [leaf : i64]
  [a : i64]
  [b : i64]
  [i : i64]) : i64
  (let
    [sig : i64 sig-none]
    (cond
      [(or (= kind k-read) (= kind k-deref)) (m-acc! m (m-val m leaf))]
      [(= kind k-bump) (m-set-val! m leaf (+ (m-val m leaf) a))]
      [(= kind k-take)
        (m-acc! m (m-val m leaf))
        (set! (array-ref m.stat leaf) st-moved)]
      [(= kind k-reinit)
        (m-set-val! m leaf a)
        (set! (array-ref m.stat leaf) st-init)]
      [(= kind k-share2) (m-acc! m (* 2 (m-val m leaf)))]
      [(= kind k-mutb)
        (m-set-val! m leaf (+ (m-val m leaf) a))
        (m-acc! m (m-val m leaf))]
      [(or (= kind k-replace) (= kind k-take-reinit) (= kind k-swap))
        (m-acc! m (m-val m leaf))
        (m-set-val! m leaf a)]
      [(= kind k-take-either)
        (let
          [other : i64 (% (+ leaf 1) sc.nbox)]
          (m-acc!
            m
            (m-val
              m
              (if (< sc.k b)
                leaf
                other)))
          (set! (array-ref m.stat leaf) st-moved)
          (set! (array-ref m.stat other) st-moved))]
      [(= kind k-match-struct)
        (m-acc! m (+ (inner-tag sc.shape) (m-val m leaf)))
        (set! (array-ref m.stat leaf) st-moved)]
      [(= kind k-closure-peek) (m-acc! m (m-val m leaf))]
      [(= kind e-replace)
        (m-acc! m (m-enum-value m leaf))
        (when m.live (set! (array-ref m.full leaf) 0))]
      [(= kind c-ret-take)
        (when
          (< sc.k b)
          (when m.live (set! sig sig-return))
          (m-return! m (gen.mix m.acc (m-val m leaf))))]
      [(or (= kind c-transfer) (= kind c-with-from-let))
        (m-acc! m a)
        (m-hit! m a)]
      [(= kind l-with-break)
        (m-hit! m b)
        (if (= i a)
          (when m.live (set! sig sig-break))
          (m-acc! m b))]
      [(= kind e-peek) (m-acc! m (m-enum-value m leaf))]
      [(= kind e-take)
        (m-acc! m (m-enum-value m leaf))
        (set! (array-ref m.stat leaf) st-moved)]
      [(= kind e-set-full)
        (m-set-full! m leaf a b)
        (set! (array-ref m.stat leaf) st-init)]
      [(= kind e-set-empty)
        (when m.live (set! (array-ref m.full leaf) 0))
        (set! (array-ref m.stat leaf) st-init)]
      [(= kind e-take-reinit)
        (m-acc! m (m-enum-value m leaf))
        (m-set-full! m leaf a b)]
      [(or (= kind c-with) (= kind c-let))
        (m-acc! m a)
        (m-hit! m a)]
      [(= kind c-arena) (m-acc! m (+ a b))]
      [(= kind c-with-ret)
        (m-hit! m a)
        (when
          (< sc.k b)
          (when m.live (set! sig sig-return))
          (m-return! m (gen.mix m.acc a)))]
      [(= kind c-ret)
        (when
          (< sc.k b)
          (when m.live (set! sig sig-return))
          (m-return! m (gen.mix m.acc 1)))]
      [(= kind l-break-take)
        (when
          (= i a)
          (m-acc! m (m-val m leaf))
          (when m.live (set! sig sig-break)))]
      [(= kind l-cont) (when (and (= i a) m.live) (set! sig sig-continue))]
      [(= kind l-ret)
        (when
          (= i a)
          (when m.live (set! sig sig-return))
          (m-return! m (gen.mix m.acc 5)))]
      [(= kind l-with-cont)
        (m-hit! m b)
        (if (= i a)
          (when m.live (set! sig sig-continue))
          (m-acc! m b))]
      [else unit])
    sig))

;; ---------------------------------------------------------------------------
;; Rendering
(define (render-op
  [g : (&mut g gen.GenState)]
  [sc : Scen]
  [kind : i64]
  [leaf : i64]
  [a : i64]
  [b : i64]) : String
  (let
    [p : String (leaf-path sc leaf)]
    (cond
      [(= kind k-read)
        (str_cat.str-cat "(set! acc (mix acc (peek (& " p "))))")]
      [(= kind k-deref) (str_cat.str-cat "(set! acc (mix acc (deref " p ")))")]
      [(= kind k-bump) (str_cat.str-cat "(bump (&mut " p ") " (gen.num a) ")")]
      [(= kind k-take) (str_cat.str-cat "(set! acc (mix acc (take " p ")))")]
      [(= kind k-reinit) (str_cat.str-cat "(set! " p " (box " (gen.num a) "))")]
      [(= kind k-share2)
        (let
          [p2 : String (leaf-path sc leaf)]
          (str_cat.str-cat
            "(let [r1 (& "
            p
            ")] [r2 (& "
            p2
            ")] (set! acc (mix acc (+ (peek r1) (peek r2)))))"))]
      [(= kind k-mutb)
        (str_cat.str-cat
          "(let [m1 (&mut "
          p
          ")] (bump m1 "
          (gen.num a)
          ") (set! acc (mix acc (peek m1))))")]
      [(= kind k-replace)
        (str_cat.str-cat
          "(set! acc (mix acc (take (replace! "
          p
          " (box "
          (gen.num a)
          ")))))")]
      [(= kind k-take-reinit)
        (let
          [p2 : String (leaf-path sc leaf)]
          (str_cat.str-cat
            "(set! acc (mix acc (take "
            p
            "))) (set! "
            p2
            " (box "
            (gen.num a)
            "))"))]
      [(= kind k-swap)
        (str_cat.str-cat
          "(set! acc (mix acc (swap-in (&mut "
          p
          ") "
          (gen.num a)
          ")))")]
      [(= kind k-take-either)
        (str_cat.str-cat
          "(set! acc (mix acc (take (if (< k "
          (gen.num b)
          ") "
          p
          " "
          (leaf-path sc (% (+ leaf 1) sc.nbox))
          "))))")]
      [(= kind k-match-struct)
        (str_cat.str-cat
          "(match "
          (inner-path sc)
          " [(Inner t b) (set! acc (mix acc (+ t (take b))))])")]
      [(= kind k-closure-peek)
        (str_cat.str-cat
          "(let [r1 (& "
          p
          ")] [f (lambda () : i64 (peek r1))] (set! acc (mix acc (f))))")]
      [(= kind e-replace)
        (str_cat.str-cat
          "(set! acc (mix acc (match (replace! "
          p
          " Empty) [(Full b n) (+ (take b) n)] [(Empty) 7])))")]
      [(= kind c-ret-take)
        (str_cat.str-cat
          "(when (< k "
          (gen.num b)
          ") (return (mix acc (take "
          p
          "))))")]
      [(= kind c-transfer)
        (str_cat.str-cat
          "(let [q : Res (Res "
          (gen.num a)
          ")] (set! acc (mix acc (consume-res q))))")]
      [(= kind c-with-from-let)
        (let
          [r : String (gen.fresh-name! g "r")]
          [r2 : String (string.copy (& r))]
          (str_cat.str-cat
            "(let [q : Res (Res "
            (gen.num a)
            ")] (with (["
            r
            " q drop-res]) (set! acc (mix acc (read-res (& "
            r2
            "))))))"))]
      [(= kind l-with-break)
        (let
          [r : String (gen.fresh-name! g "r")]
          [r2 : String (string.copy (& r))]
          (str_cat.str-cat
            "(with (["
            r
            " (Res "
            (gen.num b)
            ") drop-res]) (when (= i "
            (gen.num a)
            ") (break)) (set! acc (mix acc (read-res (& "
            r2
            ")))))"))]
      [(= kind e-peek)
        (str_cat.str-cat
          "(set! acc (mix acc (match (& "
          p
          ") [(Full b n) (+ (deref b) n)] [(Empty) 7])))")]
      [(= kind e-take)
        (str_cat.str-cat
          "(set! acc (mix acc (match "
          p
          " [(Full b n) (+ (take b) n)] [(Empty) 7])))")]
      [(= kind e-set-full)
        (str_cat.str-cat
          "(set! "
          p
          " (Full (box "
          (gen.num a)
          ") "
          (gen.num b)
          "))")]
      [(= kind e-set-empty) (str_cat.str-cat "(set! " p " Empty)")]
      [(= kind e-take-reinit)
        (let
          [p2 : String (leaf-path sc leaf)]
          (str_cat.str-cat
            "(set! acc (mix acc (match "
            p
            " [(Full b n) (+ (take b) n)] [(Empty) 7]))) (set! "
            p2
            " (Full (box "
            (gen.num a)
            ") "
            (gen.num b)
            "))"))]
      [(= kind c-with)
        (let
          [r : String (gen.fresh-name! g "r")]
          [r2 : String (string.copy (& r))]
          (str_cat.str-cat
            "(with (["
            r
            " (Res "
            (gen.num a)
            ") drop-res]) (set! acc (mix acc (read-res (& "
            r2
            ")))))"))]
      [(= kind c-let)
        (let
          [r : String (gen.fresh-name! g "q")]
          [r2 : String (string.copy (& r))]
          [r3 : String (string.copy (& r))]
          (str_cat.str-cat
            "(let ["
            r
            " : Res (Res "
            (gen.num a)
            ")] (set! acc (mix acc (read-res (& "
            r2
            ")))) (drop-res "
            r3
            "))"))]
      [(= kind c-arena)
        (str_cat.str-cat
          "(with-arena ar (let [t : (Box i64) (box "
          (gen.num a)
          ")] [u : Inner (Inner 1 (box "
          (gen.num b)
          "))] (set! acc (mix acc (+ (deref t) (take u.bx))))))")]
      [(= kind c-with-ret)
        (let
          [r : String (gen.fresh-name! g "r")]
          [r2 : String (string.copy (& r))]
          (str_cat.str-cat
            "(with (["
            r
            " (Res "
            (gen.num a)
            ") drop-res]) (when (< k "
            (gen.num b)
            ") (return (mix acc (read-res (& "
            r2
            "))))))"))]
      [(= kind c-ret)
        (str_cat.str-cat "(when (< k " (gen.num b) ") (return (mix acc 1)))")]
      [(= kind l-break-take)
        (str_cat.str-cat
          "(when (= i "
          (gen.num a)
          ") (set! acc (mix acc (take "
          p
          "))) (break))")]
      [(= kind l-cont)
        (str_cat.str-cat "(when (= i " (gen.num a) ") (continue))")]
      [(= kind l-ret)
        (str_cat.str-cat "(when (= i " (gen.num a) ") (return (mix acc 5)))")]
      [else
        (let
          [r : String (gen.fresh-name! g "r")]
          [r2 : String (string.copy (& r))]
          (str_cat.str-cat
            "(with (["
            r
            " (Res "
            (gen.num b)
            ") drop-res]) (when (= i "
            (gen.num a)
            ") (continue)) (set! acc (mix acc (read-res (& "
            r2
            ")))))"))])))

;; ---------------------------------------------------------------------------
;; Operation choice
(define (pick-kind! [g : (&mut g gen.GenState)] [in-loop : bool]) : i64
  (if in-loop
    (let
      [r : i64 (gen.gen-range! g 0 21)]
      (cond
        [(= r 17) k-closure-peek]
        [(= r 18) e-replace]
        [(= r 19) c-ret-take]
        [(= r 20) l-with-break]
        [(= r 0) k-read]
        [(= r 1) k-deref]
        [(= r 2) k-bump]
        [(= r 3) k-share2]
        [(= r 4) k-mutb]
        [(= r 5) k-replace]
        [(= r 6) k-take-reinit]
        [(= r 7) k-swap]
        [(= r 8) e-peek]
        [(= r 9) e-take-reinit]
        [(= r 10) c-with]
        [(= r 11) c-let]
        [(= r 12) l-break-take]
        [(= r 13) l-cont]
        [(= r 14) l-ret]
        [(= r 15) l-with-cont]
        [else c-arena]))
    (let
      [r : i64 (gen.gen-range! g 0 32)]
      (cond
        [(= r 24) k-take-either]
        [(= r 25) k-match-struct]
        [(= r 26) k-mutb]
        [(= r 27) k-closure-peek]
        [(= r 28) e-replace]
        [(= r 29) c-ret-take]
        [(= r 30) c-transfer]
        [(= r 31) c-with-from-let]
        [(= r 0) k-read]
        [(= r 1) k-deref]
        [(= r 2) k-bump]
        [(or (= r 3) (= r 4)) k-take]
        [(or (= r 5) (= r 6)) k-reinit]
        [(= r 7) k-share2]
        [(= r 8) k-mutb]
        [(= r 9) k-replace]
        [(= r 10) k-swap]
        [(= r 11) e-peek]
        [(= r 12) e-take]
        [(= r 13) e-set-full]
        [(= r 14) e-set-empty]
        [(= r 15) c-with]
        [(= r 16) c-let]
        [(= r 17) c-arena]
        [(= r 18) c-with-ret]
        [(= r 19) c-ret]
        [(= r 20) k-take-reinit]
        [(= r 21) e-take-reinit]
        [else k-take]))))

;; Choose an admitted operation. Returns kind; writes leaf/a/b into `out`.
(define (choose-op!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [sc : Scen]
  [in-loop : bool]
  [out : (&mut out (Array i64 4))]) : i64
  (let
    [tries : i64 0]
    [kind : i64 c-with]
    [leaf : i64 0]
    [found : bool false]
    (while (and (not found) (< tries 16))
      (set! kind (pick-kind! g in-loop))
      (set! leaf (gen.gen-range! g 0 (leaf-count sc)))
      (set! found (op-ok? m sc kind leaf in-loop))
      (+= tries 1))
    (unless found (set! kind c-with) (set! leaf 0))
    (set! (array-ref out 0) leaf)
    (set!
      (array-ref out 1)
      (if (or
        (= kind l-break-take)
        (= kind l-cont)
        (= kind l-ret)
        (= kind l-with-cont)
        (= kind l-with-break))
        (gen.gen-range! g 1 6)
        (gen.gen-range! g 1 40)))
    (set!
      (array-ref out 2)
      (cond
        [(or (= kind c-ret) (= kind c-with-ret) (= kind c-ret-take))
          (gen.gen-range! g 0 4)]
        [(= kind k-take-either) (gen.gen-range! g 0 10)]
        [else (gen.gen-range! g 1 30)]))
    kind))

(define (gen-simple!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [sc : Scen]
  [indent : (& indent str)]) : unit
  (let
    [args : (Array i64 4) (make-array i64 4)]
    [kind : i64 (choose-op! g m sc false (&mut args))]
    [leaf : i64 (array-ref args 0)]
    [a : i64 (array-ref args 1)]
    [b : i64 (array-ref args 2)]
    [text : String (render-op g sc kind leaf a b)]
    (gen.emit! g (str_cat.str-cat (string.copy indent) text))
    (apply-op! m sc kind leaf a b 0)
    unit))

;; Loop: the body only uses state-preserving operations, recorded and then
;; replayed by the model once per executed iteration.
(define (gen-loop!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [sc : Scen]
  [indent : (& indent str)]) : unit
  (let
    [n : i64 (gen.gen-range! g 2 7)]
    [c : i64 (gen.gen-range! g 0 (+ n 1))]
    [d : i64 (gen.gen-range! g 1 (+ n 3))]
    [form : i64 (gen.gen-range! g 0 2)]
    [nbody : i64 (gen.gen-range! g 1 5)]
    [body : Body
      (Body
        (make-array i64 6)
        (make-array i64 6)
        (make-array i64 6)
        (make-array i64 6)
        0)]
    [args : (Array i64 4) (make-array i64 4)]
    [breaks : (Array i64 6) (make-array i64 6)]
    [pad : String (str_cat.str-cat (string.copy indent) "  ")]
    (gen.emit! g (str_cat.str-cat (string.copy indent) "(let [i : i64 0]"))
    (if (= form 0)
      (gen.emit!
        g
        (str_cat.str-cat (string.copy indent) " (while (< i " (gen.num n) ")"))
      (gen.emit! g (str_cat.str-cat (string.copy indent) " (while true")))
    (gen.emit! g (str_cat.str-cat (string.copy (& pad)) "(+= i 1)"))
    (when
      (= form 1)
      (gen.emit!
        g
        (str_cat.str-cat
          (string.copy (& pad))
          "(when (> i "
          (gen.num n)
          ") (break))")))
    (gen.emit!
      g
      (str_cat.str-cat
        (string.copy (& pad))
        "(when (= i "
        (gen.num c)
        ") (continue))"))
    (while (< body.len nbody)
      (let
        [kind : i64 (choose-op! g m sc true (&mut args))]
        [slot : i64 body.len]
        (set! (array-ref body.kinds slot) kind)
        (set! (array-ref body.leaves slot) (array-ref args 0))
        (set! (array-ref body.as slot) (array-ref args 1))
        (set! (array-ref body.bs slot) (array-ref args 2))
        (when
          (= kind l-break-take)
          (set! (array-ref breaks (array-ref args 0)) 1))
        (gen.emit!
          g
          (str_cat.str-cat
            (string.copy (& pad))
            (render-op
              g
              sc
              kind
              (array-ref args 0)
              (array-ref args 1)
              (array-ref args 2))))
        (set! body.len (+ body.len 1))))
    (gen.emit!
      g
      (str_cat.str-cat
        (string.copy (& pad))
        "(when (= i "
        (gen.num d)
        ") (break))))"))
    ;; Replay the executed iterations.
    (let
      [i : i64 0]
      [running : bool m.live]
      (while running
        (if (= form 0)
          (if (< i n)
            (+= i 1)
            (set! running false))
          (begin
            (+= i 1)
            (when (> i n) (set! running false))))
        (when
          (and running (!= i c))
          (let
            [sig : i64 sig-none]
            [j : i64 0]
            (while (and (= sig sig-none) (< j body.len))
              (set!
                sig
                (apply-op!
                  m
                  sc
                  (array-ref body.kinds j)
                  (array-ref body.leaves j)
                  (array-ref body.as j)
                  (array-ref body.bs j)
                  i))
              (+= j 1))
            (cond
              [(or (= sig sig-return) (= sig sig-break)) (set! running false)]
              [(= sig sig-continue) unit]
              [else (when (= i d) (set! running false))])))))
    ;; A break path may have moved a leaf: it is maybe-moved after the loop.
    (let
      [leaf : i64 0]
      (while (< leaf 6)
        (when
          (and
            (= (array-ref breaks leaf) 1)
            (= (array-ref m.stat leaf) st-init))
          (set! (array-ref m.stat leaf) st-maybe))
        (+= leaf 1)))
    unit))

(define (gen-arm-item!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [sc : Scen]
  [indent : (& indent str)]) : unit
  (if (< (gen.gen-range! g 0 4) 1)
    (gen-loop! g m sc indent)
    (gen-simple! g m sc indent)))

(define (gen-arm!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [sc : Scen]
  [indent : (& indent str)]
  [close : (& close str)]) : unit
  (let
    [n : i64 (gen.gen-range! g 0 3)]
    [j : i64 0]
    (while (< j n)
      (gen-arm-item! g m sc indent)
      (+= j 1))
    (gen.emit!
      g
      (str_cat.str-cat (string.copy indent) "unit" (string.copy close)))))

(define (join-into! [m : (&mut m Model)] [a : (& a Model)] [b : (& b Model)]) : unit
  (let
    [leaf : i64 0]
    (while (< leaf 6)
      (set!
        (array-ref m.stat leaf)
        (join-state (array-ref a.stat leaf) (array-ref b.stat leaf)))
      (+= leaf 1))))

(define (copy-values! [m : (&mut m Model)] [src : (& src Model)]) : unit
  (let
    [leaf : i64 0]
    (while (< leaf 6)
      (set! (array-ref m.vals leaf) (array-ref src.vals leaf))
      (set! (array-ref m.nval leaf) (array-ref src.nval leaf))
      (set! (array-ref m.full leaf) (array-ref src.full leaf))
      (+= leaf 1))
    (set! m.acc src.acc)
    (set! m.hits src.hits)
    (set! m.live src.live)
    (set! m.done src.done)
    (set! m.ret src.ret)))

;; if / match over the scenario parameter; every arm starts from the same
;; state and the static states join afterwards.
(define (gen-branch!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [sc : Scen]
  [use-match : bool]) : unit
  (let
    [narms : i64
      (if use-match
        3
        2)]
    [c : i64 (gen.gen-range! g 0 10)]
    [taken : i64
      (if use-match
        (% sc.k 3)
        (if (< sc.k c)
          0
          1))]
    [arms : (Array Model 3) (array (deref m) (deref m) (deref m))]
    [j : i64 0]
    (if use-match
      (gen.emit! g "    (match (% k 3)")
      (gen.emit! g (str_cat.str-cat "    (if (< k " (gen.num c) ")")))
    (while (< j narms)
      (set! (array-ref arms j).live (and m.live (= j taken)))
      (gen.emit!
        g
        (cond
          [(not use-match) "      (begin"]
          [(= j 0) "      [0"]
          [(= j 1) "      [1"]
          [else "      [_"]))
      (gen-arm!
        g
        (&mut (array-ref arms j))
        sc
        "        "
        (if use-match
          "]"
          ")"))
      (+= j 1))
    (gen.emit! g "      )")
    (copy-values! m (& (array-ref arms taken)))
    (join-into! m (& (array-ref arms 0)) (& (array-ref arms 1)))
    (when
      use-match
      (let
        [joined : Model (deref m)]
        (join-into! m (& joined) (& (array-ref arms 2)))))
    unit))

(define (gen-with-block!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [sc : Scen]) : unit
  (let
    [a : i64 (gen.gen-range! g 1 30)]
    [r : String (gen.fresh-name! g "w")]
    [r2 : String (string.copy (& r))]
    [entered : bool m.live]
    [n : i64 (gen.gen-range! g 1 4)]
    [j : i64 0]
    (gen.emit!
      g
      (str_cat.str-cat
        "    (with (["
        r
        " (Res "
        (gen.num a)
        ") drop-res]) (set! acc (mix acc (read-res (& "
        r2
        "))))"))
    (m-acc! m a)
    (while (< j n)
      (gen-arm-item! g m sc "      ")
      (+= j 1))
    (gen.emit! g "      )")
    ;; The cleanup runs on every exit, including an early return inside.
    (when entered (set! m.hits (+ m.hits a)))
    unit))

;; ---------------------------------------------------------------------------
;; Violations (invalid twin only)
(define (violation-name [class : i64]) : String
  (cond
    [(= class 0) "use-after-move"]
    [(= class 1) "move-while-borrowed"]
    [(= class 2) "mut-borrow-alias"]
    [(= class 3) "double-move-across-branch"]
    [(= class 4) "use-after-cleanup"]
    [(= class 5) "borrow-outlives-owner"]
    [(= class 6) "move-in-loop"]
    [(= class 7) "write-while-borrowed"]
    [(= class 8) "move-out-of-borrow"]
    [(= class 9) "cleanup-not-discharged"]
    [(= class 10) "cleanup-double"]
    [(= class 11) "enum-use-after-move"]
    [(= class 12) "partial-move-whole-use"]
    [(= class 13) "arena-escape"]
    [(= class 14) "mut-borrow-while-shared"]
    [(= class 15) "use-after-move-same-expr"]
    [(= class 16) "use-after-closure-capture"]
    [(= class 17) "use-after-move-through-if"]
    [(= class 18) "use-after-cleanup-transfer"]
    [else "use-after-tuple-destructure"]))

;; The error code the first diagnostic of the invalid twin must carry.
(define (violation-code [class : i64]) : String
  (cond
    [(or (= class 5) (= class 13)) "E0205"]
    [(or (= class 1) (= class 2) (= class 7) (= class 14)) "E0207"]
    [(or (= class 6) (= class 9) (= class 10)) "E0211"]
    [else "E0208"]))

(define (wrap-name [wrap : i64]) : String
  (cond
    [(= wrap 0) "plain"]
    [(= wrap 1) "if"]
    [(= wrap 2) "match"]
    [(= wrap 3) "while"]
    [else "with"]))

(define (violation-snippet
  [g : (&mut g gen.GenState)]
  [sc : Scen]
  [class : i64]) : String
  (let
    [leaf : i64 (gen.gen-range! g 0 sc.nbox)]
    [c : i64 (gen.gen-range! g 1 9)]
    [variant : i64 (gen.gen-range! g 0 2)]
    [p1 : String (leaf-path sc leaf)]
    [p2 : String (leaf-path sc leaf)]
    [p3 : String (leaf-path sc leaf)]
    [p4 : String (leaf-path sc leaf)]
    [pre : String (str_cat.str-cat "(set! " p1 " (box 1)) ")]
    [post : String (str_cat.str-cat " (set! " p4 " (box 2))")]
    [inner : String (inner-path sc)]
    (cond
      [(= class 0)
        (str_cat.str-cat
          pre
          "(set! acc (mix acc (take "
          p2
          "))) (set! acc (mix acc (peek (& "
          p3
          "))))"
          post)]
      [(= class 1)
        (str_cat.str-cat
          pre
          "(let [vr (& "
          p2
          ")] (set! acc (mix acc (take "
          p3
          "))) (set! acc (mix acc (peek vr))))"
          post)]
      [(= class 2)
        (if (and (= variant 1) (= sc.shape 2))
          "(set! o.inner (Inner 2 (box 1))) (let [vm (&mut o.inner)] [vr (& o.inner.bx)] (set! vm.tag 3) (set! acc (mix acc (peek vr))))"
          (str_cat.str-cat
            pre
            "(let [vm (&mut "
            p2
            ")] [vr (& "
            p3
            ")] (bump vm 1) (set! acc (mix acc (peek vr))))"))]
      [(= class 3)
        (if (= variant 0)
          (str_cat.str-cat
            pre
            "(if (< k "
            (gen.num c)
            ") (set! acc (mix acc (take "
            p2
            "))) unit) (set! acc (mix acc (take "
            p3
            ")))"
            post)
          (str_cat.str-cat
            pre
            "(let [vi : i64 0] (while (< vi 3) (+= vi 1) (when (= vi "
            (gen.num (% c 3))
            ") (set! acc (mix acc (take "
            p2
            "))) (break)))) (set! acc (mix acc (peek (& "
            p3
            "))))"
            post))]
      [(= class 4)
        "(let [vq : Res (Res 3)] (drop-res vq) (set! acc (mix acc (read-res (& vq)))))"]
      [(= class 5)
        (if (= variant 0)
          "(let [vr (let [vb : (Box i64) (box 4)] (& vb))] (set! acc (mix acc (peek vr))))"
          "(let [vr (with ([vq (Res 1) drop-res]) (& vq))] (set! acc (mix acc (read-res vr))))")]
      [(= class 6)
        (str_cat.str-cat
          pre
          (if (= variant 0)
            "(let [vi : i64 0] (while (< vi 2) (+= vi 1) (set! acc (mix acc (take "
            "(let [vi : i64 0] (while true (+= vi 1) (when (> vi 2) (break)) (set! acc (mix acc (take ")
          p2
          ")))))"
          post)]
      [(= class 7)
        (str_cat.str-cat
          pre
          "(let [vr (& "
          p2
          ")] (set! "
          p3
          " (box 2)) (set! acc (mix acc (peek vr))))")]
      [(= class 8)
        (str_cat.str-cat
          pre
          "(let [vm (&mut "
          p2
          ")] (set! acc (mix acc (take (deref vm)))))"
          post)]
      [(= class 9)
        "(let [vq : Res (Res 3)] (set! acc (mix acc (read-res (& vq)))))"]
      [(= class 10) "(with ([vq (Res 3) drop-res]) (drop-res vq))"]
      [(= class 11)
        "(let [vs : Slot (Full (box 2) 1)] (set! acc (mix acc (match vs [(Full b n) (take b)] [(Empty) 0]))) (set! acc (mix acc (match (& vs) [(Full b n) n] [(Empty) 0]))))"]
      [(and (= class 12) (> (string.string-length (& inner)) 0))
        (let
          [i2 : String (string.copy (& inner))]
          [i3 : String (string.copy (& inner))]
          (str_cat.str-cat
            "(set! "
            inner
            ".bx (box 1)) (set! acc (mix acc (take "
            i2
            ".bx))) (set! acc (mix acc (take-inner "
            i3
            ")))"
            " (set! "
            (inner-path sc)
            " (Inner 0 (box 0)))"))]
      [(= class 13)
        (str_cat.str-cat pre "(with-arena va (set! " p2 " (box 9)))")]
      [(= class 14)
        (str_cat.str-cat
          pre
          "(let [vr (& "
          p2
          ")] (bump (&mut "
          p3
          ") 1) (set! acc (mix acc (peek vr))))")]
      [(= class 15)
        (str_cat.str-cat
          pre
          "(set! acc (mix acc (+ (take "
          p2
          ") (peek (& "
          p3
          ")))))"
          post)]
      [(= class 16)
        (str_cat.str-cat
          pre
          "(let [vf (lambda () : i64 (take "
          p2
          "))] (set! acc (mix acc (peek (& "
          p3
          ")))) (set! acc (mix acc (vf))))"
          post)]
      [(= class 17)
        (str_cat.str-cat
          pre
          "(let [vb : (Box i64) (box 3)] (set! acc (mix acc (take (if (< k "
          (gen.num c)
          ") "
          p2
          " vb)))) (set! acc (mix acc (peek (& vb)))))"
          post)]
      [(= class 18)
        "(let [vq : Res (Res 3)] (set! acc (mix acc (consume-res vq))) (set! acc (mix acc (read-res (& vq)))))"]
      [else
        "(let [vt : (Tuple (Box i64) (Box i64)) (tuple (box 1) (box 2))] (match vt [(tuple va _) (set! acc (mix acc (take va)))]) (set! acc (mix acc (peek (& (tuple-ref vt 0))))))"])))

(define (emit-violation! [g : (&mut g gen.GenState)] [sc : Scen]) : unit
  ;; Let-bound `&mut` of a whole register-resident local is rejected for an
  ;; unrelated reason (SPEC 3.10); use a class that needs no such binding.
  (when
    (and (= sc.shape 0) (or (= g.viol-class 2) (= g.viol-class 8)))
    (set! g.viol-class 1))
  ;; Shape 0 has no `Inner`, so `violation-snippet` emits the tuple-destructure
  ;; snippet for class 12; label it as that class.
  (when (and (= sc.shape 0) (= g.viol-class 12)) (set! g.viol-class 19))
  ;; A closure captures its whole root by value, so a capture inside the
  ;; `while` wrapper is also a loop-carried move (E0211): a second violation.
  (when (and (= g.viol-class 16) (= g.viol-wrap 3)) (set! g.viol-wrap 0))
  (let
    [class : i64 g.viol-class]
    [wrap : i64 g.viol-wrap]
    [c : i64 (gen.gen-range! g 1 9)]
    [snip : String (violation-snippet g sc class)]
    (gen.emit-bad!
      g
      (cond
        [(= wrap 0) (str_cat.str-cat "    " snip)]
        [(= wrap 1)
          (str_cat.str-cat
            "    (if (< k "
            (gen.num c)
            ") (begin "
            snip
            " unit) unit)")]
        [(= wrap 2)
          (str_cat.str-cat "    (match (% k 2) [0 " snip " unit] [_ unit])")]
        [(= wrap 3)
          (str_cat.str-cat
            "    (let [vj : i64 0] (while (< vj 2) (+= vj 1) "
            snip
            "))")]
        [else (str_cat.str-cat "    (with ([vw (Res 1) drop-res]) " snip ")")]))))

;; ---------------------------------------------------------------------------
;; Programs
(define (emit-prelude! [g : (&mut g gen.GenState)]) : unit
  (gen.emit! g "(import stdlib.runtime)")
  (gen.emit! g "")
  (gen.emit! g "(extern (tl_arena_poison_enable) : unit)")
  (gen.emit! g "")
  (gen.emit! g "(define (write-str [s : (& s str)]) : unit")
  (gen.emit! g "  (let [len : i64 (runtime.string-length s)]")
  (gen.emit! g "    (unsafe (runtime.os-write 1 (string-data s) len))")
  (gen.emit! g "    unit))")
  (gen.emit! g "")
  (gen.emit! g "(define (report [out : i64] [hits : i64]) : unit")
  (gen.emit!
    g
    "  (let [s1 : String (runtime.int-to-string out)] [s2 : String (runtime.int-to-string hits)]")
  (gen.emit! g "    (write-str \"out=\")")
  (gen.emit! g "    (write-str (& s1))")
  (gen.emit! g "    (write-str \" hits=\")")
  (gen.emit! g "    (write-str (& s2))")
  (gen.emit! g "    (write-str \"\\n\")))")
  (gen.emit! g "")
  (gen.emit! g "(define cleanup-hits : i64 0)")
  (gen.emit! g "")
  (gen.emit! g "(define (drop-i64 [v : i64]) : unit")
  (gen.emit! g "  (set! cleanup-hits (+ cleanup-hits v))")
  (gen.emit! g "  unit)")
  (gen.emit! g "")
  (gen.emit!
    g
    "(defstruct Res (:cleanup drop-res) (v i64 (:cleanup drop-i64)))")
  (gen.emit! g "(defstruct Inner (tag i64) (bx (Box i64)))")
  (gen.emit!
    g
    "(defstruct Outer (id i64) (inner Inner) (tp (Tuple i64 (Box i64))) (arr (Array (Box i64) 2)))")
  (gen.emit! g "(defenum Slot (Empty) (Full (Box i64) i64))")
  (gen.emit! g "")
  (gen.emit!
    g
    "(define (mix [a : i64] [x : i64]) : i64 (bit-and (+ (* a 3) x) 1048575))")
  (gen.emit! g "(define (take [b : (Box i64)]) : i64 (deref b))")
  (gen.emit! g "(define (peek [b : (& (Box i64))]) : i64 (deref (deref b)))")
  (gen.emit! g "(define (bump [b : (&mut (Box i64))] [d : i64]) : unit")
  (gen.emit! g "  (set! (deref (deref b)) (+ (deref (deref b)) d)))")
  (gen.emit! g "(define (swap-in [b : (&mut (Box i64))] [d : i64]) : i64")
  (gen.emit! g "  (take (replace! (deref b) (box d))))")
  (gen.emit! g "(define (read-res [r : (& Res)]) : i64 r.v)")
  (gen.emit! g "(define (take-inner [x : Inner]) : i64 (+ x.tag (deref x.bx)))")
  (gen.emit!
    g
    "(define (consume-res [r : Res]) : i64 (let [v : i64 r.v] (drop-res r) v))")
  (gen.emit! g ""))

;; Emit scenario `index`; returns its model (result value and cleanup hits).
(define (gen-scenario! [g : (&mut g gen.GenState)] [index : i64] [k : i64]) : Model
  (let
    [shape : i64 (gen.gen-range! g 0 5)]
    [sc : Scen
      (Scen shape (shape-box-count shape) (< (gen.gen-range! g 0 3) 2) k)]
    [m : Model (new-model)]
    [nblocks : i64 (gen.gen-range! g 4 10)]
    [j : i64 0]
    (let
      [leaf : i64 0]
      (while (< leaf 6)
        (set! (array-ref m.vals leaf) (gen.gen-range! g 1 50))
        (set! (array-ref m.nval leaf) (gen.gen-range! g 1 20))
        (set! (array-ref m.full leaf) 1)
        (+= leaf 1)))
    (when
      (= index g.viol-scen)
      (set! g.viol-block (gen.gen-range! g 0 (+ nblocks 1))))
    (gen.emit!
      g
      (str_cat.str-cat "(define (sc" (gen.num index) " [k : i64]) : i64"))
    (gen.emit! g (str_cat.str-cat "  (let " (shape-decl sc (&mut m))))
    (when
      sc.has-enum
      (gen.emit!
        g
        (str_cat.str-cat
          "    [e : Slot (Full (box "
          (gen.num (array-ref m.vals sc.nbox))
          ") "
          (gen.num (array-ref m.nval sc.nbox))
          ")]")))
    (gen.emit! g "    [acc : i64 0]")
    (while (< j nblocks)
      (when
        (and (= index g.viol-scen) (= j g.viol-block))
        (emit-violation! g sc))
      (let
        [r : i64 (gen.gen-range! g 0 12)]
        (cond
          [(< r 2) (gen-branch! g (&mut m) sc false)]
          [(< r 3) (gen-branch! g (&mut m) sc true)]
          [(< r 5) (gen-loop! g (&mut m) sc "    ")]
          [(< r 6) (gen-with-block! g (&mut m) sc)]
          [else (gen-simple! g (&mut m) sc "    ")]))
      (+= j 1))
    (when
      (and (= index g.viol-scen) (= nblocks g.viol-block))
      (emit-violation! g sc))
    (gen.emit! g "    acc))")
    (gen.emit! g "")
    m))

;; Generates both programs; returns the expected stdout of the valid one.
(define (generate! [g : (&mut g gen.GenState)]) : String
  (let
    [nscen : i64 (gen.gen-range! g 2 5)]
    [ks : (Array i64 6) (make-array i64 6)]
    [out : i64 0]
    [hits : i64 0]
    [j : i64 0]
    (set! g.viol-scen (gen.gen-range! g 0 nscen))
    (set! g.viol-class (gen.gen-range! g 0 violation-class-count))
    (set! g.viol-wrap (gen.gen-range! g 0 5))
    (emit-prelude! g)
    (while (< j nscen)
      (let
        [k : i64 (gen.gen-range! g 0 10)]
        [m : Model (gen-scenario! g j k)]
        (set! (array-ref ks j) k)
        (set!
          out
          (gen.mix
            out
            (if m.done
              m.ret
              m.acc)))
        (set! hits (+ hits m.hits)))
      (+= j 1))
    (gen.emit! g "(define (main) : i64")
    (gen.emit! g "  (tl_arena_poison_enable)")
    (gen.emit! g "  (let [out : i64 0]")
    (set! j 0)
    (while (< j nscen)
      (gen.emit!
        g
        (str_cat.str-cat
          "    (set! out (mix out (sc"
          (gen.num j)
          " "
          (gen.num (array-ref ks j))
          ")))"))
      (+= j 1))
    (gen.emit! g "    (report out cleanup-hits)")
    (gen.emit! g "    0))")
    (str_cat.str-cat "out=" (gen.num out) " hits=" (gen.num hits))))

;; ---------------------------------------------------------------------------
;; Families
(define (core-case! [g : (&mut g gen.GenState)]) : gen.Case
  (let
    [expect : String (generate! g)]
    (gen.finish
      g
      (violation-name g.viol-class)
      (wrap-name g.viol-wrap)
      (violation-code g.viol-class)
      expect)))

;; Families with a generator. Seeds of any other family are refused, so a
;; seed never silently names a different program once its family lands.
(define (family-known? [family : i64]) : bool
  (and (>= family 0) (<= family 6)))

;; Every seed in [first, first + count) lies in one known family.
(define (seeds-known? [first : i64] [count : i64]) : bool
  (let
    [family : i64 (/ first gen.family-span)]
    (and
      (> count 0)
      (= family (/ (+ first (- count 1)) gen.family-span))
      (family-known? family))))

;; `g` is a fresh `gen-init` or `gen-replay` state for `seed`.
(define (generate-from [seed : i64] [g : gen.GenState]) : gen.Case
  (let
    [family : i64 (/ seed gen.family-span)]
    (cond
      [(= family 1) (place_cf.generate g)]
      [(= family 2) (borrow.generate g)]
      [(= family 3) (cleanup.generate g)]
      [(= family 4) (arena.generate g)]
      [(= family 5) (conc.generate g)]
      [(= family 6)
        ;; The core case of the same index, then the strategy draws of the
        ;; family seed's stream, recorded as one sequence.
        (gen.gen-reseed! (&mut g) (% seed gen.family-span))
        (let
          [core : gen.Case (core-case! (&mut g))]
          (gen.gen-reseed! (&mut g) seed)
          (metamorphic.generate core g))]
      [else (core-case! (&mut g))])))

(define (generate-case [seed : i64]) : gen.Case
  (generate-from seed (gen.gen-init seed)))

;; ---------------------------------------------------------------------------
;; CLI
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
    "usage:\n  soundness-fuzz <seed> [valid|invalid|expect]\n  soundness-fuzz --batch <seed-start> <count> <out-dir>\n  soundness-fuzz --replay-choices <file> [valid|invalid|expect]\n  soundness-fuzz --reduce <seed> <compiler> <stdlib-root> <out-dir> [--max-candidates N] [--max-seconds S]\n")
  2)

(define (write-text [path : String] [text : (& text str)]) : unit
  (io.write-file (& path) (byte_buf.str-as-bytes text)))

;; Writes seed_<n>.tl, seed_<n>_bad.tl and one manifest row per seed:
;; seed, violation class, wrapper, expected error code, expected out,
;; expected hits.
(define (run-batch [seed-start : i64] [count : i64] [out-dir : String]) : i64
  (let
    [manifest : text_buf.TextBuf (text_buf.empty)]
    [i : i64 0]
    (while (< i count)
      (let
        [seed : i64 (+ seed-start i)]
        [c : gen.Case (generate-case seed)]
        [stem : String
          (str_cat.str-cat (string.copy (& out-dir)) "/seed_" (gen.num seed))]
        (write-text (str_cat.str-cat (string.copy (& stem)) ".tl") (& c.good))
        (write-text
          (str_cat.str-cat (string.copy (& stem)) "_bad.tl")
          (& c.bad))
        (text_buf.append!
          manifest
          (str_cat.str-cat
            (gen.num seed)
            "\t"
            (string.copy (& c.class))
            "\t"
            (string.copy (& c.wrap))
            "\t"
            (string.copy (& c.code))
            "\t"
            (string.copy (& c.expect))
            "\n")))
      (+= i 1))
    (let
      [rendered : String (text_buf.render manifest)]
      (write-text (str_cat.str-cat out-dir "/manifest.tsv") (& rendered)))
    0))

(define (print-one [seed : i64] [what : (& what str)]) : i64
  (print-case (generate-case seed) what))

(define (print-case [c : gen.Case] [what : (& what str)]) : i64
  (begin
    (cond
      [(string.eq what "valid") (io.print-format "{}" c.good)]
      [(string.eq what "invalid") (io.print-format "{}" c.bad)]
      [else (io.print-format "{}\t{}\t{}\n" c.expect c.class c.wrap)])
    0))

;; ---------------------------------------------------------------------------
;; Reducer
(define (replay-case [seed : i64] [choices : ivec.Vec]) : gen.Case
  (generate-from seed (gen.gen-replay seed choices)))

;; Runs every mutation pass over the best draw sequence until a full round
;; keeps nothing or the budget is spent. Deletion and zeroing try blocks of
;; 8, 4, 2 and 1 draws from the end; halving and decrementing single draws.
(define (shrink! [r : (&mut r reduce.Reduction)] [o : (& o reduce.Oracle)]) : unit
  (let
    [progress : bool true]
    (while (and progress (not r.exhausted))
      (set! progress false)
      (let
        [pass : i64 0]
        (while (and (< pass reduce.pass-count) (not r.exhausted))
          (let
            [size : i64
              (if (< pass reduce.pass-halve)
                8
                1)]
            (while (and (>= size 1) (not r.exhausted))
              (let
                [i : i64 (- (ivec.len (& r.best.choices)) size)]
                (while (and (>= i 0) (not r.exhausted))
                  (when
                    (reduce.applicable? (& r.best.choices) pass i size)
                    (let
                      [cand : ivec.Vec
                        (reduce.mutate (& r.best.choices) pass i size)]
                      [c : gen.Case (replay-case r.seed cand)]
                      (when (reduce.offer! r o c) (set! progress true))))
                  (let
                    [last : i64 (- (ivec.len (& r.best.choices)) size)]
                    (set!
                      i
                      (if (< (- i 1) last)
                        (- i 1)
                        last)))))
              (set! size (/ size 2))))
          (+= pass 1))))))

(define (run-reduce
  [seed : i64]
  [o : reduce.Oracle]
  [out-dir : String]
  [max-tried : i64]
  [max-seconds : i64]) : i64
  (let
    [start : i64 (reduce.now-ms)]
    [orig : gen.Case (generate-case seed)]
    [good-verdict : String (reduce.valid-verdict (& o) (& orig))]
    [bad-verdict : String (reduce.invalid-verdict (& o) (& orig))]
    [valid-side : bool (not (string.eq (& good-verdict) "pass"))]
    [verdict : String
      (if valid-side
        good-verdict
        bad-verdict)]
    [target : String (reduce.class-key valid-side (& verdict) (& orig))]
    [again : String
      (reduce.class-key
        valid-side
        (& (reduce.side-verdict (& o) valid-side (& orig)))
        (& orig))]
    (cond
      [(and (not valid-side) (string.eq (& verdict) "rejected"))
        (io.print-error
          (str_cat.str-cat
            "soundness-fuzz: seed "
            (gen.num seed)
            " passes the oracle; nothing to reduce\n"))
        2]
      [(not (string.eq (& target) (& again)))
        (io.print-error
          (str_cat.str-cat
            "soundness-fuzz: nondeterministic: seed "
            (gen.num seed)
            " classified as `"
            target
            "`, then `"
            again
            "`\n"))
        1]
      [else
        (reduce.write-text
          (& (str_cat.str-cat (string.copy (& out-dir)) "/original.tl"))
          (if valid-side
            (& orig.good)
            (& orig.bad)))
        (let
          [orig-lines : i64 (reduce.side-lines valid-side (& orig))]
          [orig-draws : i64 (ivec.len (& orig.choices))]
          [r : reduce.Reduction
            (reduce.Reduction
              seed
              valid-side
              target
              (reduce.copy-case (& orig))
              orig
              (svec.new)
              0
              max-tried
              (+ start (* max-seconds 1000))
              false)]
          (shrink! (&mut r) (& o))
          (let
            [final : String
              (reduce.side-verdict (& o) valid-side (& r.smallest))]
            [summary : String
              (str_cat.str-cat
                "seed="
                (gen.num seed)
                "\nside="
                (if valid-side
                  "valid"
                  "invalid")
                "\nclass="
                (string.copy (& r.target))
                "\noriginal-verdict="
                verdict
                "\nreduced-verdict="
                (string.copy (& final))
                "\nlines="
                (gen.num orig-lines)
                "->"
                (gen.num (reduce.side-lines valid-side (& r.smallest)))
                "\ndraws="
                (gen.num orig-draws)
                "->"
                (gen.num (ivec.len (& r.smallest.choices)))
                "\ncandidates="
                (gen.num r.tried)
                " seconds="
                (gen.num (/ (- (reduce.now-ms) start) 1000))
                " complete="
                (if r.exhausted
                  "no"
                  "yes")
                "\nexpect="
                (string.copy (& r.smallest.expect))
                "\nreplay=soundness-fuzz --replay-choices choices.txt "
                (if valid-side
                  "valid"
                  "invalid")
                "\n")]
            (reduce.write-outputs (& r) (& out-dir) (& final) (& summary))
            (io.print-format "{}" summary)
            0))])))

;; `--reduce <seed> <compiler> <stdlib-root> <out-dir>` and optional
;; `--max-candidates N` (default 1000) and `--max-seconds S` (default 1800).
(define (reduce-cli [argc : i64]) : i64
  (let
    [seed-s : String (io.arg 2)]
    [max-tried : i64 1000]
    [max-seconds : i64 1800]
    [ok : bool
      (and
        (>= argc 6)
        (= (% argc 2) 0)
        (is-decimal-int? (& seed-s))
        (seeds-known? (string.>int (& seed-s)) 1))]
    [i : i64 6]
    (while (and ok (< i argc))
      (let
        [flag : String (io.arg i)]
        [value : String (io.arg (+ i 1))]
        (cond
          [(not (is-decimal-int? (& value))) (set! ok false)]
          [(string.eq (& flag) "--max-candidates")
            (set! max-tried (string.>int (& value)))]
          [(string.eq (& flag) "--max-seconds")
            (set! max-seconds (string.>int (& value)))]
          [else (set! ok false)]))
      (+= i 2))
    (if ok
      (let
        [out-dir : String (io.arg 5)]
        [work : String (str_cat.str-cat (string.copy (& out-dir)) "/work")]
        (reduce.ensure-dir (& out-dir))
        (reduce.ensure-dir (& work))
        (run-reduce
          (string.>int (& seed-s))
          (reduce.Oracle (io.arg 3) (io.arg 4) work)
          out-dir
          max-tried
          max-seconds))
      (usage))))

;; `--replay-choices <file> [valid|invalid|expect]`: regenerate the case a
;; reducer choices file describes.
(define (replay-cli [argc : i64]) : i64
  (if (or (= argc 3) (= argc 4))
    (let
      [numbers : ivec.Vec
        (reduce.parse-numbers (& (reduce.read-text (io.arg 2))))]
      [what : String
        (if (= argc 4)
          (io.arg 3)
          "valid")]
      [seed : i64 (ivec.get (& numbers) 0 -1)]
      (if (and (>= seed 0) (seeds-known? seed 1))
        (let
          [choices : ivec.Vec (ivec.new)]
          [i : i64 1]
          (while (< i (ivec.len (& numbers)))
            (ivec.push-ref! (&mut choices) (ivec.get (& numbers) i 0))
            (+= i 1))
          (print-case (replay-case seed choices) (& what)))
        (usage)))
    (usage)))

(define (main) : i64
  (let
    [argc : i64 (io.arg-count)]
    [first : String
      (if (> argc 1)
        (io.arg 1)
        "")]
    (cond
      [(string.eq (& first) "--reduce") (reduce-cli argc)]
      [(string.eq (& first) "--replay-choices") (replay-cli argc)]
      [(= argc 5)
        (let
          [flag : String (io.arg 1)]
          [start-s : String (io.arg 2)]
          [count-s : String (io.arg 3)]
          [out-dir : String (io.arg 4)]
          (if (and
            (string.eq (& flag) "--batch")
            (is-decimal-int? (& start-s))
            (is-decimal-int? (& count-s))
            (seeds-known? (string.>int (& start-s)) (string.>int (& count-s))))
            (run-batch
              (string.>int (& start-s))
              (string.>int (& count-s))
              out-dir)
            (usage)))]
      [(or (= argc 2) (= argc 3))
        (let
          [seed-s : String (io.arg 1)]
          [what : String
            (if (= argc 3)
              (io.arg 2)
              "valid")]
          (if (and
            (is-decimal-int? (& seed-s))
            (seeds-known? (string.>int (& seed-s)) 1))
            (print-one (string.>int (& seed-s)) (& what))
            (usage)))]
      [else (usage)])))