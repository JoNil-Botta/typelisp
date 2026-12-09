;; borrow - soundness-fuzz family 2 (#7859): shared and exclusive borrows
;; crossing moves and control flow.
;;
;; Extends the place_cf grammar and model with borrow constructs over the same
;; places: a let-bound `(& place)` / `(&mut place)` whose body ends with a use
;; of the reference, a reference chosen through an `if` join, a borrow held
;; across a loop whose guarded break/return arms may move the borrowed place
;; (the borrow is not used after the loop), a borrowed `match` on a tuple,
;; struct or enum, loops whose iterations each create their own borrow, and
;; holders: a let-bound reference or a lifetime-parameterized `ViewB` struct
;; built from a borrow of a nested Box leaf, read through after joins and
;; loops. The invalid twin may also inject a two-phase `&mut` argument
;; conflict (E0207) or a reference outliving its referent's scope (E0205).
;; Reads go through `(& T)` formals by explicit borrow, call-site auto-borrow
;; or shared reborrow of a `&mut`; writes go through `&mut` references and
;; explicit reborrows. Borrow bodies hold place_cf statements, joins, arms of
;; type `never` and loops, so a borrow crosses sibling and prefix partial
;; moves, joins, backedges and early exits.
;;
;; The model follows SPEC 3.10 and 4.7.2, not the compiler: a live shared
;; borrow denies moves and writes of every overlapping place (the borrowed
;; place, its prefixes and its extensions), a live mutable borrow denies every
;; direct access, disjoint siblings stay free, and a borrow is live at a point
;; when a later use of it follows on every path from that point.
(import gen)
(import place_cf)
(import stdlib.str_cat)

;; A let-bound `&mut` needs a projected place (SPEC 3.10): not the whole
;; register-resident local `b`, and the aggregate roots stay shared-only.
(define (mut-place? [p : i64]) : bool
  (or (< p 2) (= p 3) (= p 4) (= p 5) (= p 7) (= p 9)))

(define (borrowable?
  [m : (& m place_cf.Model)]
  [c : place_cf.Ctx]
  [p : i64]
  [mut : bool]) : bool
  (let
    [mask : i64 (place_cf.place-mask p)]
    (and
      (place_cf.mask-init? m mask)
      (= (bit-and mask c.deny-read) 0)
      (or (not mut) (and (mut-place? p) (= (bit-and mask c.deny) 0))))))

(define (pick-place!
  [g : (&mut g gen.GenState)]
  [m : (& m place_cf.Model)]
  [c : place_cf.Ctx]
  [mut : bool]) : i64
  (let
    [p : i64 -1]
    [tries : i64 0]
    (while (and (< p 0) (< tries 12))
      (let
        [q : i64 (gen.gen-range! g 0 place_cf.place-count)]
        (when (borrowable? m c q mut) (set! p q)))
      (+= tries 1))
    p))

(define (fresh-id! [g : (&mut g gen.GenState)]) : i64
  (set! g.names (+ g.names 1))
  g.names)

;; The context inside a new live borrow of `mask`; `id` names the reference
;; (-1 for pattern bindings) and `tgt` the place it reads at run time.
(define (enter
  [c : place_cf.Ctx]
  [mask : i64]
  [mut : bool]
  [id : i64]
  [tgt : i64]
  [wrap : i64]) : place_cf.Ctx
  (let
    [bc : place_cf.Ctx c]
    (if mut
      (begin
        (set! bc.deny-read (bit-or c.deny-read mask))
        (set! bc.ldeny-read (bit-or c.ldeny-read mask)))
      (begin
        (set! bc.deny (bit-or c.deny mask))
        (set! bc.ldeny (bit-or c.ldeny mask))))
    (set! bc.nb (+ c.nb 1))
    (set! bc.ref-id id)
    (set! bc.ref-tgt tgt)
    (set! bc.ref-mut mut)
    (set! bc.live true)
    (set! bc.bctx true)
    (set! bc.wrap wrap)
    (set! bc.hot (place_cf.sibling tgt))
    (set! bc.view false)
    (set! bc.no-deref false)
    bc))

(define (ref-open [id : i64] [mut : bool] [p : i64]) : String
  (str_cat.str-cat
    "(let [r"
    (gen.num id)
    (if mut
      " (&mut "
      " (& ")
    (place_cf.place-path p)
    ")]"))

;; The last use of the reference that closes a borrow body.
(define (emit-final-use!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]) : unit
  (if (and c.ref-mut (< c.ref-tgt 5) (< (gen.gen-range! g 0 2) 1))
    (place_cf.emit-op!
      g
      m
      c
      n
      place_cf.op-ref-move-bump
      c.ref-tgt
      (gen.gen-range! g 1 20)
      0)
    (place_cf.emit-ref-read! g m c n)))

(define (gen-b-body!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]
  [depth : i64]
  [count : i64]) : unit
  (let
    [j : i64 0]
    (while (< j count)
      (place_cf.viol-point! g m c n 0)
      (gen-b-item! g m c n depth)
      (+= j 1))
    (place_cf.viol-point! g m c n 0)))

;; `(let [rN (& place)] body... last-use)` or the `&mut` form.
(define (gen-borrow-let!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]
  [depth : i64]) : unit
  (let
    [mut : bool (< (gen.gen-range! g 0 5) 2)]
    [p : i64 (pick-place! g m c mut)]
    (if (< p 0)
      (place_cf.gen-simple! g m c n)
      (let
        [id : i64 (fresh-id! g)]
        [bc : place_cf.Ctx
          (enter c (place_cf.place-mask p) mut id p place_cf.wrap-borrow-let)]
        (place_cf.line! g n (ref-open id mut p))
        (gen-b-body! g m bc (+ n 1) (+ depth 1) (gen.gen-range! g 1 5))
        (emit-final-use! g m bc (+ n 1))
        (place_cf.line! g (+ n 1) ")")))))

;; `(let [rN (if (< k C) (& p1) (& p2))] ...)`: both places stay borrowed.
(define (gen-borrow-join!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]
  [depth : i64]) : unit
  (let
    [in-pair : bool (< (gen.gen-range! g 0 3) 1)]
    [p1 : i64
      (if in-pair
        5
        (gen.gen-range! g 0 5))]
    [p2 : i64
      (if in-pair
        7
        (% (+ p1 (gen.gen-range! g 1 5)) 5))]
    [cv : i64 (gen.gen-range! g 0 10)]
    (if (and (borrowable? m c p1 false) (borrowable? m c p2 false))
      (let
        [id : i64 (fresh-id! g)]
        [tgt : i64
          (if (< m.k cv)
            p1
            p2)]
        [bc : place_cf.Ctx
          (enter
            c
            (bit-or (place_cf.place-mask p1) (place_cf.place-mask p2))
            false
            id
            tgt
            place_cf.wrap-borrow-join)]
        (place_cf.line!
          g
          n
          (str_cat.str-cat
            "(let [r"
            (gen.num id)
            " (if (< k "
            (gen.num cv)
            ") (& "
            (place_cf.place-path p1)
            ") (& "
            (place_cf.place-path p2)
            "))]"))
        (gen-b-body! g m bc (+ n 1) (+ depth 1) (gen.gen-range! g 1 5))
        (emit-final-use! g m bc (+ n 1))
        (place_cf.line! g (+ n 1) ")"))
      (gen-borrow-let! g m c n depth))))

;; A borrow held across a loop and not used after it: the body is live (it
;; starts with a use of the reference and reaches the backedge), the guarded
;; break and return arms are not, so they may move the borrowed place.
(define (gen-borrow-loop!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]) : unit
  (let
    [mut : bool (< (gen.gen-range! g 0 3) 1)]
    [p : i64 (pick-place! g m c mut)]
    (if (< p 0)
      (place_cf.gen-simple! g m c n)
      (let
        [id : i64 (fresh-id! g)]
        [bc : place_cf.Ctx
          (enter c (place_cf.place-mask p) mut id p place_cf.wrap-borrow-loop)]
        (set! bc.loop-ref true)
        (set! bc.hot p)
        (place_cf.line! g n (ref-open id mut p))
        (place_cf.gen-loop! g m bc (+ n 1))
        (place_cf.line! g (+ n 1) ")")))))

;; `(match (& place) [pattern body... use-of-bindings] ...)`: the bindings
;; are shared references into the place (SPEC 4.7.2), live to the arm's end.
(define (gen-borrowed-match!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]
  [depth : i64]) : unit
  (let
    [r : i64 (gen.gen-range! g 0 4)]
    [x : i64 (cond [(= r 0) 5] [(= r 1) 7] [(= r 2) 8] [else 9])]
    (if (not (borrowable? m c x false))
      (gen-borrow-let! g m c n depth)
      (let
        [entry : place_cf.Model (deref m)]
        [id : i64 (fresh-id! g)]
        [bc : place_cf.Ctx
          (enter
            c
            (place_cf.place-mask x)
            false
            -1
            x
            place_cf.wrap-borrowed-match)]
        (place_cf.line!
          g
          n
          (str_cat.str-cat "(match (& " (place_cf.place-path x) ")"))
        (place_cf.line!
          g
          (+ n 1)
          (cond
            [(= x 8)
              (str_cat.str-cat "[(tuple x" (gen.num id) " y" (gen.num id) ")")]
            [(= x 9)
              (str_cat.str-cat "[(Full bb" (gen.num id) " n" (gen.num id) ")")]
            [else
              (str_cat.str-cat "[(In tg" (gen.num id) " bx" (gen.num id) ")")]))
        (gen-b-body! g m bc (+ n 2) (+ depth 1) (gen.gen-range! g 0 4))
        (place_cf.line!
          g
          (+ n 2)
          (str_cat.str-cat
            (place_cf.acc-line
              (cond
                [(= x 8)
                  (str_cat.str-cat
                    "(+ (deref x"
                    (gen.num id)
                    ") (read-in y"
                    (gen.num id)
                    "))")]
                [(= x 9)
                  (str_cat.str-cat
                    "(+ (deref bb"
                    (gen.num id)
                    ") n"
                    (gen.num id)
                    ")")]
                [else
                  (str_cat.str-cat
                    "(+ tg"
                    (gen.num id)
                    " (deref bx"
                    (gen.num id)
                    "))")]))
            "]"))
        (place_cf.apply! m place_cf.op-read x 0 0)
        ;; The enum is always `Full` when initialized (every constructor the
        ;; grammar emits is `Full`), so the `Empty` arm is generated dead and
        ;; only joins the static state.
        (when
          (= x 9)
          (let
            [dead : place_cf.Model entry]
            [dc : place_cf.Ctx (place_cf.unlive bc)]
            (set! dead.live false)
            (set! dead.journal false)
            (place_cf.line! g (+ n 1) "[(Empty)")
            (gen-b-body!
              g
              (&mut dead)
              dc
              (+ n 2)
              (+ depth 1)
              (gen.gen-range! g 0 3))
            (place_cf.line! g (+ n 2) "unit]")
            (place_cf.join-stat! m (& dead) place_cf.why-join)))
        (place_cf.line! g (+ n 1) ")")))))

;; The other Box leaf under the same root as Box leaf `p`, or -1. A holder is
;; only reassigned within its root: the checker types a reference binding
;; with its referent's root, so a borrow of another root does not fit it.
(define (same-root-leaf [p : i64]) : i64
  (cond [(< p 2) (- 1 p)] [(> p 2) (- 7 p)] [else -1]))

;; A holder: `(let [rN (& leaf)] ...)` or a lifetime-parameterized struct
;; `(let [vN (ViewB (& leaf))] ...)` holding a shared borrow of a Box leaf,
;; read through `rN` / `vN.r` in its body and at its end. Outside loops a
;; `(when (< k C) (set! rN (& leaf2)))` may first move it to the other leaf of
;; the same root, so later reads see the leaf the taken path chose and both
;; leaves stay borrowed. Before that join the first leaf is not borrowed on
;; every path, so no conflict with it is inserted there. Its body is where the
;; invalid twin may assign an inner-scope borrow to the holder (E0205).
(define (gen-holder!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]
  [depth : i64]) : unit
  (let
    [view : bool (< (gen.gen-range! g 0 2) 1)]
    [p : i64 (gen.gen-range! g 0 5)]
    [q : i64 (same-root-leaf p)]
    [cv : i64 (gen.gen-range! g 0 10)]
    (cond
      [(not (borrowable? m c p false)) (place_cf.gen-simple! g m c n)]
      [else
        ;; No reassignment inside a loop body: a struct built from borrows
        ;; chosen across a join inside `while` is falsely rejected (E0205,
        ;; #11144).
        (when
          (or
            c.in-loop
            (< q 0)
            (not (borrowable? m c q false))
            (< (gen.gen-range! g 0 2) 1))
          (set! q -1))
        (let
          [id : i64 (fresh-id! g)]
          [mask : i64
            (bit-or
              (place_cf.place-mask p)
              (if (< q 0)
                0
                (place_cf.place-mask q)))]
          [bc : place_cf.Ctx
            (enter
              c
              mask
              false
              id
              p
              (if view
                place_cf.wrap-view
                place_cf.wrap-holder))]
          (set! bc.view view)
          (set! bc.hold-id id)
          (set! bc.hold-view view)
          (set! bc.no-deref (and (>= q 0) (not view)))
          (place_cf.line!
            g
            n
            (str_cat.str-cat
              "(let ["
              (if view
                "v"
                "r")
              (gen.num id)
              (if view
                " (ViewB (& "
                " (& ")
              (place_cf.place-path p)
              (if view
                "))]"
                ")]")))
          (when
            (>= q 0)
            (let
              [pre : place_cf.Ctx bc]
              (set! pre.ldeny c.ldeny)
              (gen-b-body! g m pre (+ n 1) (+ depth 1) (gen.gen-range! g 0 3))
              (place_cf.line!
                g
                (+ n 1)
                (str_cat.str-cat
                  "(when (< k "
                  (gen.num cv)
                  ") (set! "
                  (if view
                    "v"
                    "r")
                  (gen.num id)
                  (if view
                    ".r (& "
                    " (& ")
                  (place_cf.place-path q)
                  ")))"))
              (when (< m.k cv) (set! bc.ref-tgt q))))
          (gen-b-body! g m bc (+ n 1) (+ depth 1) (gen.gen-range! g 1 4))
          (emit-final-use! g m bc (+ n 1))
          (place_cf.line! g (+ n 1) ")"))])))

;; A loop whose body creates a borrow per iteration.
(define (gen-b-loop!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]
  [depth : i64]) : unit
  (let
    [frame : place_cf.LoopFrame (place_cf.loop-open! g m c n)]
    [lc : place_cf.Ctx (place_cf.loop-ctx c)]
    [count : i64 (gen.gen-range! g 1 5)]
    [j : i64 0]
    (while (< j count)
      (place_cf.viol-point! g m lc (+ n 2) 0)
      (let
        [r : i64 (gen.gen-range! g 0 7)]
        (cond
          [(>= m.jn 40) unit]
          [(< r 2) (place_cf.gen-loop-item! g m lc (+ n 2))]
          [(< r 4) (gen-borrow-let! g m lc (+ n 2) depth)]
          [(< r 5) (gen-borrowed-match! g m lc (+ n 2) depth)]
          [(< r 6) (gen-holder! g m lc (+ n 2) depth)]
          [else (place_cf.gen-simple! g m lc (+ n 2))]))
      (+= j 1))
    (place_cf.loop-close! g m lc n frame)))

(define (gen-b-item!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]
  [n : i64]
  [depth : i64]) : unit
  (let
    [r : i64 (gen.gen-range! g 0 12)]
    [nest : bool (< depth place_cf.max-depth)]
    [top : i64
      (if (= c.nb 0)
        (gen.gen-range! g 0 10)
        0)]
    (cond
      [c.in-loop
        (if (and (< r 3) (< c.nb 2) (< m.jn 40))
          (gen-borrow-let! g m c n depth)
          (place_cf.gen-simple! g m c n))]
      [(and (= c.nb 0) (< top 1)) (gen-holder! g m c n depth)]
      [(= c.nb 0)
        (cond
          [(< r 2) (place_cf.gen-item! g m c n depth)]
          [(< r 5) (gen-borrow-let! g m c n depth)]
          [(< r 6) (gen-borrow-join! g m c n depth)]
          [(< r 8) (gen-borrow-loop! g m c n)]
          [(< r 10) (gen-borrowed-match! g m c n depth)]
          [else (gen-b-loop! g m c n depth)])]
      [(< r 5) (place_cf.gen-simple! g m c n)]
      [(and nest (< r 6)) (place_cf.gen-branch! g m c n false false depth)]
      [(and nest (< r 7)) (place_cf.gen-branch! g m c n false true depth)]
      [(and nest (< r 8)) (place_cf.gen-branch! g m c n true (= depth 0) depth)]
      [(< r 9) (place_cf.gen-loop! g m c n)]
      [(and (< r 10) (< c.nb 2)) (gen-borrow-let! g m c n depth)]
      [(and (< r 11) (< c.nb 2)) (gen-borrowed-match! g m c n depth)]
      [else (place_cf.gen-simple! g m c n)])))

;; The last boundary of the last function: when no violation was inserted,
;; open a borrow and insert a conflicting access inside it.
(define (force-violation!
  [g : (&mut g gen.GenState)]
  [m : (&mut m place_cf.Model)]
  [c : place_cf.Ctx]) : unit
  (when
    (= g.viol-scen 0)
    (let
      [p : i64 (pick-place! g m c false)]
      [bc : place_cf.Ctx c]
      [_inserted : bool false]
      (set! bc.bctx true)
      (if (< p 0)
        ;; Nothing is initialized: a borrow of a moved place.
        (set! _inserted (place_cf.try-violation! g m bc 2 0 -1))
        (let
          [id : i64 (fresh-id! g)]
          [lc : place_cf.Ctx
            (enter
              c
              (place_cf.place-mask p)
              false
              id
              p
              place_cf.wrap-borrow-let)]
          (place_cf.line! g 2 (ref-open id false p))
          (set! _inserted (place_cf.try-violation! g m lc 3 0 -1))
          (emit-final-use! g m lc 3)
          (place_cf.line! g 3 ")"))))))

(define (generate! [g : (&mut g gen.GenState)]) : String
  (let
    [nfn : i64 (gen.gen-range! g 2 5)]
    [ks : (Array i64 6) (make-array i64 6)]
    [out : i64 0]
    [hits : i64 0]
    [j : i64 0]
    [target : i64 (gen.gen-range! g 0 11)]
    (set! g.viol-scen 0)
    (set! g.viol-block (gen.gen-range! g 1 16))
    ;; Target classes: the borrow conflicts 8-13, a use in a diverging arm
    ;; (5) and a use after a move (0), both inside a borrow construct, the
    ;; scope escapes 14-15 and the two-phase conflict 16.
    (set!
      g.viol-class
      (cond
        [(< target 6) (+ 8 target)]
        [(= target 6) 5]
        [(= target 7) 0]
        [else (+ 6 target)]))
    (place_cf.emit-prelude! g)
    (gen.emit! g "(defstruct ViewB (:lifetimes a) (r (& a (Box i64))))")
    (gen.emit!
      g
      "(define (bump2 [b : (&mut (Box i64))] [d : i64]) : i64 (bump b d) d)")
    (gen.emit! g "")
    (while (< j nfn)
      (let
        [k : i64 (gen.gen-range! g 0 10)]
        [m : place_cf.Model (place_cf.fn-open! g j k)]
        [c : place_cf.Ctx (place_cf.new-ctx 2)]
        [count : i64 (gen.gen-range! g 3 7)]
        (set! (array-ref ks j) k)
        (gen-b-body! g (&mut m) c 2 0 count)
        (when (= j (- nfn 1)) (force-violation! g (&mut m) c))
        (set! out (gen.mix out (place_cf.fn-close! g (& m))))
        (set! hits (+ hits m.hits)))
      (+= j 1))
    (place_cf.emit-main! g (& ks) nfn)
    (place_cf.expect-text out hits)))

(define (generate [seed : i64]) : gen.Case
  (let
    [g : gen.GenState (gen.gen-init seed)]
    [expect : String (generate! (&mut g))]
    (gen.finish
      (& g)
      (place_cf.class-name g.viol-class)
      (place_cf.wrap-name g.viol-wrap)
      (place_cf.class-code g.viol-class)
      expect)))