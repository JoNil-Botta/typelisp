;; place_cf - soundness-fuzz family 1 (#7781): nested places crossed with
;; control flow.
;;
;; Every generated function owns the same fixed set of places: a struct `o`
;; holding a nested struct and a tuple, a `Box` local `b`, a tuple `t` holding
;; a struct, and an enum `e`. Six move-only leaves sit under ten places (see
;; DESIGN.md). Place operations (reads through `&` or call-site auto-borrow,
;; moves, by-value match partial moves, reinitialization, `replace!`, `&mut`
;; bumps) are generated inside control-flow contexts: if/match joins, arms of
;; type `never` (SPEC 4.7.2, #7854), bounded `while` loops whose guarded
;; break/continue/return arms carry their own moves, and a loop backedge.
;;
;; The model keeps each leaf's static state (initialized, moved, maybe-moved)
;; by the SPEC 4.7.2 join rules and its run-time value, and emits only what the
;; static state admits. The invalid twin is the valid program plus one line
;; inserted at a statement boundary where the model proves a violation.
;;
;; The borrow family (borrow.tl) reuses this model and these generators: a
;; `Ctx` carries the places a live borrow denies and the active reference.
(import gen)
(import stdlib.str_cat)

;; Static leaf states.
(define st-init : i64
  0)
(define st-moved : i64
  1)
(define st-maybe : i64
  2)

;; Why a leaf stopped being initialized (selects the violation class name).
(define why-move : i64
  0)
(define why-join : i64
  1)
(define why-break : i64
  2)
(define why-match : i64
  3)

;; Operation kinds. Ref kinds act through the active reference of a `Ctx`.
(define op-read : i64
  0)
(define op-read-auto : i64
  1)
(define op-take : i64
  2)
(define op-reinit : i64
  3)
(define op-replace : i64
  4)
(define op-take-reinit : i64
  5)
(define op-bump : i64
  6)
(define op-twophase : i64
  7)
(define op-match-move : i64
  8)
(define op-ref-read : i64
  9)
(define op-ref-bump : i64
  10)
(define op-ref-set : i64
  11)
(define op-hit-ret : i64
  12)
(define op-const : i64
  13)
(define op-ref-move-bump : i64
  14)

;; Journal-only markers of a guarded loop arm.
(define j-guard : i64
  20)
(define j-end : i64
  21)
(define sig-none : i64
  0)
(define sig-break : i64
  1)
(define sig-continue : i64
  2)
(define sig-return : i64
  3)
(define journal-cap : i64
  64)

;; Generation bounds (DESIGN.md, "Bounds").
(define max-depth : i64
  2)

;; ---------------------------------------------------------------------------
;; Places
;;
;; Places 0-4 are the `Box i64` leaves, 5-9 the composite places. Leaf masks
;; name the leaves a place covers: leaves 0-4 are the boxes, leaf 5 the enum
;; payload, leaves 6-9 the Copy fields `o.a.tag`, `o.id`, `(tuple-ref o.tp 0)`
;; and `(tuple-ref t 1).tag`. A Copy field is only moved by moving a composite
;; that holds it, and only reinitialized by assigning such a composite, so
;; reinitializing `o.a.bx` after `o` moved leaves `o.a` unusable. Two places
;; overlap exactly when their masks intersect.
(define place-count : i64
  10)

(define (place-path [p : i64]) : String
  (cond
    [(= p 0) "o.a.bx"]
    [(= p 1) "(tuple-ref o.tp 1)"]
    [(= p 2) "b"]
    [(= p 3) "(tuple-ref t 0)"]
    [(= p 4) "(tuple-ref t 1).bx"]
    [(= p 5) "o.a"]
    [(= p 6) "o"]
    [(= p 7) "(tuple-ref t 1)"]
    [(= p 8) "t"]
    [else "e"]))

(define (place-mask [p : i64]) : i64
  (cond
    [(< p 5) (shl 1 p)]
    [(= p 5) 65]
    [(= p 6) 451]
    [(= p 7) 528]
    [(= p 8) 536]
    [else 32]))

;; The leaf a by-value match of the place moves (o.a binds bx, t binds slot 0).
(define (match-mask [p : i64]) : i64
  (cond [(= p 5) 1] [(= p 8) 8] [else 32]))

;; The Box leaf place inside `p` that a `&mut` reference reaches, or -1.
(define (inner-leaf [p : i64]) : i64
  (cond [(< p 5) p] [(= p 5) 0] [(= p 7) 4] [else -1]))

;; A place disjoint from `p` with the same root, or -1.
(define (sibling [p : i64]) : i64
  (cond
    [(or (= p 0) (= p 5)) 1]
    [(= p 1) 5]
    [(or (= p 3) (= p 4)) (- 7 p)]
    [(= p 7) 3]
    [else -1]))

(define (taker [p : i64]) : String
  (cond
    [(< p 5) "take"]
    [(or (= p 5) (= p 7)) "take-in"]
    [(= p 6) "take-out"]
    [(= p 8) "take-t"]
    [else "take-slot"]))

(define (reader [p : i64]) : String
  (cond
    [(< p 5) "peek"]
    [(or (= p 5) (= p 7)) "read-in"]
    [(= p 6) "read-out"]
    [(= p 8) "read-t"]
    [else "peek-slot"]))

(define (ctor-text [p : i64] [a : i64] [b : i64]) : String
  (cond
    [(< p 5) (str_cat.str-cat "(box " (gen.num a) ")")]
    [(= p 5) (str_cat.str-cat "(In 2 (box " (gen.num a) "))")]
    [(= p 7) (str_cat.str-cat "(In 3 (box " (gen.num a) "))")]
    [(= p 6)
      (str_cat.str-cat
        "(Out 1 (In 2 (box "
        (gen.num a)
        ")) (tuple 4 (box "
        (gen.num b)
        ")))")]
    [(= p 8)
      (str_cat.str-cat
        "(tuple (box "
        (gen.num a)
        ") (In 3 (box "
        (gen.num b)
        ")))")]
    [else (str_cat.str-cat "(Full (box " (gen.num a) ") " (gen.num b) ")")]))

(define (ind [n : i64]) : String
  (let
    [s : String ""]
    [j : i64 0]
    (while (< j n)
      (set! s (str_cat.str-cat s "  "))
      (+= j 1))
    s))

(define (line! [g : (&mut g gen.GenState)] [n : i64] [text : String]) : unit
  (gen.emit! g (str_cat.str-cat (ind n) text)))

(define (acc-line [value : String]) : String
  (str_cat.str-cat "(set! acc (mix acc " value "))"))

;; ---------------------------------------------------------------------------
;; Model
(defstruct Model
  (stat (Array i64 10))
  (why (Array i64 10))
  (vals (Array i64 6))
  (brk (Array i64 10))
  (brk-why (Array i64 10))
  (full i64)
  (en i64)
  (k i64)
  (acc i64)
  (hits i64)
  (live bool)
  (done bool)
  (ret i64)
  (jk (Array i64 64))
  (jp (Array i64 64))
  (ja (Array i64 64))
  (jb (Array i64 64))
  (jn i64)
  (journal bool)
  (touched i64))

(define (new-model [k : i64]) : Model
  (Model
    (make-array i64 10)
    (make-array i64 10)
    (make-array i64 6)
    (make-array i64 10)
    (make-array i64 10)
    1
    0
    k
    0
    0
    true
    false
    0
    (make-array i64 64)
    (make-array i64 64)
    (make-array i64 64)
    (make-array i64 64)
    0
    false
    0))

(define (mask-init? [m : (& m Model)] [mask : i64]) : bool
  (let
    [ok : bool true]
    [leaf : i64 0]
    (while (< leaf 10)
      (when
        (and
          (!= (bit-and mask (shl 1 leaf)) 0)
          (!= (array-ref m.stat leaf) st-init))
        (set! ok false))
      (+= leaf 1))
    ok))

;; Is some leaf of `mask` initialized?
(define (mask-any-init? [m : (& m Model)] [mask : i64]) : bool
  (let
    [ok : bool false]
    [leaf : i64 0]
    (while (< leaf 10)
      (when
        (and
          (!= (bit-and mask (shl 1 leaf)) 0)
          (= (array-ref m.stat leaf) st-init))
        (set! ok true))
      (+= leaf 1))
    ok))

(define (mark! [m : (&mut m Model)] [mask : i64] [st : i64] [why : i64]) : unit
  (let
    [leaf : i64 0]
    (while (< leaf 10)
      (when
        (!= (bit-and mask (shl 1 leaf)) 0)
        (set! (array-ref m.stat leaf) st)
        (set! (array-ref m.why leaf) why))
      (+= leaf 1))))

(define (place-value [m : (& m Model)] [p : i64]) : i64
  (let
    [v : (Array i64 6) m.vals]
    (cond
      [(< p 5) (array-ref v p)]
      [(= p 5) (+ 2 (array-ref v 0))]
      [(= p 6) (+ 3 (array-ref v 0) (array-ref v 1))]
      [(= p 7) (+ 3 (array-ref v 4))]
      [(= p 8) (+ (array-ref v 3) 3 (array-ref v 4))]
      [(= m.full 1) (+ (array-ref v 5) m.en)]
      [else 7])))

(define (match-value [m : (& m Model)] [p : i64]) : i64
  (cond
    [(= p 5) (+ 2 (array-ref m.vals 0))]
    [(= p 8) (array-ref m.vals 3)]
    [else (place-value m 9)]))

(define (set-ctor! [m : (&mut m Model)] [p : i64] [a : i64] [b : i64]) : unit
  (cond
    [(< p 5) (set! (array-ref m.vals p) a)]
    [(= p 5) (set! (array-ref m.vals 0) a)]
    [(= p 7) (set! (array-ref m.vals 4) a)]
    [(= p 6)
      (set! (array-ref m.vals 0) a)
      (set! (array-ref m.vals 1) b)]
    [(= p 8)
      (set! (array-ref m.vals 3) a)
      (set! (array-ref m.vals 4) b)]
    [else
      (set! (array-ref m.vals 5) a)
      (set! m.en b)
      (set! m.full 1)]))

(define (m-acc! [m : (&mut m Model)] [x : i64]) : unit
  (set! m.acc (gen.mix m.acc x)))

;; Static effect of an operation (applied on every path the generator walks).
(define (apply-stat! [m : (&mut m Model)] [kind : i64] [p : i64]) : unit
  (cond
    [(= kind op-take) (mark! m (place-mask p) st-moved why-move)]
    [(= kind op-match-move)
      (if (= p 9)
        (mark! m 32 st-maybe why-match)
        (mark! m (match-mask p) st-moved why-match))]
    [(= kind op-reinit) (mark! m (place-mask p) st-init why-move)]
    [else unit]))

;; Run-time effect of an operation on the executed path.
(define (apply-dyn!
  [m : (&mut m Model)]
  [kind : i64]
  [p : i64]
  [a : i64]
  [b : i64]) : unit
  (cond
    [(or
        (= kind op-read)
        (= kind op-read-auto)
        (= kind op-take)
        (= kind op-ref-read))
      (m-acc! m (place-value m p))]
    [(or (= kind op-reinit) (= kind op-ref-set)) (set-ctor! m p a b)]
    [(or (= kind op-replace) (= kind op-take-reinit))
      (m-acc! m (place-value m p))
      (set-ctor! m p a b)]
    [(or (= kind op-bump) (= kind op-ref-bump) (= kind op-ref-move-bump))
      (set! (array-ref m.vals p) (+ (array-ref m.vals p) a))]
    [(= kind op-twophase)
      (set! (array-ref m.vals p) (* 2 (array-ref m.vals p)))]
    [(= kind op-match-move) (m-acc! m (match-value m p))]
    [(= kind op-const) (m-acc! m a)]
    [(= kind op-hit-ret)
      (set! m.hits (+ m.hits a))
      (set! m.ret (gen.mix m.acc a))
      (set! m.done true)
      (set! m.live false)]
    [else unit]))

(define (journal-push!
  [m : (&mut m Model)]
  [kind : i64]
  [p : i64]
  [a : i64]
  [b : i64]) : unit
  (when
    (and m.journal (< m.jn journal-cap))
    (set! (array-ref m.jk m.jn) kind)
    (set! (array-ref m.jp m.jn) p)
    (set! (array-ref m.ja m.jn) a)
    (set! (array-ref m.jb m.jn) b)
    (set! m.jn (+ m.jn 1))))

(define (apply! [m : (&mut m Model)] [kind : i64] [p : i64] [a : i64] [b : i64]) : unit
  (apply-stat! m kind p)
  (when m.live (apply-dyn! m kind p a b))
  (when
    (and m.journal (!= kind op-const) (!= kind op-hit-ret))
    (set! m.touched (bit-or m.touched (place-mask p))))
  (journal-push! m kind p a b))

(define (join-state [a : i64] [b : i64]) : i64
  (if (= a b)
    a
    st-maybe))

;; m.stat := join(m.stat, other.stat); a leaf that becomes maybe-moved records
;; `why`.
(define (join-stat! [m : (&mut m Model)] [other : (& other Model)] [why : i64]) : unit
  (let
    [leaf : i64 0]
    (while (< leaf 10)
      (let
        [a : i64 (array-ref m.stat leaf)]
        [b : i64 (array-ref other.stat leaf)]
        (when
          (!= a b)
          (set! (array-ref m.stat leaf) st-maybe)
          (set! (array-ref m.why leaf) why))
        (when
          (and (= a st-init) (!= b st-init))
          (set! (array-ref m.why leaf) why)))
      (+= leaf 1))))

(define (copy-stat! [m : (&mut m Model)] [src : (& src Model)]) : unit
  (set! m.stat src.stat)
  (set! m.why src.why))

(define (copy-dyn! [m : (&mut m Model)] [src : (& src Model)]) : unit
  (set! m.vals src.vals)
  (set! m.full src.full)
  (set! m.en src.en)
  (set! m.acc src.acc)
  (set! m.hits src.hits)
  (set! m.live src.live)
  (set! m.done src.done)
  (set! m.ret src.ret))

;; ---------------------------------------------------------------------------
;; Context
;;
;; `deny` holds the leaves an active shared borrow covers (no move or write),
;; `deny-read` those an active mutable borrow covers (no direct access at
;; all); valid statements respect both. `ldeny`/`ldeny-read` are the subsets
;; whose borrows are used again on every path from here, and `live` is false
;; when both are empty: only an access conflicting with them is a certain
;; violation (E0207). `view` renders the active reference as the field `vN.r`
;; of a lifetime-parameterized struct; `hold-id` names an enclosing holder
;; (`rN` or, with `hold-view`, `vN`) whose last use follows (family 2).
;; `no-deref` reads a reassigned reference binding through `peek` only: a
;; `deref` of it is an unsupported construct of the ownership checker (E0211,
;; the joined-loan limit of docs/ownership-ir.md).
(defstruct Ctx
  (fam i64)
  (deny i64)
  (deny-read i64)
  (ldeny i64)
  (ldeny-read i64)
  (nb i64)
  (ref-id i64)
  (ref-tgt i64)
  (ref-mut bool)
  (live bool)
  (bctx bool)
  (in-loop bool)
  (loop-safe bool)
  (loop-ref bool)
  (loop-nb i64)
  (div bool)
  (hot i64)
  (wrap i64)
  (view bool)
  (hold-id i64)
  (hold-view bool)
  (no-deref bool))

(define (new-ctx [fam : i64]) : Ctx
  (Ctx
    fam
    0
    0
    0
    0
    0
    -1
    -1
    false
    false
    false
    false
    false
    false
    0
    false
    -1
    0
    false
    -1
    false
    false))

;; `c` at a point where its borrows may be dead.
(define (unlive [c : Ctx]) : Ctx
  (let
    [d : Ctx c]
    (set! d.live false)
    (set! d.ldeny 0)
    (set! d.ldeny-read 0)
    d))

;; Context names (the manifest's wrap column).
(define wrap-if : i64
  1)
(define wrap-match : i64
  2)
(define wrap-loop : i64
  3)
(define wrap-break : i64
  4)
(define wrap-return : i64
  5)
(define wrap-continue : i64
  6)
(define wrap-diverge : i64
  7)
(define wrap-borrow-let : i64
  8)
(define wrap-borrow-join : i64
  9)
(define wrap-borrow-loop : i64
  10)
(define wrap-borrowed-match : i64
  11)
(define wrap-backedge : i64
  12)
(define wrap-holder : i64
  13)
(define wrap-view : i64
  14)

(define (wrap-name [w : i64]) : String
  (cond
    [(= w 1) "if-arm"]
    [(= w 2) "match-arm"]
    [(= w 3) "loop-body"]
    [(= w 4) "break-arm"]
    [(= w 5) "return-arm"]
    [(= w 6) "continue-arm"]
    [(= w 7) "diverging-arm"]
    [(= w 8) "borrow-let"]
    [(= w 9) "borrow-join"]
    [(= w 10) "borrow-loop"]
    [(= w 11) "borrowed-match"]
    [(= w 12) "loop-backedge"]
    [(= w 13) "ref-holder"]
    [(= w 14) "view-holder"]
    [else "plain"]))

;; ---------------------------------------------------------------------------
;; Rendering
(define (ref-name [c : Ctx]) : String
  (if c.view
    (str_cat.str-cat "v" (gen.num c.ref-id) ".r")
    (str_cat.str-cat "r" (gen.num c.ref-id))))

(define (render-op [c : Ctx] [kind : i64] [p : i64] [a : i64] [b : i64]) : String
  (let
    [path : String (place-path p)]
    (cond
      [(= kind op-read)
        (acc-line (str_cat.str-cat "(" (reader p) " (& " path "))"))]
      [(= kind op-read-auto)
        (acc-line (str_cat.str-cat "(" (reader p) " " path ")"))]
      [(= kind op-take) (acc-line (str_cat.str-cat "(" (taker p) " " path ")"))]
      [(= kind op-reinit)
        (str_cat.str-cat "(set! " path " " (ctor-text p a b) ")")]
      [(= kind op-replace)
        (acc-line
          (str_cat.str-cat
            "("
            (taker p)
            " (replace! "
            path
            " "
            (ctor-text p a b)
            "))"))]
      [(= kind op-take-reinit)
        (str_cat.str-cat
          (acc-line (str_cat.str-cat "(" (taker p) " " path ")"))
          " (set! "
          (place-path p)
          " "
          (ctor-text p a b)
          ")")]
      [(= kind op-bump)
        (str_cat.str-cat "(bump (&mut " path ") " (gen.num a) ")")]
      [(= kind op-twophase)
        (str_cat.str-cat "(bump (&mut " path ") (peek (& " (place-path p) ")))")]
      [(= kind op-match-move)
        (cond
          [(= p 5)
            "(match o.a [(In tg bx) (set! acc (mix acc (+ tg (take bx))))])"]
          [(= p 8) "(match t [(tuple x _) (set! acc (mix acc (take x)))])"]
          [else
            "(match e [(Full bb n) (set! acc (mix acc (+ (take bb) n)))] [(Empty) (set! acc (mix acc 7))])"])]
      [(= kind op-ref-read)
        (if (and (< p 5) (= (% a 2) 0) (not c.no-deref))
          (acc-line (str_cat.str-cat "(deref (deref " (ref-name c) "))"))
          (acc-line (str_cat.str-cat "(" (reader p) " " (ref-name c) ")")))]
      [(= kind op-ref-bump)
        (if (< p 5)
          (str_cat.str-cat
            "(bump (&mut (deref "
            (ref-name c)
            ")) "
            (gen.num a)
            ")")
          (str_cat.str-cat "(bump (&mut " (ref-name c) ".bx) " (gen.num a) ")"))]
      [(= kind op-ref-move-bump)
        (str_cat.str-cat "(bump " (ref-name c) " " (gen.num a) ")")]
      [(= kind op-ref-set)
        (cond
          [(< p 5)
            (str_cat.str-cat
              "(set! (deref "
              (ref-name c)
              ") "
              (ctor-text p a b)
              ")")]
          [(= p 9)
            (str_cat.str-cat
              "(set! (deref "
              (ref-name c)
              ") "
              (ctor-text p a b)
              ")")]
          [else
            (str_cat.str-cat "(set! " (ref-name c) ".bx (box " (gen.num a) "))")])]
      [else (acc-line (gen.num a))])))

;; The place a ref operation's run-time effect lands on.
(define (ref-effect-place [kind : i64] [tgt : i64]) : i64
  (if (and
    (or (= kind op-ref-bump) (= kind op-ref-set))
    (or (= tgt 5) (= tgt 7)))
    (inner-leaf tgt)
    tgt))

;; Emit and apply one operation.
(define (emit-op!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]
  [kind : i64]
  [p : i64]
  [a : i64]
  [b : i64]) : unit
  (line! g n (render-op c kind p a b))
  (apply! m kind (ref-effect-place kind p) a b))

(define (emit-ref-read!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]) : unit
  (emit-op! g m c n op-ref-read c.ref-tgt (gen.gen-range! g 0 4) 0))

;; ---------------------------------------------------------------------------
;; Operation choice
(define (pick-kind! [g : (&mut g gen.GenState)]) : i64
  (let
    [r : i64 (gen.gen-range! g 0 22)]
    (cond
      [(< r 3) op-read]
      [(< r 5) op-read-auto]
      [(< r 8) op-take]
      [(< r 10) op-reinit]
      [(< r 11) op-replace]
      [(< r 13) op-take-reinit]
      [(< r 15) op-bump]
      [(< r 16) op-twophase]
      [(< r 17) op-match-move]
      [(< r 19) op-ref-read]
      [(< r 21) op-ref-bump]
      [else op-ref-set])))

(define (writes? [kind : i64]) : bool
  (or
    (= kind op-take)
    (= kind op-reinit)
    (= kind op-replace)
    (= kind op-take-reinit)
    (= kind op-bump)
    (= kind op-twophase)
    (= kind op-match-move)))

;; Is `kind` on place `p` admitted by the static state and the live borrows?
(define (op-ok? [m : (& m Model)] [c : Ctx] [kind : i64] [p : i64]) : bool
  (let
    [mask : i64 (place-mask p)]
    [init : bool (mask-init? m mask)]
    [is-ref : bool
      (or (= kind op-ref-read) (= kind op-ref-bump) (= kind op-ref-set))]
    (cond
      [is-ref
        (and
          (>= c.ref-id 0)
          (= p c.ref-tgt)
          (or
            (= kind op-ref-read)
            (and c.ref-mut (= kind op-ref-set))
            (and c.ref-mut (= kind op-ref-bump) (>= (inner-leaf p) 0))))]
      [(!= (bit-and mask c.deny-read) 0) false]
      [(and (writes? kind) (!= (bit-and mask c.deny) 0)) false]
      [(or (= kind op-read) (= kind op-read-auto)) init]
      [(= kind op-take) (and init (not c.loop-safe))]
      [(= kind op-match-move)
        (and (or (= p 5) (= p 8) (= p 9)) init (not c.loop-safe))]
      [(= kind op-reinit) (or init (not c.loop-safe))]
      [(or (= kind op-replace) (= kind op-take-reinit)) init]
      [(= kind op-bump) (and (< p 5) init)]
      [(= kind op-twophase) (and (< p 5) init (not c.in-loop))]
      [else false])))

(define (choose-place! [g : (&mut g gen.GenState)] [c : Ctx]) : i64
  (if (and (>= c.hot 0) (< (gen.gen-range! g 0 3) 1))
    c.hot
    (gen.gen-range! g 0 place-count)))

;; One admitted simple statement; falls back to a constant accumulation.
(define (gen-simple!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]) : unit
  (let
    [tries : i64 0]
    [kind : i64 op-const]
    [p : i64 0]
    [found : bool false]
    (while (and (not found) (< tries 16))
      (set! kind (pick-kind! g))
      (set!
        p
        (if (or (= kind op-ref-read) (= kind op-ref-bump) (= kind op-ref-set))
          c.ref-tgt
          (choose-place! g c)))
      (set! found (and (>= p 0) (op-ok? m c kind p)))
      (+= tries 1))
    (unless found (set! kind op-const) (set! p 0))
    (let
      [a : i64 (gen.gen-range! g 1 40)]
      [b : i64 (gen.gen-range! g 1 30)]
      (emit-op! g m c n kind p a b))))

;; ---------------------------------------------------------------------------
;; Violations (invalid twin only)
(define (class-name [class : i64]) : String
  (cond
    [(= class 0) "use-after-move"]
    [(= class 1) "use-after-join"]
    [(= class 2) "use-after-break"]
    [(= class 3) "use-after-match-move"]
    [(= class 4) "partial-move-whole-use"]
    [(= class 5) "use-in-diverging-arm"]
    [(= class 6) "move-in-loop"]
    [(= class 7) "move-before-continue"]
    [(= class 8) "move-while-borrowed"]
    [(= class 9) "write-while-borrowed"]
    [(= class 10) "mut-borrow-while-shared"]
    [(= class 11) "read-while-mut-borrowed"]
    [(= class 12) "backedge-write-while-borrowed"]
    [(= class 13) "mut-borrow-alias"]
    [(= class 14) "ref-outlives-scope"]
    [(= class 15) "view-outlives-referent"]
    [else "twophase-conflict"]))

(define class-count : i64
  17)

(define (class-code [class : i64]) : String
  (cond
    [(< class 6) "E0208"]
    [(< class 8) "E0211"]
    [(or (= class 14) (= class 15)) "E0205"]
    [else "E0207"]))

(define (class-group [class : i64]) : i64
  (cond
    [(< class 6) 0]
    [(< class 8) 1]
    [(or (= class 14) (= class 15)) 3]
    [(= class 16) 4]
    [else 2]))

(defstruct Cands
  (cls (Array i64 64))
  (pls (Array i64 64))
  (n i64))

(define (add-cand! [cs : (&mut cs Cands)] [class : i64] [p : i64]) : unit
  (when
    (< cs.n 64)
    (set! (array-ref cs.cls cs.n) class)
    (set! (array-ref cs.pls cs.n) p)
    (set! cs.n (+ cs.n 1))))

;; The use-of-moved class a read of `p` here belongs to.
(define (use-class [m : (& m Model)] [c : Ctx] [p : i64]) : i64
  (let
    [mask : i64 (place-mask p)]
    [why : i64 why-move]
    [leaf : i64 9]
    (while (>= leaf 0)
      (when
        (and
          (!= (bit-and mask (shl 1 leaf)) 0)
          (!= (array-ref m.stat leaf) st-init))
        (set! why (array-ref m.why leaf)))
      (-= leaf 1))
    (cond
      [c.div 5]
      [(and (>= p 5) (mask-any-init? m mask)) 4]
      [(= why why-join) 1]
      [(= why why-break) 2]
      [(= why why-match) 3]
      [else 0])))

;; Collect every violation the model proves at this boundary. `pos` is 0 at an
;; ordinary statement boundary, 1 at the end of a loop body (reaches the
;; backedge), 2 just before the `(continue)` of a continue arm.
(define (collect-cands!
  [cs : (&mut cs Cands)]
  [m : (& m Model)]
  [c : Ctx]
  [pos : i64]) : unit
  (let
    [p : i64 0]
    [use-ok : bool (or (= c.fam 1) c.bctx)]
    (while (< p place-count)
      (let
        [mask : i64 (place-mask p)]
        [init : bool (mask-init? m mask)]
        [free : bool (= (bit-and mask (bit-or c.deny c.deny-read)) 0)]
        (when
          (and use-ok (not init) (= (bit-and mask c.deny-read) 0))
          (add-cand! cs (use-class m c p) p))
        ;; A backedge move of a place the body already used would first be
        ;; reported at that earlier use (E0208), so only untouched places.
        (when
          (and
            use-ok
            (or (= pos 1) (= pos 2))
            init
            free
            (= (bit-and mask m.touched) 0))
          (add-cand!
            cs
            (if (= pos 1)
              6
              7)
            p))
        (when
          (and c.live init (!= (bit-and mask c.ldeny) 0))
          (unless c.in-loop (add-cand! cs 8 p))
          (add-cand!
            cs
            (if (and (= pos 1) c.loop-ref)
              12
              9)
            p)
          (when (< p 5) (add-cand! cs 10 p)))
        (when
          (and c.live init (!= (bit-and mask c.ldeny-read) 0))
          (add-cand! cs 11 p)
          (when (< p 5) (add-cand! cs 13 p)))
        ;; Family 2: a reference that outlives its referent's scope (E0205),
        ;; built through a join from a readable Box leaf when no holder is
        ;; open, and a two-phase `(bump (&mut p) ...)` whose later argument
        ;; moves, writes or mutably borrows `p` or a prefix (E0207).
        (when
          (and (= c.fam 2) (< p 5))
          (when
            (and (< c.hold-id 0) init (= (bit-and mask c.deny-read) 0))
            (add-cand! cs 14 p)
            (add-cand! cs 15 p))
          (when (and init free) (add-cand! cs 16 p))))
      (+= p 1))
    ;; Assigning an inner-scope borrow to an enclosing holder whose last use
    ;; follows.
    (when
      (and (= c.fam 2) (>= c.hold-id 0) c.live)
      (add-cand!
        cs
        (if c.hold-view
          15
          14)
        -1))))

(define (violation-text [class : i64] [p : i64]) : String
  (cond
    [(or (< class 6) (= class 11))
      (acc-line (str_cat.str-cat "(" (reader p) " (& " (place-path p) "))"))]
    [(< class 9)
      (acc-line (str_cat.str-cat "(" (taker p) " " (place-path p) ")"))]
    [(or (= class 9) (= class 12))
      (str_cat.str-cat "(set! " (place-path p) " " (ctor-text p 9 9) ")")]
    [else (str_cat.str-cat "(bump (&mut " (place-path p) ") 1)")]))

;; The escaping inner-scope borrow of the E0205 classes.
(define (escaping-ref) : String
  "(let [xq : (Box i64) (box 9)] (& xq))")

(define (escaping-view) : String
  "(let [xq : (Box i64) (box 9)] (ViewB (& xq)))")

;; A prefix of Box leaf `p` (or `p`) that is initialized and not borrowed.
(define (pick-prefix!
  [g : (&mut g gen.GenState)]
  [m : (& m Model)]
  [c : Ctx]
  [p : i64]) : i64
  (let
    [q : i64 (gen.gen-range! g 0 place-count)]
    [mask : i64 (place-mask q)]
    (if (and
      (!= (bit-and mask (place-mask p)) 0)
      (mask-init? m mask)
      (= (bit-and mask (bit-or c.deny c.deny-read)) 0))
      q
      p)))

;; The injected line of `class` on place `p` (-1: the enclosing holder).
(define (violation-line
  [g : (&mut g gen.GenState)]
  [m : (& m Model)]
  [c : Ctx]
  [class : i64]
  [p : i64]) : String
  (cond
    [(< class 14) (violation-text class p)]
    [(and (= class 14) (< p 0))
      (str_cat.str-cat "(set! r" (gen.num c.hold-id) " " (escaping-ref) ")")]
    [(< p 0)
      (if (< (gen.gen-range! g 0 2) 1)
        (str_cat.str-cat "(set! v" (gen.num c.hold-id) ".r " (escaping-ref) ")")
        (str_cat.str-cat "(set! v" (gen.num c.hold-id) " " (escaping-view) ")"))]
    [(= class 14)
      (str_cat.str-cat
        "(let [rq (if (< k 5) (& "
        (place-path p)
        ") "
        (escaping-ref)
        ")] "
        (acc-line "(peek rq)")
        ")")]
    [(= class 15)
      (str_cat.str-cat
        "(let [vq (if (< k 5) (ViewB (& "
        (place-path p)
        ")) "
        (escaping-view)
        ")] "
        (acc-line "(peek vq.r)")
        ")")]
    [else
      ;; A move in a loop would also reach the backedge (E0211).
      (let
        [v : i64
          (gen.gen-range!
            g
            (if c.in-loop
              1
              0)
            3)]
        [q : i64
          (if (= v 2)
            p
            (pick-prefix! g m c p))]
        (str_cat.str-cat
          "(bump (&mut "
          (place-path p)
          ") "
          (cond
            [(= v 0) (str_cat.str-cat "(" (taker q) " " (place-path q) ")")]
            [(= v 1)
              (str_cat.str-cat
                "(begin (set! "
                (place-path q)
                " "
                (ctor-text q 9 9)
                ") 1)")]
            [else (str_cat.str-cat "(bump2 (&mut " (place-path q) ") 1)")])
          ")"))]))

;; Insert one proven violation here; false when none applies. A `want`
;; class >= 0 inserts only that class.
(define (try-violation!
  [g : (&mut g gen.GenState)]
  [m : (& m Model)]
  [c : Ctx]
  [n : i64]
  [pos : i64]
  [want-class : i64]) : bool
  (let
    [cs : Cands (Cands (make-array i64 64) (make-array i64 64) 0)]
    [counts : (Array i64 17) (make-array i64 17)]
    [j : i64 0]
    [want : i64 -1]
    (collect-cands! (&mut cs) m c pos)
    ;; The escape and two-phase lines (14-16) fit almost every boundary, so
    ;; the any-class fallback takes them only when nothing else is proven.
    (when
      (< want-class 0)
      (let
        [k : i64 0]
        [kept : i64 0]
        (while (< k cs.n)
          (when
            (< (array-ref cs.cls k) 14)
            (set! (array-ref cs.cls kept) (array-ref cs.cls k))
            (set! (array-ref cs.pls kept) (array-ref cs.pls k))
            (+= kept 1))
          (+= k 1))
        (when (> kept 0) (set! cs.n kept))))
    (when
      (and (>= want-class 0) (> cs.n 0))
      (let
        [k : i64 0]
        [hit : bool false]
        (while (< k cs.n)
          (when (= (array-ref cs.cls k) want-class) (set! hit true))
          (+= k 1))
        (unless hit (set! cs.n 0))))
    (while (< j cs.n)
      (let
        [ci : i64 (array-ref cs.cls j)]
        (set! (array-ref counts ci) (+ (array-ref counts ci) 1)))
      (+= j 1))
    (when
      (> cs.n 0)
      ;; The wanted class, else uniform over the classes proven here; the
      ;; borrow family prefers a borrow conflict when one is proven.
      (if (>= want-class 0)
        (set! want want-class)
        (let
          [present : i64 0]
          [conflicts : i64 0]
          [ci : i64 0]
          (while (< ci class-count)
            (when
              (> (array-ref counts ci) 0)
              (+= present 1)
              (when (= (class-group ci) 2) (+= conflicts 1)))
            (+= ci 1))
          (let
            [only-conflicts : bool
              (and (= c.fam 2) (> conflicts 0) (< (gen.gen-range! g 0 3) 2))]
            [pick : i64
              (gen.gen-range!
                g
                0
                (if only-conflicts
                  conflicts
                  present))]
            (set! ci 0)
            (while (< ci class-count)
              (when
                (and
                  (> (array-ref counts ci) 0)
                  (or (not only-conflicts) (= (class-group ci) 2)))
                (when (= pick 0) (set! want ci))
                (-= pick 1))
              (+= ci 1)))))
      (let
        [pick : i64 (gen.gen-range! g 0 (array-ref counts want))]
        [class : i64 want]
        [p : i64 0]
        (set! j 0)
        (while (< j cs.n)
          (when
            (= (array-ref cs.cls j) want)
            (when (= pick 0) (set! p (array-ref cs.pls j)))
            (-= pick 1))
          (+= j 1))
        (gen.emit-bad!
          g
          (str_cat.str-cat (ind n) (violation-line g m c class p)))
        (set! g.viol-scen 1)
        (set! g.viol-class class)
        (set!
          g.viol-wrap
          (cond
            [(= pos 1) wrap-backedge]
            [(= pos 2) wrap-continue]
            [else c.wrap]))))
    (> cs.n 0)))

;; A statement boundary: once the countdown drawn at the start of the case
;; runs out, the first boundary where the case's target class (held in
;; `viol-class` until insertion) is proven receives it; 25 boundaries later
;; any proven class does.
(define (viol-point!
  [g : (&mut g gen.GenState)]
  [m : (& m Model)]
  [c : Ctx]
  [n : i64]
  [pos : i64]) : unit
  (when
    (= g.viol-scen 0)
    (set! g.viol-block (- g.viol-block 1))
    (when
      (<= g.viol-block 0)
      (let
        [want : i64
          (if (> g.viol-block -25)
            g.viol-class
            -1)]
        [_inserted : bool (try-violation! g m c n pos want)]
        unit))))

;; ---------------------------------------------------------------------------
;; Loops
;;
;; `(let [i : i64 0] (while (< i N) (+= i 1) body...))` or the `while true`
;; form with a leading `(when (> i N) (break))`. The body keeps the static
;; state invariant (SPEC 4.7.2: a move reaching the backedge is rejected), so
;; it is generated once against the entry state while the model journals its
;; operations; the journal is replayed once per executed iteration. Guarded
;; arms `(when (= i C) ... (break|continue|return))` are of type `never`:
;; break-arm states join the post-loop state, return arms reach nothing.
(defstruct LoopFrame
  (n i64)
  (form i64)
  (entry (Array i64 10))
  (live bool))

(define (loop-open!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]) : LoopFrame
  (let
    [count : i64 (gen.gen-range! g 0 6)]
    [form : i64 (gen.gen-range! g 0 3)]
    [frame : LoopFrame
      (LoopFrame
        count
        (if (= form 2)
          1
          0)
        m.stat
        m.live)]
    (line! g n "(let [i : i64 0]")
    (if (= frame.form 0)
      (line! g (+ n 1) (str_cat.str-cat "(while (< i " (gen.num count) ")"))
      (line! g (+ n 1) "(while true"))
    (line! g (+ n 2) "(+= i 1)")
    (when
      (= frame.form 1)
      (line!
        g
        (+ n 2)
        (str_cat.str-cat "(when (> i " (gen.num count) ") (break))")))
    (set! m.brk m.stat)
    (set! m.brk-why m.why)
    (set! m.jn 0)
    (set! m.journal true)
    (set! m.touched 0)
    (set! m.live false)
    (when (and c.loop-ref (>= c.ref-id 0)) (emit-ref-read! g m c (+ n 2)))
    frame))

;; Run the journal for iteration `i`; returns the exit signal.
(define (replay-body! [m : (&mut m Model)] [i : i64]) : i64
  (let
    [sig : i64 sig-none]
    [j : i64 0]
    (while (and (= sig sig-none) m.live (< j m.jn))
      (let
        [kind : i64 (array-ref m.jk j)]
        (cond
          [(= kind j-guard)
            (if (= i (array-ref m.ja j))
              (+= j 1)
              (set! j (+ (array-ref m.jp j) 1)))]
          [(= kind j-end) (set! sig (array-ref m.ja j))]
          [else
            (apply-dyn!
              m
              kind
              (array-ref m.jp j)
              (array-ref m.ja j)
              (array-ref m.jb j))
            (+= j 1)])))
    sig))

(define (loop-close!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]
  [frame : LoopFrame]) : unit
  (viol-point! g m c (+ n 2) 1)
  (line! g (+ n 2) "))")
  (set! m.journal false)
  (set! m.stat m.brk)
  (set! m.why m.brk-why)
  (set! m.live frame.live)
  (let
    [i : i64 0]
    [running : bool m.live]
    (while running
      (if (= frame.form 0)
        (if (< i frame.n)
          (+= i 1)
          (set! running false))
        (begin
          (+= i 1)
          (when (> i frame.n) (set! running false))))
      (when
        running
        (let
          [sig : i64 (replay-body! m i)]
          (when (or (not m.live) (= sig sig-break)) (set! running false)))))))

;; A guarded exit arm inside a loop body.
(define (gen-guard-arm!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]) : unit
  (let
    [exit : i64 (gen.gen-range! g 0 3)]
    [cv : i64 (gen.gen-range! g 1 6)]
    [x : i64 (gen.gen-range! g 1 20)]
    [count : i64 (gen.gen-range! g 1 4)]
    [gi : i64 m.jn]
    [saved-stat : (Array i64 10) m.stat]
    [saved-why : (Array i64 10) m.why]
    [ac : Ctx c]
    [j : i64 0]
    (set! ac.div true)
    (set! ac.loop-safe (= exit 1))
    (set!
      ac.wrap
      (cond
        [(= exit 0) wrap-break]
        [(= exit 1) wrap-continue]
        [else wrap-return]))
    ;; Which borrows are still used after this arm's exit?
    (cond
      [(= exit 1) unit]
      [c.loop-ref
        ;; The loop's own borrow is not used after the loop: dead on this path.
        (set! ac.deny 0)
        (set! ac.deny-read 0)
        (set! ac.ref-id -1)
        (set! ac (unlive ac))
        (set! ac.nb 0)]
      [(= exit 0) unit]
      [(not (and c.live (>= c.ref-id 0) (= c.nb 1))) (set! ac (unlive ac))]
      [else unit])
    (line! g n (str_cat.str-cat "(when (= i " (gen.num cv) ")"))
    (journal-push! m j-guard 0 cv 0)
    (while (< j count)
      (viol-point! g m ac (+ n 1) 0)
      (gen-simple! g m ac (+ n 1))
      (+= j 1))
    (viol-point!
      g
      m
      ac
      (+ n 1)
      (if (= exit 1)
        2
        0))
    (when
      (and (= exit 2) ac.live (>= ac.ref-id 0))
      (emit-ref-read! g m ac (+ n 1)))
    (cond
      [(= exit 0) (line! g (+ n 1) "(break))")]
      [(= exit 1) (line! g (+ n 1) "(continue))")]
      [else
        (line!
          g
          (+ n 1)
          (str_cat.str-cat "(set! hits (+ hits " (gen.num x) "))"))
        (line!
          g
          (+ n 1)
          (str_cat.str-cat "(return (mix acc " (gen.num x) ")))"))
        (journal-push! m op-hit-ret 0 x 0)])
    (journal-push!
      m
      j-end
      0
      (cond [(= exit 0) sig-break] [(= exit 1) sig-continue] [else sig-return])
      0)
    (when (< gi journal-cap) (set! (array-ref m.jp gi) (- m.jn 1)))
    ;; A break arm's state reaches the post-loop join.
    (when
      (= exit 0)
      (let
        [leaf : i64 0]
        (while (< leaf 10)
          (when
            (!= (array-ref m.stat leaf) (array-ref m.brk leaf))
            (set! (array-ref m.brk leaf) st-maybe)
            (set! (array-ref m.brk-why leaf) why-break))
          (+= leaf 1))))
    (set! m.stat saved-stat)
    (set! m.why saved-why)))

;; The loop body context for a loop opened in context `c`.
(define (loop-ctx [c : Ctx]) : Ctx
  (let
    [lc : Ctx c]
    (set! lc.in-loop true)
    (set! lc.loop-safe true)
    (set! lc.loop-nb c.nb)
    (unless c.loop-ref (set! lc.wrap wrap-loop))
    lc))

(define (gen-loop-item!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]) : unit
  (cond
    [(>= m.jn 48) unit]
    [(and (= c.nb c.loop-nb) (< (gen.gen-range! g 0 3) 1))
      (gen-guard-arm! g m c n)]
    [else (gen-simple! g m c n)]))

(define (gen-loop!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]) : unit
  (let
    [frame : LoopFrame (loop-open! g m c n)]
    [lc : Ctx (loop-ctx c)]
    [count : i64 (gen.gen-range! g 1 5)]
    [j : i64 0]
    (while (< j count)
      (viol-point! g m lc (+ n 2) 0)
      (gen-loop-item! g m lc (+ n 2))
      (+= j 1))
    (loop-close! g m lc n frame)))

;; ---------------------------------------------------------------------------
;; Branches
;;
;; `if` over `k` or `match` over `(% k 3)`. Every arm starts from the entry
;; state; at most one arm (`div`) ends in `return` and so has type `never`: by
;; SPEC 4.7.2 (#7854) its moves and reinitializations do not reach the join,
;; which joins only the arms that complete normally.
(define (gen-branch!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]
  [use-match : bool]
  [diverge : bool]
  [depth : i64]) : unit
  (let
    [narms : i64
      (if use-match
        3
        2)]
    [cv : i64 (gen.gen-range! g 0 10)]
    [taken : i64 (cond [use-match (% m.k 3)] [(< m.k cv) 0] [else 1])]
    [div : i64
      (if diverge
        (gen.gen-range! g 0 narms)
        -1)]
    [arms : (Array Model 3) (array (deref m) (deref m) (deref m))]
    [joined : bool false]
    [j : i64 0]
    (if use-match
      (line! g n "(match (% k 3)")
      (line! g n (str_cat.str-cat "(if (< k " (gen.num cv) ")")))
    (while (< j narms)
      (let
        [ac : Ctx c]
        [count : i64
          (gen.gen-range!
            g
            (if (= j div)
              1
              0)
            3)]
        [x : i64 (gen.gen-range! g 1 20)]
        [i : i64 0]
        (set!
          ac.wrap
          (if use-match
            wrap-match
            wrap-if))
        (when
          (= j div)
          (set! ac.div true)
          (set! ac.wrap wrap-diverge)
          (unless (and c.live (>= c.ref-id 0) (= c.nb 1)) (set! ac (unlive ac))))
        (set! (array-ref arms j).live (and m.live (= j taken)))
        (line!
          g
          (+ n 1)
          (cond
            [(not use-match) "(begin"]
            [(= j 0) "[0"]
            [(= j 1) "[1"]
            [else "[_"]))
        (while (< i count)
          (viol-point! g (& (array-ref arms j)) ac (+ n 2) 0)
          (gen-item! g (&mut (array-ref arms j)) ac (+ n 2) (+ depth 1))
          (+= i 1))
        (viol-point! g (& (array-ref arms j)) ac (+ n 2) 0)
        (if (= j div)
          (begin
            (when
              (and ac.live (>= ac.ref-id 0))
              (emit-ref-read! g (&mut (array-ref arms j)) ac (+ n 2)))
            (line!
              g
              (+ n 2)
              (str_cat.str-cat "(set! hits (+ hits " (gen.num x) "))"))
            (line!
              g
              (+ n 2)
              (str_cat.str-cat
                "(return (mix acc "
                (gen.num x)
                (if use-match
                  "))]"
                  ")))")))
            (apply! (&mut (array-ref arms j)) op-hit-ret 0 x 0))
          (line!
            g
            (+ n 2)
            (if use-match
              "unit]"
              "unit)"))))
      (+= j 1))
    (line! g (+ n 1) ")")
    (copy-dyn! m (& (array-ref arms taken)))
    (set! j 0)
    (while (< j narms)
      (when
        (!= j div)
        (if joined
          (join-stat! m (& (array-ref arms j)) why-join)
          (copy-stat! m (& (array-ref arms j))))
        (set! joined true))
      (+= j 1))))

;; ---------------------------------------------------------------------------
;; Items
(define (gen-item!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]
  [n : i64]
  [depth : i64]) : unit
  (let
    [r : i64 (gen.gen-range! g 0 12)]
    [nest : bool (< depth max-depth)]
    (cond
      [c.in-loop (gen-loop-item! g m c n)]
      [(and nest (< r 2)) (gen-branch! g m c n false false depth)]
      [(and nest (< r 3)) (gen-branch! g m c n true false depth)]
      [(and nest (< r 5)) (gen-branch! g m c n (= r 4) true depth)]
      [(< r 7) (gen-loop! g m c n)]
      [else (gen-simple! g m c n)])))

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
  (gen.emit! g "(define hits : i64 0)")
  (gen.emit! g "(defstruct In (tag i64) (bx (Box i64)))")
  (gen.emit! g "(defstruct Out (id i64) (a In) (tp (Tuple i64 (Box i64))))")
  (gen.emit! g "(defenum Slot (Empty) (Full (Box i64) i64))")
  (gen.emit! g "")
  (gen.emit!
    g
    "(define (mix [a : i64] [x : i64]) : i64 (bit-and (+ (* a 3) x) 1048575))")
  (gen.emit! g "(define (take [b : (Box i64)]) : i64 (deref b))")
  (gen.emit! g "(define (peek [b : (& (Box i64))]) : i64 (deref (deref b)))")
  (gen.emit! g "(define (bump [b : (&mut (Box i64))] [d : i64]) : unit")
  (gen.emit! g "  (set! (deref (deref b)) (+ (deref (deref b)) d)))")
  (gen.emit! g "(define (take-in [x : In]) : i64 (+ x.tag (deref x.bx)))")
  (gen.emit! g "(define (read-in [x : (& In)]) : i64 (+ x.tag (deref x.bx)))")
  (gen.emit!
    g
    "(define (take-out [x : Out]) : i64 (+ x.id (take-in x.a) (deref (tuple-ref x.tp 1))))")
  (gen.emit!
    g
    "(define (read-out [x : (& Out)]) : i64 (+ x.id (read-in (& x.a)) (deref (tuple-ref x.tp 1))))")
  (gen.emit!
    g
    "(define (take-t [x : (Tuple (Box i64) In)]) : i64 (+ (take (tuple-ref x 0)) (take-in (tuple-ref x 1))))")
  (gen.emit!
    g
    "(define (read-t [x : (& (Tuple (Box i64) In))]) : i64 (+ (peek (& (tuple-ref x 0))) (read-in (& (tuple-ref x 1)))))")
  (gen.emit!
    g
    "(define (peek-slot [s : (& Slot)]) : i64 (match s [(Full bb n) (+ (deref bb) n)] [(Empty) 7]))")
  (gen.emit!
    g
    "(define (take-slot [s : Slot]) : i64 (match s [(Full bb n) (+ (take bb) n)] [(Empty) 7]))")
  (gen.emit! g ""))

;; Opens function `sc<index>`; returns its model.
(define (fn-open! [g : (&mut g gen.GenState)] [index : i64] [k : i64]) : Model
  (let
    [m : Model (new-model k)]
    [leaf : i64 0]
    (while (< leaf 6)
      (set! (array-ref m.vals leaf) (gen.gen-range! g 1 50))
      (+= leaf 1))
    (set! m.en (gen.gen-range! g 1 20))
    (gen.emit!
      g
      (str_cat.str-cat "(define (sc" (gen.num index) " [k : i64]) : i64"))
    (gen.emit! g "  (let")
    (line!
      g
      2
      (str_cat.str-cat
        "[o : Out "
        (ctor-text 6 (array-ref m.vals 0) (array-ref m.vals 1))
        "]"))
    (line!
      g
      2
      (str_cat.str-cat
        "[b : (Box i64) "
        (ctor-text 2 (array-ref m.vals 2) 0)
        "]"))
    (line!
      g
      2
      (str_cat.str-cat
        "[t : (Tuple (Box i64) In) "
        (ctor-text 8 (array-ref m.vals 3) (array-ref m.vals 4))
        "]"))
    (line!
      g
      2
      (str_cat.str-cat "[e : Slot " (ctor-text 9 (array-ref m.vals 5) m.en) "]"))
    (line! g 2 "[acc : i64 0]")
    m))

;; Closes the function; returns its result.
(define (fn-close! [g : (&mut g gen.GenState)] [m : (& m Model)]) : i64
  (line! g 2 "acc))")
  (gen.emit! g "")
  (if m.done
    m.ret
    m.acc))

(define (emit-main!
  [g : (&mut g gen.GenState)]
  [ks : (& ks (Array i64 6))]
  [count : i64]) : unit
  (let
    [j : i64 0]
    (gen.emit! g "(define (main) : i64")
    (gen.emit! g "  (tl_arena_poison_enable)")
    (gen.emit! g "  (let [out : i64 0]")
    (while (< j count)
      (gen.emit!
        g
        (str_cat.str-cat
          "    (set! out (mix out (sc"
          (gen.num j)
          " "
          (gen.num (array-ref ks j))
          ")))"))
      (+= j 1))
    (gen.emit! g "    (report out hits)")
    (gen.emit! g "    0))")))

;; The last boundary of the last function: insert a violation if none was.
(define (force-violation!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [c : Ctx]) : unit
  (when
    (and (= g.viol-scen 0) (not (try-violation! g m c 2 0 -1)))
    ;; Everything is initialized: move one place, then use it.
    (let
      [p : i64 (gen.gen-range! g 0 place-count)]
      [_inserted : bool false]
      (emit-op! g m c 2 op-take p 0 0)
      (set! _inserted (try-violation! g m c 2 0 -1)))))

(define (expect-text [out : i64] [hits : i64]) : String
  (str_cat.str-cat "out=" (gen.num out) " hits=" (gen.num hits)))

(define (generate! [g : (&mut g gen.GenState)]) : String
  (let
    [nfn : i64 (gen.gen-range! g 2 5)]
    [ks : (Array i64 6) (make-array i64 6)]
    [out : i64 0]
    [hits : i64 0]
    [j : i64 0]
    (set! g.viol-scen 0)
    (set! g.viol-block (gen.gen-range! g 1 40))
    (set! g.viol-class (gen.gen-range! g 0 8))
    (emit-prelude! g)
    (while (< j nfn)
      (let
        [k : i64 (gen.gen-range! g 0 10)]
        [m : Model (fn-open! g j k)]
        [c : Ctx (new-ctx 1)]
        [count : i64 (gen.gen-range! g 3 8)]
        [i : i64 0]
        (set! (array-ref ks j) k)
        (while (< i count)
          (viol-point! g (& m) c 2 0)
          (gen-item! g (&mut m) c 2 0)
          (+= i 1))
        (viol-point! g (& m) c 2 0)
        (when (= j (- nfn 1)) (force-violation! g (&mut m) c))
        (set! out (gen.mix out (fn-close! g (& m))))
        (set! hits (+ hits m.hits)))
      (+= j 1))
    (emit-main! g (& ks) nfn)
    (expect-text out hits)))

(define (generate [seed : i64]) : gen.Case
  (let
    [g : gen.GenState (gen.gen-init seed)]
    [expect : String (generate! (&mut g))]
    (gen.finish
      (& g)
      (class-name g.viol-class)
      (wrap-name g.viol-wrap)
      (class-code g.viol-class)
      expect)))