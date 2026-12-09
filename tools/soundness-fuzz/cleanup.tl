;; cleanup - soundness-fuzz family 3: cleanup-owning aggregates and `with`
;; scopes across every exit edge (#7860).
;;
;; Programs bind cleanup-owning structs and enums, nested two levels, with
;; single and multi-binding `with`, read owner fields, close and reinitialize
;; owned fields, and leave bodies by fallthrough, `return`, `try`
;; propagation, `break` and `continue`, including from nested `with` scopes
;; inside loops. Every leaf id is passed to `note`, which folds it into a
;; positional hash and a call counter, so the printed
;; `out=<value and log hash> hits=<cleanup calls>` pins which owners were
;; cleaned, how often and in which order.
;;
;; The model (SPEC 4.7.1, 5.19): an owner's cleanup notes its leaf ids in
;; reverse flattened declaration order; a `with` cleans its completed
;; bindings in reverse on every exit of its body; a binding whose initializer
;; propagated a failure is not cleaned and no later binding starts.
;;
;; A loop body is generated once and run by the model once per iteration: on
;; the first walk every draw is recorded on a tape, and later iterations
;; replay the tape without emitting text.
(import gen)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector i64) as ivec)

;; Owner kinds and their leaf ids in flattened declaration order:
;; Leaf [id]; Mid [a b]; Top [id m.a m.b c]; One [l]; Pair [m.a m.b l].
(define k-leaf : i64
  0)
(define k-mid : i64
  1)
(define k-top : i64
  2)
(define k-one : i64
  3)
(define k-pair : i64
  4)

;; How the model left the current body.
(define x-none : i64
  0)
(define x-continue : i64
  1)
(define x-break : i64
  2)
(define x-return : i64
  3)
(define x-err : i64
  4)
(define violation-class-count : i64
  9)

(defstruct Walk
  ;; Draw tape: recorded on the first walk of a loop body, replayed after.
  (tape ivec.Vec)
  (pos i64)
  (rec bool)
  (emit bool)
  (indent i64)
  ;; Static scope: owners and loop variables in lexical order.
  (names svec.Vec)
  (kinds (Array i64 16))
  (nown i64)
  ;; First owner of the innermost `with`.
  (wfirst i64)
  (lnames svec.Vec)
  (nloop i64)
  (wdepth i64)
  (budget i64)
  ;; Run-time model.
  (ids (Array i64 64))
  (tags (Array i64 16))
  (ns (Array i64 16))
  (ivals (Array i64 4))
  (k i64)
  (acc i64)
  (exit i64)
  (ret i64)
  (clog i64)
  (count i64)
  ;; Invalid-twin bookkeeping.
  (scen i64)
  (slot i64)
  (injected bool))

(define (new-walk [k : i64] [clog : i64] [count : i64] [scen : i64]) : Walk
  (Walk
    (ivec.new)
    0
    true
    true
    2
    (svec.new)
    (make-array i64 16)
    0
    0
    (svec.new)
    0
    0
    24
    (make-array i64 64)
    (make-array i64 16)
    (make-array i64 16)
    (make-array i64 4)
    k
    0
    x-none
    0
    clog
    count
    scen
    0
    false))

;; ---------------------------------------------------------------------------
;; Draws, text and model primitives
(define (draw!
  [g : (&mut g gen.GenState)]
  [w : (&mut w Walk)]
  [lo : i64]
  [hi : i64]) : i64
  (if w.rec
    (let
      [v : i64 (gen.gen-range! g lo hi)]
      (ivec.push-ref! (&mut w.tape) v)
      (set! w.pos (+ w.pos 1))
      v)
    (let
      [v : i64 (ivec.get (& w.tape) w.pos 0)]
      (set! w.pos (+ w.pos 1))
      v)))

(define (pad [n : i64]) : String
  (let
    [s : String ""]
    [i : i64 0]
    (while (< i n)
      (set! s (str_cat.str-cat s " "))
      (+= i 1))
    s))

;; Emit one line of the valid program and its twin at the current indent.
(define (line! [g : (&mut g gen.GenState)] [w : (& w Walk)] [text : String]) : unit
  (when w.emit (gen.emit! g (str_cat.str-cat (pad w.indent) text))))

(define (live? [w : (& w Walk)]) : bool
  (= w.exit x-none))

(define (note! [w : (&mut w Walk)] [id : i64]) : unit
  (set! w.clog (bit-and (+ (* w.clog 31) id) 1048575))
  (set! w.count (+ w.count 1)))

(define (acc! [w : (&mut w Walk)] [x : i64]) : unit
  (when (live? w) (set! w.acc (gen.mix w.acc x))))

(define (kind-ids [kind : i64]) : i64
  (cond
    [(= kind k-leaf) 1]
    [(= kind k-mid) 2]
    [(= kind k-top) 4]
    [(= kind k-one) 1]
    [else 3]))

(define (kind-type [kind : i64]) : String
  (cond
    [(= kind k-leaf) "Leaf"]
    [(= kind k-mid) "Mid"]
    [(= kind k-top) "Top"]
    [else "Slot"]))

(define (kind-close [kind : i64]) : String
  (cond
    [(= kind k-leaf) "close-leaf"]
    [(= kind k-mid) "close-mid"]
    [(= kind k-top) "close-top"]
    [else "close-slot"]))

(define (id-at [w : (& w Walk)] [o : i64] [j : i64]) : i64
  (array-ref w.ids (+ (* o 4) j)))

(define (set-id! [w : (&mut w Walk)] [o : i64] [j : i64] [v : i64]) : unit
  (set! (array-ref w.ids (+ (* o 4) j)) v))

;; An owner's cleanup notes its leaf ids in reverse flattened order (fields
;; and payloads clean in reverse declaration order, nested owners first).
(define (clean-ids! [w : (&mut w Walk)] [o : i64] [from : i64] [to : i64]) : unit
  (let
    [j : i64 to]
    (while (>= j from)
      (note! w (id-at w o j))
      (-= j 1))))

(define (clean-owner! [w : (&mut w Walk)] [o : i64]) : unit
  (clean-ids! w o 0 (- (kind-ids (array-ref w.kinds o)) 1)))

(define (set-name! [v : (&mut v svec.Vec)] [index : i64] [name : String]) : unit
  (if (< index (svec.len v))
    (svec.set-ref! v index name)
    (svec.push-ref! v name)))

(define (owner-name [w : (& w Walk)] [o : i64]) : String
  (svec.get (& w.names) o ""))

(define (loop-name [w : (& w Walk)]) : String
  (svec.get (& w.lnames) (- w.nloop 1) ""))

;; A small integer operand: a constant, or the constant plus the innermost
;; loop variable.
(defstruct Val
  (c i64)
  (iv bool))

(define (draw-val! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : Val
  (let
    [c : i64 (draw! g w 1 100)]
    [iv : bool (and (> w.nloop 0) (= (draw! g w 0 2) 0))]
    (Val c iv)))

(define (val-text [w : (& w Walk)] [v : Val]) : String
  (if v.iv
    (str_cat.str-cat "(+ " (gen.num v.c) " " (loop-name w) ")")
    (gen.num v.c)))

(define (val-value [w : (& w Walk)] [v : Val]) : i64
  (if v.iv
    (+ v.c (array-ref w.ivals (- w.nloop 1)))
    v.c))

;; ---------------------------------------------------------------------------
;; Owner initializers
;;
;; Operands in evaluation order: Leaf [id]; Mid [tag a b]; Top [id tag a b c];
;; One [l]; Pair [tag a b n l]. A failing `try` sits only on the first
;; operand, before any cleanup-owning temporary exists.
(define (kind-operands [kind : i64]) : i64
  (cond [(or (= kind k-leaf) (= kind k-one)) 1] [(= kind k-mid) 3] [else 5]))

(defstruct Init
  (kind i64)
  (vals (Array Val 5))
  (try-lim i64))

(define (draw-init!
  [g : (&mut g gen.GenState)]
  [w : (&mut w Walk)]
  [kind : i64]
  [may-fail : bool]) : Init
  (let
    [init : Init (Init kind (make-array Val 5) -100)]
    [n : i64 (kind-operands kind)]
    [j : i64 0]
    (while (< j n)
      (set! (array-ref init.vals j) (draw-val! g w))
      (+= j 1))
    (when
      (and may-fail (= (draw! g w 0 3) 0))
      (set! init.try-lim (+ (array-ref init.vals 0).c (draw! g w -1 6))))
    init))

(define (operand-text [w : (& w Walk)] [init : (& init Init)] [j : i64]) : String
  (let
    [t : String (val-text w (array-ref init.vals j))]
    (if (and (= j 0) (> init.try-lim -100))
      (str_cat.str-cat "(try (chk " t " " (gen.num init.try-lim) "))")
      t)))

(define (mid-text [a : String] [b : String] [c : String]) : String
  (str_cat.str-cat "(Mid " a " (Leaf " b ") (Leaf " c "))"))

(define (init-text [w : (& w Walk)] [init : (& init Init)]) : String
  (let
    [kind : i64 init.kind]
    (cond
      [(= kind k-leaf) (str_cat.str-cat "(Leaf " (operand-text w init 0) ")")]
      [(= kind k-mid)
        (mid-text
          (operand-text w init 0)
          (operand-text w init 1)
          (operand-text w init 2))]
      [(= kind k-top)
        (str_cat.str-cat
          "(Top "
          (operand-text w init 0)
          " "
          (mid-text
            (operand-text w init 1)
            (operand-text w init 2)
            (operand-text w init 3))
          " (Leaf "
          (operand-text w init 4)
          "))")]
      [(= kind k-one)
        (str_cat.str-cat "(One (Leaf " (operand-text w init 0) "))")]
      [else
        (str_cat.str-cat
          "(Pair "
          (mid-text
            (operand-text w init 0)
            (operand-text w init 1)
            (operand-text w init 2))
          " "
          (operand-text w init 3)
          " (Leaf "
          (operand-text w init 4)
          "))")])))

(define (operand [w : (& w Walk)] [init : (& init Init)] [j : i64]) : i64
  (val-value w (array-ref init.vals j)))

;; Runs the initializer in the model: false when its `try` propagated.
(define (run-init! [w : (&mut w Walk)] [init : (& init Init)] [o : i64]) : bool
  (let
    [kind : i64 init.kind]
    (if (and (> init.try-lim -100) (>= (operand w init 0) init.try-lim))
      (begin
        (set! w.exit x-err)
        (set! w.ret (+ 5000 (operand w init 0)))
        false)
      (begin
        (cond
          [(or (= kind k-leaf) (= kind k-one))
            (set-id! w o 0 (operand w init 0))]
          [(= kind k-mid)
            (set! (array-ref w.tags o) (operand w init 0))
            (set-id! w o 0 (operand w init 1))
            (set-id! w o 1 (operand w init 2))]
          [(= kind k-top)
            (set-id! w o 0 (operand w init 0))
            (set! (array-ref w.tags o) (operand w init 1))
            (set-id! w o 1 (operand w init 2))
            (set-id! w o 2 (operand w init 3))
            (set-id! w o 3 (operand w init 4))]
          [else
            (set! (array-ref w.tags o) (operand w init 0))
            (set-id! w o 0 (operand w init 1))
            (set-id! w o 1 (operand w init 2))
            (set! (array-ref w.ns o) (operand w init 3))
            (set-id! w o 2 (operand w init 4))])
        true))))

;; ---------------------------------------------------------------------------
;; Owner reads and field cycles
(define (read-count [kind : i64]) : i64
  (cond [(= kind k-leaf) 1] [(= kind k-mid) 4] [(= kind k-top) 6] [else 1]))

(define (read-text [name : String] [kind : i64] [path : i64]) : String
  (cond
    [(= kind k-leaf) (str_cat.str-cat name ".id")]
    [(= kind k-mid)
      (cond
        [(= path 0) (str_cat.str-cat name ".tag")]
        [(= path 1) (str_cat.str-cat name ".a.id")]
        [(= path 2) (str_cat.str-cat name ".b.id")]
        [else (str_cat.str-cat "(mid-sum (& " name "))")])]
    [(= kind k-top)
      (cond
        [(= path 0) (str_cat.str-cat name ".id")]
        [(= path 1) (str_cat.str-cat name ".m.tag")]
        [(= path 2) (str_cat.str-cat name ".m.a.id")]
        [(= path 3) (str_cat.str-cat name ".m.b.id")]
        [(= path 4) (str_cat.str-cat name ".c.id")]
        [else (str_cat.str-cat "(mid-sum (& " name ".m))")])]
    [else (str_cat.str-cat "(slot-sum (& " name "))")]))

(define (read-value [w : (& w Walk)] [o : i64] [path : i64]) : i64
  (let
    [kind : i64 (array-ref w.kinds o)]
    [tag : i64 (array-ref w.tags o)]
    (cond
      [(= kind k-leaf) (id-at w o 0)]
      [(= kind k-mid)
        (cond
          [(= path 0) tag]
          [(= path 1) (id-at w o 0)]
          [(= path 2) (id-at w o 1)]
          [else (+ tag (+ (id-at w o 0) (id-at w o 1)))])]
      [(= kind k-top)
        (cond
          [(= path 0) (id-at w o 0)]
          [(= path 1) tag]
          [(= path 2) (id-at w o 1)]
          [(= path 3) (id-at w o 2)]
          [(= path 4) (id-at w o 3)]
          [else (+ tag (+ (id-at w o 1) (id-at w o 2)))])]
      [(= kind k-one) (id-at w o 0)]
      [else
        (+
          (+ tag (+ (id-at w o 0) (id-at w o 1)))
          (+ (array-ref w.ns o) (id-at w o 2)))])))

(define (gen-read! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : unit
  (let
    [o : i64 (draw! g w 0 w.nown)]
    [kind : i64 (array-ref w.kinds o)]
    [path : i64 (draw! g w 0 (read-count kind))]
    (line!
      g
      w
      (str_cat.str-cat
        "(set! acc (mix acc "
        (read-text (owner-name w o) kind path)
        "))"))
    (when (live? w) (acc! w (read-value w o path)))))

;; Close an owned field and reinitialize it on the same line: valid (SPEC
;; 4.7.1), and the field's old leaves are cleaned now, the new ones later.
(define (gen-cycle! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : unit
  (let
    [o : i64 (draw! g w 0 w.nown)]
    [kind : i64 (array-ref w.kinds o)]
    [form : i64 (draw! g w 0 4)]
    [a : Val (draw-val! g w)]
    [b : Val (draw-val! g w)]
    [c : Val (draw-val! g w)]
    [name : String (owner-name w o)]
    (cond
      [(= kind k-mid)
        (let
          [field : String
            (if (= form 0)
              "a"
              "b")]
          [j : i64
            (if (= form 0)
              0
              1)]
          (if (< form 2)
            (begin
              (line!
                g
                w
                (str_cat.str-cat
                  "(close-leaf "
                  (string.copy (& name))
                  "."
                  (string.copy (& field))
                  ") (set! "
                  name
                  "."
                  field
                  " (Leaf "
                  (val-text w a)
                  "))"))
              (when
                (live? w)
                (note! w (id-at w o j))
                (set-id! w o j (val-value w a))))
            (begin
              (line!
                g
                w
                (str_cat.str-cat "(set! " name ".tag " (val-text w a) ")"))
              (when (live? w) (set! (array-ref w.tags o) (val-value w a))))))]
      [(= kind k-top)
        (cond
          [(= form 0)
            (line!
              g
              w
              (str_cat.str-cat
                "(close-leaf "
                (string.copy (& name))
                ".c) (set! "
                name
                ".c (Leaf "
                (val-text w a)
                "))"))
            (when
              (live? w)
              (note! w (id-at w o 3))
              (set-id! w o 3 (val-value w a)))]
          [(= form 1)
            (line!
              g
              w
              (str_cat.str-cat
                "(close-mid "
                (string.copy (& name))
                ".m) (set! "
                name
                ".m "
                (mid-text (val-text w a) (val-text w b) (val-text w c))
                ")"))
            (when
              (live? w)
              (clean-ids! w o 1 2)
              (set! (array-ref w.tags o) (val-value w a))
              (set-id! w o 1 (val-value w b))
              (set-id! w o 2 (val-value w c)))]
          [(= form 2)
            (line!
              g
              w
              (str_cat.str-cat
                "(close-leaf "
                (string.copy (& name))
                ".m.a) (set! "
                name
                ".m.a (Leaf "
                (val-text w a)
                "))"))
            (when
              (live? w)
              (note! w (id-at w o 1))
              (set-id! w o 1 (val-value w a)))]
          [else
            (line!
              g
              w
              (str_cat.str-cat "(set! " name ".m.tag " (val-text w a) ")"))
            (when (live? w) (set! (array-ref w.tags o) (val-value w a)))])]
      [else
        ;; Leaf and Slot owners have no field to cycle: read instead.
        (line!
          g
          w
          (str_cat.str-cat "(set! acc (mix acc " (read-text name kind 0) "))"))
        (when (live? w) (acc! w (read-value w o 0)))])))

;; ---------------------------------------------------------------------------
;; Exit edges
(define (cond-text [w : (& w Walk)] [c : i64]) : String
  (if (> w.nloop 0)
    (str_cat.str-cat "(= " (loop-name w) " " (gen.num c) ")")
    (str_cat.str-cat "(= k " (gen.num c) ")")))

(define (cond-holds? [w : (& w Walk)] [c : i64]) : bool
  (if (> w.nloop 0)
    (= (array-ref w.ivals (- w.nloop 1)) c)
    (= w.k c)))

(define (draw-cond! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : i64
  (if (> w.nloop 0)
    (draw! g w 1 4)
    (draw! g w 0 10)))

;; `edge`: x-continue, x-break, x-return or x-err.
(define (gen-exit! [g : (&mut g gen.GenState)] [w : (&mut w Walk)] [edge : i64]) : unit
  (if (= edge x-err)
    (let
      [use-k : bool (= (draw! g w 0 3) 0)]
      [v : Val (draw-val! g w)]
      [lim : i64
        (if use-k
          (draw! g w 2 14)
          (+ v.c (draw! g w -1 6)))]
      [value : i64
        (if use-k
          w.k
          (val-value w v))]
      (line!
        g
        w
        (str_cat.str-cat
          "(set! acc (mix acc (try (chk "
          (if use-k
            "k"
            (val-text w v))
          " "
          (gen.num lim)
          "))))"))
      (when
        (live? w)
        (if (< value lim)
          (acc! w value)
          (begin
            (set! w.exit x-err)
            (set! w.ret (+ 5000 value))))))
    (let
      [c : i64 (draw-cond! g w)]
      (line!
        g
        w
        (str_cat.str-cat
          "(when "
          (cond-text w c)
          " "
          (cond
            [(= edge x-return) "(return (Ok acc))"]
            [(= edge x-break) "(break)"]
            [else "(continue)"])
          ")"))
      (when
        (and (live? w) (cond-holds? w c))
        (set! w.exit edge)
        (set! w.ret w.acc)))))

;; ---------------------------------------------------------------------------
;; Invalid twin: one line in a `with` body naming its innermost owner.
(define (violation-name [class : i64]) : String
  (cond
    [(= class 0) "cleanup-owner-moved"]
    [(= class 1) "cleanup-owned-field-moved"]
    [(= class 2) "cleanup-owner-moved-on-exit"]
    [(= class 3) "cleanup-owner-escapes-with"]
    [(= class 4) "cleanup-owner-captured"]
    [(= class 5) "cleanup-owner-in-aggregate"]
    [(= class 6) "let-owns-cleanup"]
    [(= class 7) "let-takes-with-owner"]
    [else "use-after-owner-cleanup"]))

(define (violation-code [class : i64]) : String
  (if (= class 8)
    "E0208"
    "E0211"))

(define (exit-name [edge : i64]) : String
  (cond
    [(= edge x-return) "return"]
    [(= edge x-err) "try"]
    [(= edge x-break) "break"]
    [else "continue"]))

(define (move-field-text [name : String] [kind : i64] [form : i64]) : String
  (cond
    [(= kind k-mid)
      (str_cat.str-cat
        "(close-leaf "
        name
        (if (= form 0)
          ".a)"
          ".b)"))]
    [(= kind k-top)
      (cond
        [(= form 0) (str_cat.str-cat "(close-mid " name ".m)")]
        [(= form 1) (str_cat.str-cat "(close-leaf " name ".c)")]
        [else (str_cat.str-cat "(close-leaf " name ".m.b)")])]
    [else
      (str_cat.str-cat
        "(set! acc (mix acc (match "
        name
        " [(One l) (let [v : i64 l.id] (close-leaf l) v)] [(Pair m n l) n])))")]))

;; The owner the violation names: the innermost `with`'s last owner, or for
;; an owned-field move its last binding that has an owned field. None of
;; them is visible after that `with`.
(define (field-owner [w : (& w Walk)]) : i64
  (let
    [o : i64 (- w.nown 1)]
    [pick : i64 (- w.nown 1)]
    (when (= w.wfirst w.nown) (set! o -1))
    (while (>= o w.wfirst)
      (if (= (array-ref w.kinds o) k-leaf)
        (-= o 1)
        (begin
          (set! pick o)
          (set! o -1))))
    pick))

(define (inject! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : unit
  (let
    [o : i64 (field-owner w)]
    [kind : i64 (array-ref w.kinds o)]
    [name : String (owner-name w o)]
    [n2 : String (string.copy (& name))]
    [class : i64 g.viol-class]
    [r : i64 (gen.gen-range! g 0 4)]
    [path : i64 (gen.gen-range! g 0 (read-count kind))]
    [edge : i64
      (if (> w.nloop 0)
        (+ 1 (gen.gen-range! g 0 4))
        (+ 3 (gen.gen-range! g 0 2)))]
    (when (and (= class 1) (= kind k-leaf)) (set! class 0))
    (set! g.viol-class class)
    (set! g.viol-wrap (cond [(= class 2) edge] [(> w.nloop 0) 5] [else 6]))
    (set! w.injected true)
    (gen.emit-bad!
      g
      (str_cat.str-cat
        (pad w.indent)
        (cond
          [(= class 0) (str_cat.str-cat "(" (kind-close kind) " " name ")")]
          [(= class 1) (move-field-text name kind r)]
          [(= class 2)
            (str_cat.str-cat
              "(when (< k 0) ("
              (kind-close kind)
              " "
              name
              ") "
              (cond
                [(= edge x-return) "(return (Ok acc))"]
                [(= edge x-err) "(set! acc (mix acc (try (chk k -1))))"]
                [(= edge x-break) "(break)"]
                [else "(continue)"])
              ")")]
          [(= class 3) "(let [vz (with ([vq (Leaf 1) close-leaf]) vq)] unit)"]
          [(= class 4)
            (str_cat.str-cat
              "(let [vf (lambda () : i64 "
              (read-text name kind path)
              ")] (set! acc (mix acc (vf))))")]
          [(= class 5) (str_cat.str-cat "(let [vt (tuple " name " 1)] unit)")]
          [(= class 6) "(let [vh : Leaf (Leaf 1)] (set! acc (mix acc vh.id)))"]
          [(= class 7)
            (str_cat.str-cat
              "(let [vh "
              name
              "] (set! acc (mix acc "
              (read-text "vh" kind path)
              ")))")]
          [else
            (str_cat.str-cat
              "("
              (kind-close kind)
              " "
              name
              ") (set! acc (mix acc "
              (read-text n2 kind path)
              "))")])))))

(define (wrap-name [wrap : i64]) : String
  (cond [(= wrap 5) "loop-with"] [(= wrap 6) "with"] [else (exit-name wrap)]))

;; Each `with` body position is a candidate for the injected line. A moved
;; owner or owned field is read by any later line of the body (a use after
;; move, E0208), so those classes take only the body's last position.
(define (slot! [g : (&mut g gen.GenState)] [w : (&mut w Walk)] [last : bool]) : unit
  (when
    (and
      w.emit
      (not w.injected)
      (= w.scen g.viol-scen)
      (or last (> g.viol-class 1)))
    (when (= w.slot g.viol-block) (inject! g w))
    (set! w.slot (+ w.slot 1))))

;; ---------------------------------------------------------------------------
;; Blocks
(define (gen-items!
  [g : (&mut g gen.GenState)]
  [w : (&mut w Walk)]
  [in-with : bool]) : unit
  (let
    [n : i64 (draw! g w 1 4)]
    [j : i64 0]
    (while (< j n)
      (when in-with (slot! g w false))
      (gen-item! g w)
      (+= j 1))))

(define (gen-item! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : unit
  (let
    [nest : bool (and w.rec (> w.budget 0))]
    [r : i64
      (draw!
        g
        w
        0
        (if nest
          20
          13))]
    (when w.rec (set! w.budget (- w.budget 1)))
    (cond
      [(and (< r 5) (> w.nown 0)) (gen-read! g w)]
      [(and (< r 7) (> w.nown 0)) (gen-cycle! g w)]
      [(and (< r 10) (>= r 8)) (gen-exit! g w x-err)]
      [(= r 10) (gen-exit! g w x-return)]
      [(and (= r 11) (> w.nloop 0)) (gen-exit! g w x-break)]
      [(and (= r 12) (> w.nloop 0)) (gen-exit! g w x-continue)]
      [(and (>= r 13) (< r 17) (< w.wdepth 3)) (gen-with! g w)]
      [(and (>= r 17) (< w.nloop 2)) (gen-loop! g w)]
      [else
        (let
          [c : i64 (draw! g w 1 50)]
          (line! g w (str_cat.str-cat "(set! acc (mix acc " (gen.num c) "))"))
          (acc! w c))])))

(define (gen-with! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : unit
  (let
    [nb : i64 (+ 1 (% (draw! g w 0 7) 3))]
    [first : i64 w.nown]
    [outer-first : i64 w.wfirst]
    [completed : i64 0]
    [entered : bool (live? w)]
    [b : i64 0]
    (while (< b nb)
      (let
        [o : i64 (+ first b)]
        [kind : i64 (draw! g w 0 5)]
        [init : Init (draw-init! g w kind true)]
        [name : String
          (if w.emit
            (gen.fresh-name! g "o")
            "")]
        (line!
          g
          w
          (str_cat.str-cat
            (if (= b 0)
              "(with (["
              "      [")
            (string.copy (& name))
            " "
            (init-text w (& init))
            " "
            (kind-close kind)
            (if (= b (- nb 1))
              "])"
              "]")))
        (set! (array-ref w.kinds o) kind)
        (set-name! (&mut w.names) o name)
        (when
          (and (live? w) (run-init! w (& init) o))
          (set! completed (+ completed 1))))
      (+= b 1))
    (set! w.nown (+ first nb))
    (set! w.wfirst first)
    (set! w.wdepth (+ w.wdepth 1))
    (set! w.indent (+ w.indent 2))
    (gen-items! g w true)
    (slot! g w true)
    (line! g w ")")
    (set! w.indent (- w.indent 2))
    (set! w.wdepth (- w.wdepth 1))
    ;; Every exit of the body passes the cleanup of the completed bindings.
    (when
      entered
      (let
        [c : i64 completed]
        (while (> c 0)
          (-= c 1)
          (clean-owner! w (+ first c)))))
    (set! w.nown first)
    (set! w.wfirst outer-first)))

(define (gen-loop! [g : (&mut g gen.GenState)] [w : (&mut w Walk)]) : unit
  (let
    [n : i64 (draw! g w 1 4)]
    [name : String
      (if w.emit
        (gen.fresh-name! g "i")
        "")]
    [n2 : String (string.copy (& name))]
    [d : i64 w.nloop]
    [start : i64 w.pos]
    [save-rec : bool w.rec]
    [save-emit : bool w.emit]
    [iter : i64 1]
    (line! g w (str_cat.str-cat "(let [" (string.copy (& name)) " : i64 0]"))
    (line!
      g
      w
      (str_cat.str-cat " (while (< " (string.copy (& name)) " " (gen.num n) ")"))
    (set-name! (&mut w.lnames) d name)
    (set! w.nloop (+ d 1))
    (set! w.indent (+ w.indent 2))
    (line! g w (str_cat.str-cat "(+= " n2 " 1)"))
    (while (<= iter n)
      (when
        (> iter 1)
        (set! w.rec false)
        (set! w.emit false)
        (set! w.pos start))
      (set! (array-ref w.ivals d) iter)
      (let
        [was-live : bool (live? w)]
        (gen-items! g w false)
        (cond
          [(not was-live) (set! iter (+ n 1))]
          [(= w.exit x-continue) (set! w.exit x-none)]
          [(= w.exit x-break)
            (set! w.exit x-none)
            (set! iter (+ n 1))]
          [(not (live? w)) (set! iter (+ n 1))]
          [else unit]))
      (+= iter 1))
    ;; A loop left early still owes its first walk's draws: the first walk
    ;; always runs, so the tape position is at the body's end.
    (set! w.rec save-rec)
    (set! w.emit save-emit)
    (line! g w "))")
    (set! w.indent (- w.indent 2))
    (set! w.nloop d)))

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
  (gen.emit! g ";; Cleanup log: positional hash and count of cleaned leaf ids.")
  (gen.emit! g "(define clog : i64 0)")
  (gen.emit! g "(define ccount : i64 0)")
  (gen.emit! g "")
  (gen.emit! g "(define (note [id : i64]) : unit")
  (gen.emit! g "  (set! clog (bit-and (+ (* clog 31) id) 1048575))")
  (gen.emit! g "  (set! ccount (+ ccount 1)))")
  (gen.emit! g "")
  (gen.emit!
    g
    "(defstruct Leaf (:cleanup close-leaf) (id i64 (:cleanup note)))")
  (gen.emit!
    g
    "(defstruct Mid (:cleanup close-mid) (tag i64) (a Leaf (:owned)) (b Leaf (:owned)))")
  (gen.emit!
    g
    "(defstruct Top (:cleanup close-top) (id i64 (:cleanup note)) (m Mid (:owned)) (c Leaf (:owned)))")
  (gen.emit!
    g
    "(defenum Slot (:cleanup close-slot) (One Leaf (:owned)) (Pair Mid (:owned) i64 Leaf (:owned)))")
  (gen.emit! g "(defenum R (Ok i64) (Err i64))")
  (gen.emit! g "")
  (gen.emit!
    g
    "(define (mix [a : i64] [x : i64]) : i64 (bit-and (+ (* a 3) x) 1048575))")
  (gen.emit!
    g
    "(define (chk [v : i64] [lim : i64]) : R (if (< v lim) (Ok v) (Err v)))")
  (gen.emit!
    g
    "(define (mid-sum [m : (& Mid)]) : i64 (+ m.tag (+ m.a.id m.b.id)))")
  (gen.emit!
    g
    "(define (slot-sum [s : (& Slot)]) : i64 (match s [(One l) l.id] [(Pair m n l) (+ (mid-sum m) (+ n l.id))]))")
  (gen.emit!
    g
    "(define (res [r : R]) : i64 (match r [(Ok v) v] [(Err e) (+ 5000 e)]))")
  (gen.emit! g ""))

;; Emit scenario `index`; returns its walk (result and cleanup log so far).
(define (gen-scenario!
  [g : (&mut g gen.GenState)]
  [index : i64]
  [k : i64]
  [clog : i64]
  [count : i64]) : Walk
  (let
    [w : Walk (new-walk k clog count index)]
    [tail : i64 (gen.gen-range! g 1 100)]
    [name : String (gen.fresh-name! g "t")]
    (when
      (= index g.viol-scen)
      (set!
        g.viol-block
        (gen.gen-range!
          g
          0
          (if (< g.viol-class 2)
            3
            12))))
    (gen.emit!
      g
      (str_cat.str-cat "(define (s" (gen.num index) " [k : i64]) : R"))
    (gen.emit! g "  (let [acc : i64 0]")
    (set! w.indent 4)
    (gen-items! g (&mut w) false)
    (gen-items! g (&mut w) false)
    ;; A closing `with` guarantees the invalid twin a place for its line.
    (line!
      g
      (& w)
      (str_cat.str-cat
        "(with (["
        (string.copy (& name))
        " (Leaf "
        (gen.num tail)
        ") close-leaf])"))
    (set! (array-ref w.kinds 0) k-leaf)
    (set-name! (&mut w.names) 0 (string.copy (& name)))
    (set! w.nown 1)
    (set! w.indent 6)
    (line! g (& w) (str_cat.str-cat "(set! acc (mix acc " name ".id))"))
    (when
      (and (= index g.viol-scen) (not w.injected))
      (set! g.viol-block w.slot)
      (slot! g (&mut w) true))
    (line! g (& w) ")")
    (when (live? (& w)) (acc! (&mut w) tail) (note! (&mut w) tail))
    (gen.emit! g "    (Ok acc)))")
    (gen.emit! g "")
    w))

;; Generates both programs of family-3 seed `seed`.
(define (generate [seed : i64]) : gen.Case
  (let
    [g : gen.GenState (gen.gen-init seed)]
    [nscen : i64 (gen.gen-range! (&mut g) 1 4)]
    [ks : (Array i64 4) (make-array i64 4)]
    [out : i64 0]
    [clog : i64 0]
    [count : i64 0]
    [j : i64 0]
    (set! g.viol-scen (gen.gen-range! (&mut g) 0 nscen))
    (set! g.viol-class (gen.gen-range! (&mut g) 0 violation-class-count))
    (emit-prelude! (&mut g))
    (while (< j nscen)
      (let
        [k : i64 (gen.gen-range! (&mut g) 0 10)]
        [w : Walk (gen-scenario! (&mut g) j k clog count)]
        (set! (array-ref ks j) k)
        (set!
          out
          (gen.mix
            out
            (if (or (= w.exit x-return) (= w.exit x-err))
              w.ret
              w.acc)))
        (set! clog w.clog)
        (set! count w.count))
      (+= j 1))
    (gen.emit! (&mut g) "(define (main) : i64")
    (gen.emit! (&mut g) "  (tl_arena_poison_enable)")
    (gen.emit! (&mut g) "  (let [out : i64 0]")
    (set! j 0)
    (while (< j nscen)
      (gen.emit!
        (&mut g)
        (str_cat.str-cat
          "    (set! out (mix out (res (s"
          (gen.num j)
          " "
          (gen.num (array-ref ks j))
          "))))"))
      (+= j 1))
    (gen.emit! (&mut g) "    (report (mix out clog) ccount)")
    (gen.emit! (&mut g) "    0))")
    (gen.finish
      (& g)
      (violation-name g.viol-class)
      (wrap-name g.viol-wrap)
      (violation-code g.viol-class)
      (str_cat.str-cat
        "out="
        (gen.num (gen.mix out clog))
        " hits="
        (gen.num count)))))