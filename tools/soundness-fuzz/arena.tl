;; arena - soundness-fuzz family 4: arena lifetimes, rewind and escape (#7861).
;;
;; Programs nest `with-arena` regions, build Box-backed aggregates in them,
;; store region-tied references two aggregate levels deep (struct in struct,
;; enum over tuple over struct) chosen across an `if`/`match` join, leave a
;; region through a loop `break`/`continue` or an early `return`, and use a
;; first-class arena: `in-arena`, phase rewind, `with-escape`/`with-scratch`
;; clone-out, helpers taking it bare or branded, and `destroy-safe!`.
;;
;; Oracle: a canary. A value is copied out (a scalar, or a clone-out result),
;; or kept in an outer region or an earlier phase; then the region ends or
;; rewinds, and a new allocation with different contents reuses its memory
;; (arena poisoning is on); then the kept value is read through `canary`,
;; which counts a match as 1 hit and a mismatch as 1000. The model computes
;; every expected value, so a clobbered read changes `out` and `hits`.
;;
;; Invalid twins move a region-tied value out of its region (outer binding,
;; aggregate field, enum, closure, `with-arena` result, clone-out of a
;; reference), use a value after its phase rewind or its arena's destroy, or
;; are the #8171/#8173 shapes (forged handle, bare-parameter escape), which
;; are rejected today; their class names carry the issue number.
(import gen)
(import stdlib.str_cat)
(import stdlib.string)

;; Violation classes.
;; The model's fold, identical to the `mix` the generated program defines
;; (unlike `gen.mix` it folds bits above 20 back in, so a clobbered high half
;; changes `out`).
(define (pmix [a : i64] [x : i64]) : i64
  (bit-and (+ (* a 3) x (shr x 20)) 1048575))

(define v-escape-local : i64
  0)
(define v-escape-field : i64
  1)
(define v-escape-tuple : i64
  2)
(define v-escape-enum : i64
  3)
(define v-escape-closure : i64
  4)
(define v-escape-ref-closure : i64
  5)
(define v-escape-result : i64
  6)
(define v-escape-in-arena : i64
  7)
(define v-clone-ref : i64
  8)
(define v-use-after-rewind : i64
  9)
(define v-use-after-destroy : i64
  10)
(define v-forged-8171 : i64
  11)
(define v-bare-return-8173 : i64
  12)
(define v-bare-store-8173 : i64
  13)
(define v-region-return : i64
  14)
(define class-count : i64
  15)

;; Block kinds.
(define b-region : i64
  0)
(define b-phase : i64
  1)
(define b-escape : i64
  2)
(define b-helper : i64
  3)

;; Per-scenario model: the accumulator, the canary hit count, and the early
;; return. `live` turns false once the scenario has returned.
(defstruct AModel
  (acc i64)
  (hits i64)
  (live bool)
  (ret i64))

(define (m-acc! [m : (&mut m AModel)] [x : i64]) : unit
  (when m.live (set! m.acc (pmix m.acc x))))

;; A canary read: one hit, and the value read joins the accumulator.
(define (m-canary! [m : (&mut m AModel)] [x : i64]) : unit
  (when m.live (set! m.hits (+ m.hits 1)) (set! m.acc (pmix m.acc x))))

(define (m-return! [m : (&mut m AModel)] [value : i64]) : unit
  (when m.live (set! m.ret value) (set! m.live false)))

(define (nm [prefix : (& prefix str)] [id : i64]) : String
  (str_cat.str-cat (string.copy prefix) (gen.num id)))

(define (deep-text [cell : (& cell str)] [n : i64] [m : i64]) : String
  (str_cat.str-cat
    "(Deep (View (& "
    (string.copy cell)
    ") "
    (gen.num n)
    ") "
    (gen.num m)
    ")"))

;; Arm 0 is `(One view)`, arm 1 `(Two (tuple n view))`; the view's count is
;; `n` too, and `psum` reads the arm's count plus a Cell field.
(define (pick-text [arm : i64] [cell : (& cell str)] [n : i64]) : String
  (if (= arm 0)
    (str_cat.str-cat "(One (View (& " (string.copy cell) ") " (gen.num n) "))")
    (str_cat.str-cat
      "(Two (tuple "
      (gen.num n)
      " (View (& "
      (string.copy cell)
      ") "
      (gen.num n)
      ")))")))

(define (class-name [class : i64]) : String
  (cond
    [(= class v-escape-local) "arena-escape-local"]
    [(= class v-escape-field) "arena-escape-field"]
    [(= class v-escape-tuple) "arena-escape-tuple"]
    [(= class v-escape-enum) "arena-escape-enum"]
    [(= class v-escape-closure) "arena-escape-closure"]
    [(= class v-escape-ref-closure) "arena-escape-ref-closure"]
    [(= class v-escape-result) "arena-escape-result"]
    [(= class v-escape-in-arena) "arena-escape-in-arena"]
    [(= class v-clone-ref) "arena-clone-ref"]
    [(= class v-use-after-rewind) "arena-use-after-rewind"]
    [(= class v-use-after-destroy) "arena-use-after-destroy"]
    [(= class v-forged-8171) "arena-forged-8171"]
    [(= class v-bare-return-8173) "arena-bare-return-8173"]
    [(= class v-bare-store-8173) "arena-bare-store-8173"]
    [else "arena-region-return"]))

(define (class-code [class : i64]) : String
  (cond
    [(or (= class v-use-after-rewind) (= class v-use-after-destroy)) "E0208"]
    [(= class v-forged-8171) "E0221"]
    [else "E0205"]))

;; Classes injected inside a region block, after its join.
(define (region-class? [class : i64]) : bool
  (or (<= class v-clone-ref) (= class v-forged-8171)))

;; Classes injected as a top-level definition.
(define (top-class? [class : i64]) : bool
  (or
    (= class v-bare-return-8173)
    (= class v-bare-store-8173)
    (= class v-region-return)))

;; The injected line for a region class; `id` names the block's region
;; values `ca<id>` (a Cell) and `dx<id>` (a Deep view of one).
(define (region-snippet [class : i64] [id : i64]) : String
  (cond
    [(= class v-escape-local) "(set! hb (box 9))"]
    [(= class v-escape-field) "(set! ho.cell (Cell 1 (box 8)))"]
    [(= class v-escape-tuple) "(set! ho.tp (tuple 6 (box 8)))"]
    [(= class v-escape-enum) "(set! he (Full (box 8) 1))"]
    [(= class v-escape-closure)
      (str_cat.str-cat
        "(set! hf (lambda () : i64 (deref "
        (nm "ca" id)
        ".bx)))")]
    [(= class v-escape-ref-closure)
      (str_cat.str-cat
        "(set! hf (lambda () : i64 (deref "
        (nm "dx" id)
        ".v.r.bx)))")]
    [(= class v-escape-result)
      "(set! acc (mix acc (deref (with-arena vr (box 3)))))"]
    [(= class v-escape-in-arena) "(set! hb (in-arena s (box 3)))"]
    [(= class v-clone-ref)
      (str_cat.str-cat "(let [vx (with-escape s (& " (nm "ca" id) "))] unit)")]
    [else "(set! acc (mix acc (deref (in-arena (arena.Arena 12345) (box 1)))))"]))

(define (top-snippet [class : i64]) : String
  (cond
    [(= class v-bare-return-8173)
      "(define (leak-ret [a : arena.Arena]) : (Box i64) (in-arena a (box 7)))"]
    [(= class v-bare-store-8173)
      "(define (leak-store [a : arena.Arena] [h : (&mut Cell)]) : unit (set! h.bx (in-arena a (box 7))))"]
    [else
      "(define (leak-region [v : i64]) : (Box i64) (with-arena vr (box v)))"]))

;; Injects the invalid line when this is the chosen block.
(define (maybe-violate!
  [g : (&mut g gen.GenState)]
  [here : bool]
  [text : String]
  [wrap : i64]) : unit
  (when here (set! g.viol-wrap wrap) (gen.emit-bad! g text)))

;; ---------------------------------------------------------------------------
;; Blocks
;; A `with-arena` region (optionally the body of a counted loop) holding two
;; Cells, a Deep view and a Pick enum chosen across an if/match join, read
;; through helpers, then an optional loop exit, early return, nested region
;; reading the outer view, and churn region reusing the memory, and finally a
;; canary read of the outer region's values.
(define (gen-region!
  [g : (&mut g gen.GenState)]
  [m : (&mut m AModel)]
  [k : i64]
  [id : i64]
  [violate : bool]) : unit
  (let
    [looped : bool (< (gen.gen-range! g 0 3) 1)]
    [n : i64 (gen.gen-range! g 2 5)]
    [exit-at : i64 (gen.gen-range! g 1 (+ n 2))]
    [exit-kind : i64 (gen.gen-range! g 0 3)]
    [early : bool (< (gen.gen-range! g 0 4) 1)]
    [k2 : i64 (gen.gen-range! g 0 10)]
    [inner : bool (< (gen.gen-range! g 0 2) 1)]
    [churn : bool (< (gen.gen-range! g 0 3) 2)]
    [k1 : i64 (gen.gen-range! g 0 10)]
    [a1 : i64 (gen.gen-range! g 1 40)]
    [a2 : i64 (gen.gen-range! g 1 40)]
    [b1 : i64 (gen.gen-range! g 1 40)]
    [b2 : i64 (gen.gen-range! g 1 40)]
    [x1 : i64 (gen.gen-range! g 1 20)]
    [y1 : i64 (gen.gen-range! g 1 20)]
    [x2 : i64 (gen.gen-range! g 1 20)]
    [y2 : i64 (gen.gen-range! g 1 20)]
    [z1 : i64 (gen.gen-range! g 1 20)]
    [z3 : i64 (gen.gen-range! g 1 20)]
    [c2 : i64 (gen.gen-range! g 1 40)]
    ;; A loop body cannot build the views across a join (false E0205
    ;; rejection, #11144), so a looped region takes the `ca` arms. Restore
    ;; the join for looped regions when #11144 is fixed.
    [pick-a : bool (or looped (< k k1))]
    [vi : String (nm "vi" id)]
    [ca : String (nm "ca" id)]
    [cb : String (nm "cb" id)]
    [dx : String (nm "dx" id)]
    [px : String (nm "px" id)]
    [deep-a : String (deep-text (& ca) x1 y1)]
    [pick-0 : String (pick-text 0 (& ca) z1)]
    [pick-1 : String
      (pick-text
        1
        (if looped
          (& ca)
          (& cb))
        z3)]
    ;; At iteration i, `ca`'s Box holds a2 + i.
    [vs0 : i64
      (if pick-a
        (+ y1 x1 a1 a2)
        (+ y2 x2 b1 b2))]
    [ps0 : i64
      (cond
        [(= (% k 3) 0) (+ z1 a1)]
        [(= (% k 3) 1)
          (+
            z3
            (if looped
              a2
              b2))]
        [else 0])]
    [ps-step : i64
      (if (and looped (= (% k 3) 1))
        1
        0)]
    [vi-mul : i64
      (if pick-a
        2
        1)]
    (when
      looped
      (gen.emit!
        g
        (str_cat.str-cat
          "    (let ["
          (string.copy (& vi))
          " : i64 0] (while (< "
          (string.copy (& vi))
          " "
          (gen.num n)
          ") (+= "
          (string.copy (& vi))
          " 1)")))
    (gen.emit! g (str_cat.str-cat "    (with-arena " (nm "r" id)))
    (gen.emit!
      g
      (str_cat.str-cat
        "      (let ["
        (string.copy (& ca))
        " : Cell (Cell "
        (gen.num a1)
        " (box "
        (if looped
          (str_cat.str-cat "(+ " (gen.num a2) " " (string.copy (& vi)) ")")
          (gen.num a2))
        "))]"))
    (gen.emit!
      g
      (str_cat.str-cat
        "        ["
        (string.copy (& cb))
        " : Cell (Cell "
        (gen.num b1)
        " (box "
        (gen.num b2)
        "))]"))
    (gen.emit!
      g
      (str_cat.str-cat
        "        ["
        (string.copy (& dx))
        " : (Deep "
        (nm "r" id)
        ") "
        (if looped
          deep-a
          (str_cat.str-cat
            "(if (< k "
            (gen.num k1)
            ") "
            deep-a
            " "
            (deep-text (& cb) x2 y2)
            ")"))
        "]"))
    (gen.emit!
      g
      (str_cat.str-cat
        "        ["
        (string.copy (& px))
        " : (Pick "
        (nm "r" id)
        ") "
        (cond
          [(not looped)
            (str_cat.str-cat
              "(match (% k 3) [0 "
              pick-0
              "] [1 "
              pick-1
              "] [_ (Nil)])")]
          [(= (% k 3) 0) pick-0]
          [(= (% k 3) 1) pick-1]
          [else "(Nil)"])
        "]"))
    (maybe-violate!
      g
      violate
      (str_cat.str-cat "        " (region-snippet g.viol-class id))
      (if looped
        1
        0))
    (gen.emit!
      g
      (str_cat.str-cat
        "        (set! acc (mix acc (vsum (& "
        (string.copy (& dx))
        "))))"))
    (gen.emit!
      g
      (str_cat.str-cat
        "        (set! acc (mix acc (psum (& "
        (string.copy (& px))
        "))))"))
    (when
      (and looped (> exit-kind 0))
      (gen.emit!
        g
        (str_cat.str-cat
          "        (when (= "
          (string.copy (& vi))
          " "
          (gen.num exit-at)
          ") ("
          (if (= exit-kind 1)
            "break"
            "continue")
          "))")))
    (when
      early
      (gen.emit!
        g
        (str_cat.str-cat
          "        (when (< k "
          (gen.num k2)
          ") (return (mix acc (deref "
          (string.copy (& dx))
          ".v.r.bx))))")))
    (when
      inner
      (gen.emit!
        g
        (str_cat.str-cat
          "        (with-arena "
          (nm "ri" id)
          " (let ["
          (nm "cc" id)
          " : Cell (Cell 1 (box "
          (gen.num c2)
          "))] (set! acc (mix acc (+ (deref "
          (nm "cc" id)
          ".bx) (deref "
          (string.copy (& dx))
          ".v.r.bx))))))")))
    (when
      churn
      (gen.emit!
        g
        (str_cat.str-cat
          "        (with-arena "
          (nm "rc" id)
          " (let ["
          (nm "cd" id)
          " : Cell (Cell 7777 (box 8888))] ["
          (nm "ce" id)
          " : String (string.int->string 99999)] (set! acc (mix acc (+ (deref "
          (nm "cd" id)
          ".bx) (string.string-length (& "
          (nm "ce" id)
          ")))))))")))
    (gen.emit!
      g
      (str_cat.str-cat
        "        (set! acc (mix acc (canary "
        (if looped
          (str_cat.str-cat
            "(+ "
            (gen.num (+ a2 vs0))
            " (* "
            (gen.num vi-mul)
            " "
            (string.copy (& vi))
            "))")
          (gen.num (+ a2 vs0)))
        " (+ (deref "
        (string.copy (& ca))
        ".bx) (vsum (& "
        (string.copy (& dx))
        "))))))))"
        (if looped
          "))"
          "")))
    ;; Model: replay each executed iteration (a single pass when not looped).
    (let
      [i : i64
        (if looped
          1
          0)]
      [last : i64
        (if looped
          n
          0)]
      [running : bool true]
      (while (and running (<= i last) m.live)
        (let
          [dbx : i64
            (if pick-a
              (+ a2 i)
              b2)]
          [vs : i64 (+ vs0 (* (- vi-mul 1) i))]
          [skip : bool false]
          (m-acc! m vs)
          (m-acc! m (+ ps0 (* ps-step i)))
          (when
            (and looped (> exit-kind 0) (= i exit-at))
            (set! skip true)
            (when (= exit-kind 1) (set! running false)))
          (when
            (not skip)
            (when (and early (< k k2)) (m-return! m (pmix m.acc dbx)))
            (when inner (m-acc! m (+ c2 dbx)))
            (when churn (m-acc! m 8893))
            (m-canary! m (+ a2 i vs))))
        (+= i 1)))))

;; A phase of the scenario arena `s`: allocate (directly and through the
;; branded helper), copy a scalar out, rewind, reuse the memory, then read the
;; copy and the pre-phase value `sv`.
;; Box payloads allocated through `in-arena` carry an explicit `i64` cast: an
;; `in-arena` body ignores the expected type, so a bare literal would be a
;; 4-byte payload read as 8 (soundness bug #11143). Drop the casts here and
;; at the `sv` binding when #11143 is fixed, so the fuzzer watches for it.
(define (gen-phase!
  [g : (&mut g gen.GenState)]
  [m : (&mut m AModel)]
  [sv : i64]
  [id : i64]
  [violate : bool]) : unit
  (let
    [a : i64 (gen.gen-range! g 1 60)]
    [b : i64 (gen.gen-range! g 1 60)]
    [q : i64 (+ a b 1)]
    (gen.emit!
      g
      (str_cat.str-cat
        "    (let ["
        (nm "ph" id)
        " : arena.ArenaPhase (arena.phase s)]"))
    (gen.emit!
      g
      (str_cat.str-cat
        "      ["
        (nm "t" id)
        " : (Box i64) (in-arena s (box (cast "
        (gen.num a)
        " : i64)))]"))
    (gen.emit!
      g
      (str_cat.str-cat "      [" (nm "u" id) " (mkcell (& s) " (gen.num b) ")]"))
    (gen.emit!
      g
      (str_cat.str-cat
        "      ["
        (nm "q" id)
        " : i64 (+ (deref "
        (nm "t" id)
        ") (deref "
        (nm "u" id)
        ".bx))]"))
    (gen.emit!
      g
      (str_cat.str-cat "      (arena.rewind-safe! " (nm "ph" id) ")"))
    (maybe-violate!
      g
      violate
      (str_cat.str-cat "      (set! acc (mix acc (deref " (nm "t" id) ")))")
      2)
    (gen.emit! g "      (in-arena s (Cell 6666 (box 5555)))")
    (gen.emit!
      g
      (str_cat.str-cat
        "      (set! acc (mix acc (canary "
        (gen.num (+ q sv))
        " (+ "
        (nm "q" id)
        " (deref sv))))))"))
    (m-canary! m (+ q sv))))

;; Clone-out: `with-escape` from `s` and `with-scratch` results, then
;; allocations that reuse the rewound scratch memory, then a canary read.
(define (gen-escape!
  [g : (&mut g gen.GenState)]
  [m : (&mut m AModel)]
  [id : i64]) : unit
  (let
    [a : i64 (gen.gen-range! g 1 100000)]
    [b : i64 (gen.gen-range! g 1 60)]
    [c : i64 (gen.gen-range! g 1 60)]
    [d : i64 (gen.gen-range! g 1 60)]
    [e : i64 (gen.gen-range! g 1 60)]
    (gen.emit!
      g
      (str_cat.str-cat
        "    (let ["
        (nm "e" id)
        " : String (with-escape s (string.int->string "
        (gen.num a)
        "))]"))
    (gen.emit!
      g
      (str_cat.str-cat
        "      ["
        (nm "f" id)
        " : Cell (with-escape s (Cell "
        (gen.num b)
        " (box "
        (gen.num c)
        ")))]"))
    (gen.emit!
      g
      (str_cat.str-cat
        "      ["
        (nm "w" id)
        " : Slot (with-scratch (Full (box "
        (gen.num d)
        ") "
        (gen.num e)
        "))]"))
    (gen.emit! g "      (in-arena s (string.int->string 55555))")
    (gen.emit! g "      (with-scratch (Full (box 4444) 3333))")
    (gen.emit!
      g
      (str_cat.str-cat
        "      (set! acc (mix acc (canary "
        (gen.num (+ a b c d e))
        " (+ (string.>int (& "
        (nm "e" id)
        ")) "
        (nm "f" id)
        ".tag (deref "
        (nm "f" id)
        ".bx) (slot-sum (& "
        (nm "w" id)
        ")))))))"))
    (m-canary! m (+ a b c d e))))

;; The arena passed to helpers: bare (scalar result), branded (result tied to
;; the caller's brand), and an `in-arena` target around a nested region.
(define (gen-helper!
  [g : (&mut g gen.GenState)]
  [m : (&mut m AModel)]
  [id : i64]) : unit
  (let
    [a : i64 (gen.gen-range! g 1 60)]
    [b : i64 (gen.gen-range! g 1 60)]
    [c : i64 (gen.gen-range! g 1 60)]
    (gen.emit!
      g
      (str_cat.str-cat
        "    (set! acc (mix acc (+ (fill s "
        (gen.num a)
        ") (deref (mkcell (& s) "
        (gen.num b)
        ").bx) (in-arena s (with-arena "
        (nm "rh" id)
        " (deref (box "
        (gen.num c)
        ")))))))"))
    (m-acc! m (+ a b 1 c))))

;; ---------------------------------------------------------------------------
;; Programs
(define (emit-prelude! [g : (&mut g gen.GenState)]) : unit
  (gen.emit! g "(import stdlib.runtime)")
  (gen.emit! g "(import stdlib.arena)")
  (gen.emit! g "(import stdlib.clone)")
  (gen.emit! g "(import stdlib.string)")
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
  (gen.emit! g "(define canary-hits : i64 0)")
  (gen.emit! g "")
  (gen.emit! g "(define (canary [want : i64] [got : i64]) : i64")
  (gen.emit! g "  (set! canary-hits (+ canary-hits (if (= want got) 1 1000)))")
  (gen.emit! g "  got)")
  (gen.emit! g "")
  (gen.emit! g "(defstruct Cell (tag i64) (bx (Box i64)))")
  (gen.emit! g "(defstruct View (:lifetimes a) (r (& a Cell)) (n i64))")
  (gen.emit! g "(defstruct Deep (:lifetimes a) (v (View a)) (m i64))")
  (gen.emit!
    g
    "(defenum Pick (:lifetimes a) (One (View a)) (Two (Tuple i64 (View a))) (Nil))")
  (gen.emit!
    g
    "(defstruct Hold (tag i64) (cell Cell) (tp (Tuple i64 (Box i64))))")
  (gen.emit! g "(defenum Slot (Empty) (Full (Box i64) i64))")
  (gen.emit! g "(clone.gen-clone Cell)")
  (gen.emit! g "(clone.gen-clone Slot)")
  (gen.emit! g "")
  (gen.emit!
    g
    "(define (mix [a : i64] [x : i64]) : i64 (bit-and (+ (* a 3) x (shr x 20)) 1048575))")
  (gen.emit!
    g
    "(define (vsum [d : (& (Deep a))]) : i64 (+ d.m d.v.n d.v.r.tag (deref d.v.r.bx)))")
  (gen.emit!
    g
    "(define (psum [p : (& (Pick a))]) : i64 (match p [(One v) (+ v.n v.r.tag)] [(Two t) (+ (tuple-ref t 0) (deref (tuple-ref t 1).r.bx))] [(Nil) 0]))")
  (gen.emit!
    g
    "(define (slot-sum [w : (& Slot)]) : i64 (match w [(Full b n) (+ (deref b) n)] [(Empty) 0]))")
  (gen.emit!
    g
    "(define (fill [a : arena.Arena] [v : i64]) : i64 (let [b : (Box i64) (in-arena a (box v))] (deref b)))")
  (gen.emit!
    g
    "(define (mkcell [a : (& (arena.Arena o))] [v : i64]) : (in o Cell) (in-arena a (Cell v (box (+ v 1)))))")
  (when
    (top-class? g.viol-class)
    (set! g.viol-wrap 3)
    (gen.emit-bad! g (top-snippet g.viol-class)))
  (gen.emit! g ""))

;; Emits scenario `index`; returns its model.
(define (gen-scenario! [g : (&mut g gen.GenState)] [index : i64] [k : i64]) : AModel
  (let
    [m : AModel (AModel 0 0 true 0)]
    [nblocks : i64 (gen.gen-range! g 3 8)]
    [sv : i64 (gen.gen-range! g 1 90)]
    [mine : bool (= index g.viol-scen)]
    [j : i64 0]
    (when mine (set! g.viol-block (gen.gen-range! g 0 nblocks)))
    (gen.emit!
      g
      (str_cat.str-cat "(define (sc" (gen.num index) " [k : i64]) : i64"))
    (gen.emit! g "  (let [acc : i64 0]")
    (gen.emit! g "    [hb : (Box i64) (box 1)]")
    (gen.emit! g "    [ho : Hold (Hold 1 (Cell 2 (box 3)) (tuple 4 (box 5)))]")
    (gen.emit! g "    [he : Slot (Empty)]")
    (gen.emit! g "    [hf : (-> i64) (lambda () : i64 7)]")
    (gen.emit! g "    [s (arena.make)]")
    (gen.emit!
      g
      (str_cat.str-cat
        ;; Cast for #11143, see `gen-phase!`.
        "    [sv : (Box i64) (in-arena s (box (cast "
        (gen.num sv)
        " : i64)))]"))
    (while (< j nblocks)
      (let
        [here : bool (and mine (= j g.viol-block))]
        [r : i64 (gen.gen-range! g 0 10)]
        [kind : i64
          (cond
            [(and here (region-class? g.viol-class)) b-region]
            [(and here (= g.viol-class v-use-after-rewind)) b-phase]
            [(< r 4) b-region]
            [(< r 6) b-phase]
            [(< r 8) b-escape]
            [else b-helper])]
        (cond
          [(= kind b-region)
            (gen-region! g (&mut m) k j (and here (region-class? g.viol-class)))]
          [(= kind b-phase)
            (gen-phase!
              g
              (&mut m)
              sv
              j
              (and here (= g.viol-class v-use-after-rewind)))]
          [(= kind b-escape) (gen-escape! g (&mut m) j)]
          [else (gen-helper! g (&mut m) j)]))
      (+= j 1))
    (gen.emit!
      g
      (str_cat.str-cat
        "    (set! acc (mix acc (canary "
        (gen.num sv)
        " (deref sv))))"))
    (m-canary! (&mut m) sv)
    (gen.emit! g "    (arena.destroy-safe! s)")
    (maybe-violate!
      g
      (and mine (= g.viol-class v-use-after-destroy))
      "    (set! acc (mix acc (deref sv)))"
      4)
    (gen.emit! g "    (+ acc (deref hb) ho.tag (hf))))")
    (gen.emit! g "")
    m))

(define (wrap-name [wrap : i64]) : String
  (cond
    [(= wrap 0) "region-join"]
    [(= wrap 1) "region-loop"]
    [(= wrap 2) "after-rewind"]
    [(= wrap 3) "top"]
    [else "after-destroy"]))

;; Generates both programs; returns the expected stdout of the valid one.
(define (generate! [g : (&mut g gen.GenState)]) : String
  (let
    [nscen : i64 (gen.gen-range! g 2 5)]
    [ks : (Array i64 6) (make-array i64 6)]
    [out : i64 0]
    [hits : i64 0]
    [j : i64 0]
    (set! g.viol-scen (gen.gen-range! g 0 nscen))
    (set! g.viol-class (gen.gen-range! g 0 class-count))
    (emit-prelude! g)
    (while (< j nscen)
      (let
        [k : i64 (gen.gen-range! g 0 10)]
        [m : AModel (gen-scenario! g j k)]
        (set! (array-ref ks j) k)
        (set!
          out
          (pmix
            out
            (if m.live
              (+ m.acc 9)
              m.ret)))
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
    (gen.emit! g "    (report out canary-hits)")
    (gen.emit! g "    0))")
    (str_cat.str-cat "out=" (gen.num out) " hits=" (gen.num hits))))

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