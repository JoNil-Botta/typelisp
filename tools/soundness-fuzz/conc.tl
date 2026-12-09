;; conc - soundness-fuzz family 5: closures, tasks, channels and atomic arenas.
;;
;; Programs combine non-escaping and escaping lambdas (by-value captures of
;; nested places, `&`/`&mut` reference captures, moved `String` captures),
;; typed task spawn/join, bounded single-sender channels and atomic arena
;; allocation from tasks, inside if/match/while contexts. Every valid program
;; is confluent by construction: task results flow only through typed joins in
;; a fixed order, channel receives come from the one sender in FIFO order, and
;; results of several tasks that share a channel are reduced with `+`. Task
;; counts, channel capacities and loop counts are small explicit bounds.
;;
;; Invalid twins insert one line of a violation class from SPEC 3.10.4, 5.14
;; and 6.5: capture of a moved value, escaping capture of a reference or a
;; cleanup owner, a non-thread-safe value crossing spawn, double join and use
;; after send.
(import gen)
(import stdlib.str_cat)
(import stdlib.string)

;; Block kinds.
(define b-copy-capture : i64
  0)
(define b-ref-capture : i64
  1)
(define b-mut-capture : i64
  2)
(define b-moved-capture : i64
  3)
(define b-tasks : i64
  4)
(define b-channel : i64
  5)
(define b-text-channel : i64
  6)
(define b-vec-task : i64
  7)
(define b-cleanup : i64
  8)
(define block-kind-count : i64
  9)

;; Violation classes.
(define v-capture-moved : i64
  0)
(define v-escape-ref-capture : i64
  1)
(define v-cleanup-owner-capture : i64
  2)
(define v-spawn-default-string : i64
  3)
(define v-spawn-box : i64
  4)
(define v-spawn-ordinary-arena : i64
  5)
(define v-spawn-reference : i64
  6)
(define v-spawn-closure : i64
  7)
(define v-spawn-cleanup-owner : i64
  8)
(define v-double-join : i64
  9)
(define v-use-after-send : i64
  10)
(define violation-class-count : i64
  11)

(define (violation-name [class : i64]) : String
  (cond
    [(= class 0) "capture-moved"]
    [(= class 1) "escape-ref-capture"]
    [(= class 2) "cleanup-owner-capture"]
    [(= class 3) "spawn-default-string"]
    [(= class 4) "spawn-box"]
    [(= class 5) "spawn-ordinary-arena"]
    [(= class 6) "spawn-reference"]
    [(= class 7) "spawn-closure"]
    [(= class 8) "spawn-cleanup-owner"]
    [(= class 9) "double-join"]
    [else "use-after-send"]))

(define (violation-code [class : i64]) : String
  (cond
    [(or (= class v-escape-ref-capture) (= class v-spawn-reference)) "E0205"]
    [(= class v-cleanup-owner-capture) "E0211"]
    [(and (>= class v-spawn-default-string) (<= class v-spawn-cleanup-owner))
      "E0217"]
    [else "E0208"]))

;; The block kind that hosts a violation class.
(define (violation-host [class : i64]) : i64
  (cond
    [(= class v-capture-moved) b-moved-capture]
    [(= class v-escape-ref-capture) b-ref-capture]
    [(= class v-double-join) b-tasks]
    [(= class v-use-after-send) b-text-channel]
    [else b-cleanup]))

(define (wrap-name [wrap : i64]) : String
  (cond
    [(= wrap 0) "plain"]
    [(= wrap 1) "if"]
    [(= wrap 2) "match"]
    [else "while"]))

;; ---------------------------------------------------------------------------
;; Model: the run-time values of the five Copy places of `n0`, the scenario
;; accumulator and the cleanup hits.
(define place-count : i64
  5)

(defstruct Model
  (vals (Array i64 5))
  (acc i64)
  (hits i64))

(define (m-acc! [m : (&mut m Model)] [x : i64]) : unit
  (set! m.acc (gen.mix m.acc x)))

(define (m-val [m : (& m Model)] [p : i64]) : i64
  (array-ref m.vals p))

(define (m-add! [m : (&mut m Model)] [p : i64] [d : i64]) : unit
  (set! (array-ref m.vals p) (+ (array-ref m.vals p) d)))

;; Places 0..2 are assignable fields; 3..4 are tuple elements, read only.
(define (place-text [p : i64]) : String
  (cond
    [(= p 0) "n0.id"]
    [(= p 1) "n0.pt.a"]
    [(= p 2) "n0.pt.b"]
    [(= p 3) "(tuple-ref n0.tp 0)"]
    [else "(tuple-ref n0.tp 1)"]))

;; Place `p` read through `r`, a reference to the whole of `n0`.
(define (ref-place-text [r : (& r str)] [p : i64]) : String
  (let
    [rs : String (string.copy r)]
    (cond
      [(= p 0) (str_cat.str-cat rs ".id")]
      [(= p 1) (str_cat.str-cat rs ".pt.a")]
      [(= p 2) (str_cat.str-cat rs ".pt.b")]
      [(= p 3) (str_cat.str-cat "(tuple-ref " rs ".tp 0)")]
      [else (str_cat.str-cat "(tuple-ref " rs ".tp 1)")])))

;; Place `p` (1 or 2) read through `r`, a reference to `n0.pt`.
(define (pt-place-text [r : (& r str)] [p : i64]) : String
  (if (= p 1)
    (str_cat.str-cat (string.copy r) ".a")
    (str_cat.str-cat (string.copy r) ".b")))

(define (digits [v : i64]) : i64
  (let
    [s : String (gen.num v)]
    (string.string-length (& s))))

(define (pad [n : i64]) : String
  (let
    [s : String ""]
    [i : i64 0]
    (while (< i n)
      (set! s (str_cat.str-cat s " "))
      (+= i 1))
    s))

(define (line! [g : (&mut g gen.GenState)] [ind : i64] [text : String]) : unit
  (gen.emit! g (str_cat.str-cat (pad ind) text)))

(define (bad-line! [g : (&mut g gen.GenState)] [ind : i64] [text : String]) : unit
  (gen.emit-bad! g (str_cat.str-cat (pad ind) text)))

(define (acc-line [expr : String]) : String
  (str_cat.str-cat "(set! acc (mix acc " expr "))"))

;; ---------------------------------------------------------------------------
;; Blocks. A block's parameters are drawn once; its text is emitted once and
;; its model runs once per execution (zero or more times under a wrapper).
(defstruct Blk
  (kind i64)
  (id i64)
  (a (Array i64 16)))

(define (blk-get [b : (& b Blk)] [i : i64]) : i64
  (array-ref b.a i))

(define (nm [prefix : (& prefix str)] [b : (& b Blk)]) : String
  (str_cat.str-cat (string.copy prefix) (gen.num b.id)))

(define (nmi [prefix : (& prefix str)] [b : (& b Blk)] [i : i64]) : String
  (str_cat.str-cat (string.copy prefix) (gen.num b.id) "_" (gen.num i)))

;; Task body kinds for `b-tasks`.
(define (task-body-text [b : (& b Blk)] [i : i64]) : String
  (let
    [tb : i64 (blk-get b (+ 2 (* 3 i)))]
    [p : String (place-text (blk-get b (+ 3 (* 3 i))))]
    [c : String (gen.num (blk-get b (+ 4 (* 3 i))))]
    (cond
      [(= tb 0) (str_cat.str-cat "(* " p " (+ " c " 1))")]
      [(= tb 1) (str_cat.str-cat "(+ (string-length " (nmi "s" b i) ") " c ")")]
      [(= tb 2)
        (str_cat.str-cat
          "(string-length (in-arena owner (string.int->string (+ "
          p
          " "
          c
          "))))")]
      [(= tb 3)
        (str_cat.str-cat
          "(let [i : i64 0] [s : i64 0] (while (< i "
          c
          ") (set! s (+ s (+ i "
          p
          "))) (+= i 1)) s)")]
      [else
        (str_cat.str-cat
          "(let [cf (lambda ([x : i64]) : i64 (+ x "
          p
          "))] (+ (cf "
          c
          ") (cf 1)))")])))

(define (task-body-value [m : (& m Model)] [b : (& b Blk)] [i : i64]) : i64
  (let
    [tb : i64 (blk-get b (+ 2 (* 3 i)))]
    [v : i64 (m-val m (blk-get b (+ 3 (* 3 i))))]
    [c : i64 (blk-get b (+ 4 (* 3 i)))]
    (cond
      [(= tb 0) (* v (+ c 1))]
      [(= tb 1) (+ (digits v) c)]
      [(= tb 2) (digits (+ v c))]
      [(= tb 3)
        (let
          [s : i64 0]
          [j : i64 0]
          (while (< j c)
            (set! s (+ s (+ j v)))
            (+= j 1))
          s)]
      [else (+ (+ c v) (+ 1 v))])))

;; Channel operations: 0 receives, 1 + p * 16 + c sends place `p` plus `c`.
(define (gen-channel-ops! [g : (&mut g gen.GenState)] [b : (&mut b Blk)]) : unit
  (let
    [cap : i64 (gen.gen-range! g 1 5)]
    [nops : i64 (gen.gen-range! g 2 7)]
    [len : i64 0]
    [n : i64 0]
    [i : i64 0]
    (set! (array-ref b.a 0) cap)
    (while (< i nops)
      (if (and (< len cap) (or (= len 0) (= (gen.gen-range! g 0 2) 0)))
        (begin
          (set!
            (array-ref b.a (+ 2 n))
            (+
              1
              (+
                (* 16 (gen.gen-range! g 0 place-count))
                (gen.gen-range! g 0 16))))
          (+= len 1))
        (begin
          (set! (array-ref b.a (+ 2 n)) 0)
          (-= len 1)))
      (+= n 1)
      (+= i 1))
    (while (> len 0)
      (set! (array-ref b.a (+ 2 n)) 0)
      (-= len 1)
      (+= n 1))
    (set! (array-ref b.a 1) n)))

(define (gen-blk! [g : (&mut g gen.GenState)] [kind : i64]) : Blk
  (let
    [b : Blk (Blk kind 0 (make-array i64 16))]
    [i : i64 0]
    (set! g.names (+ g.names 1))
    (set! b.id g.names)
    (cond
      [(= kind b-copy-capture)
        (set! (array-ref b.a 0) (gen.gen-range! g 0 3))
        (set! (array-ref b.a 1) (gen.gen-range! g 0 place-count))
        (set! (array-ref b.a 2) (gen.gen-range! g 0 place-count))
        (set! (array-ref b.a 3) (gen.gen-range! g 0 20))
        (set! (array-ref b.a 4) (gen.gen-range! g 0 3))
        (set! (array-ref b.a 5) (gen.gen-range! g 1 9))]
      [(= kind b-ref-capture)
        (let
          [nested : i64 (gen.gen-range! g 0 2)]
          (set! (array-ref b.a 0) nested)
          (if (= nested 1)
            (begin
              (set! (array-ref b.a 1) (gen.gen-range! g 1 3))
              (set! (array-ref b.a 2) (gen.gen-range! g 1 3)))
            (begin
              (set! (array-ref b.a 1) (gen.gen-range! g 0 place-count))
              (set! (array-ref b.a 2) (gen.gen-range! g 0 place-count)))))
        (set! (array-ref b.a 3) (gen.gen-range! g 0 20))
        (set! (array-ref b.a 4) (gen.gen-range! g 1 3))
        (set! (array-ref b.a 5) (gen.gen-range! g 0 3))
        (set! (array-ref b.a 6) (gen.gen-range! g 1 9))]
      [(= kind b-mut-capture)
        (let
          [nested : i64 (gen.gen-range! g 0 2)]
          (set! (array-ref b.a 0) nested)
          (set!
            (array-ref b.a 1)
            (if (= nested 1)
              (gen.gen-range! g 1 3)
              (gen.gen-range! g 0 3))))
        (set! (array-ref b.a 2) (gen.gen-range! g 1 9))
        (set! (array-ref b.a 3) (gen.gen-range! g 1 4))]
      [(= kind b-moved-capture)
        (set! (array-ref b.a 0) (gen.gen-range! g 0 place-count))
        (set! (array-ref b.a 1) (gen.gen-range! g 0 20))
        (set! (array-ref b.a 2) (gen.gen-range! g 0 place-count))
        (set! (array-ref b.a 3) (gen.gen-range! g 0 2))]
      [(= kind b-tasks)
        (let
          [ntasks : i64 (gen.gen-range! g 1 4)]
          (set! (array-ref b.a 0) ntasks)
          (set! (array-ref b.a 1) (gen.gen-range! g 0 2))
          (while (< i ntasks)
            (set! (array-ref b.a (+ 2 (* 3 i))) (gen.gen-range! g 0 5))
            (set!
              (array-ref b.a (+ 3 (* 3 i)))
              (gen.gen-range! g 0 place-count))
            (set! (array-ref b.a (+ 4 (* 3 i))) (gen.gen-range! g 1 5))
            (+= i 1))
          (set! (array-ref b.a 15) (gen.gen-range! g 0 ntasks)))]
      [(or (= kind b-channel) (= kind b-text-channel))
        (gen-channel-ops! g (&mut b))
        (set! (array-ref b.a 15) (gen.gen-range! g 0 2))]
      [(= kind b-vec-task)
        (let
          [count : i64 (gen.gen-range! g 1 5)]
          (set! (array-ref b.a 0) count)
          (set! (array-ref b.a 1) (gen.gen-range! g 0 place-count))
          (set! (array-ref b.a 2) (gen.gen-range! g 0 (+ count 1))))]
      [else
        (set! (array-ref b.a 0) (gen.gen-range! g 1 10))
        (set! (array-ref b.a 1) (gen.gen-range! g 0 2))])
    b))

;; The one-line spawn that injects a non-thread-safe capture.
(define (spawn-violation [b : (& b Blk)] [class : i64]) : String
  (let
    [spawn-tail : String
      " [(ti.I64SpawnErr _) (set! acc (mix acc 1))] [(ti.I64SpawnOk w) (set! acc (mix acc (jv (ti.join w))))])"]
    (cond
      [(= class v-spawn-default-string)
        (str_cat.str-cat
          "(let [bad : String (string.int->string n0.id)] (match (ti.spawn (lambda () : i64 (string-length bad)))"
          spawn-tail
          ")")]
      [(= class v-spawn-box)
        (str_cat.str-cat
          "(let [bad : (Box i64) (box n0.id)] (match (ti.spawn (lambda () : i64 (deref bad)))"
          spawn-tail
          ")")]
      [(= class v-spawn-ordinary-arena)
        (str_cat.str-cat
          "(let [bad : arena.Arena (arena.make)] (match (ti.spawn (lambda () : i64 (string-length (in-arena bad (string.int->string n0.id)))))"
          spawn-tail
          ")")]
      [(= class v-spawn-reference)
        (str_cat.str-cat
          "(let [bad : (& n0 Pt) (& n0.pt)] (match (ti.spawn (lambda () : i64 bad.a))"
          spawn-tail
          ")")]
      [(= class v-spawn-closure)
        (str_cat.str-cat
          "(let [bad (lambda ([x : i64]) : i64 (+ x n0.id))] (match (ti.spawn (lambda () : i64 (bad 1)))"
          spawn-tail
          ")")]
      [else
        (str_cat.str-cat
          "(match (ti.spawn (lambda () : i64 "
          (nm "rs" b)
          ".v))"
          spawn-tail)])))

;; Emits block `b` at indent `ind`; `viol` is the violation class to inject
;; into its twin, or -1.
(define (emit-blk!
  [g : (&mut g gen.GenState)]
  [b : (& b Blk)]
  [ind : i64]
  [viol : i64]) : unit
  (let
    [kind : i64 b.kind]
    [in2 : i64 (+ ind 2)]
    (cond
      [(= kind b-copy-capture)
        (let
          [v : i64 (blk-get b 0)]
          [f : String (nm "f" b)]
          [sum : String
            (str_cat.str-cat
              "(+ "
              (place-text (blk-get b 1))
              " "
              (place-text (blk-get b 2))
              ")")]
          [mp : String (place-text (blk-get b 4))]
          [call : String
            (acc-line
              (str_cat.str-cat
                "("
                (string.copy (& f))
                " "
                (gen.num (blk-get b 3))
                ")"))]
          (line!
            g
            ind
            (cond
              [(= v 0)
                (str_cat.str-cat
                  "(let ["
                  f
                  " (lambda ([x : i64]) : i64 (+ x "
                  sum
                  "))]")]
              [(= v 1)
                (str_cat.str-cat
                  "(let ["
                  f
                  " : (-> i64 i64) (make-adder "
                  sum
                  ")]")]
              [else
                (str_cat.str-cat
                  "(let ["
                  f
                  " : (-> i64 i64) (make-pt-adder n0.pt)]")]))
          (line! g in2 (string.copy (& call)))
          (line!
            g
            in2
            (str_cat.str-cat
              "(set! "
              (string.copy (& mp))
              " (+ "
              mp
              " "
              (gen.num (blk-get b 5))
              "))"))
          (line! g in2 (str_cat.str-cat call ")")))]
      [(= kind b-ref-capture)
        (let
          [nested : bool (= (blk-get b 0) 1)]
          [r : String (nm "r" b)]
          [f : String (nm "f" b)]
          [p1 : String
            (if nested
              (pt-place-text (& r) (blk-get b 1))
              (ref-place-text (& r) (blk-get b 1)))]
          [p2 : String
            (if nested
              (pt-place-text (& r) (blk-get b 2))
              (ref-place-text (& r) (blk-get b 2)))]
          [mp : String (place-text (blk-get b 5))]
          [n : i64 (blk-get b 4)]
          [i : i64 0]
          (line!
            g
            ind
            (str_cat.str-cat
              "(let ["
              (string.copy (& r))
              (if nested
                " : (& n0 Pt) (& n0.pt)] ["
                " : (& n0 Nest) (& n0)] [")
              (string.copy (& f))
              " (lambda () : i64 (+ "
              (string.copy (& p1))
              " (+ "
              p2
              " "
              (gen.num (blk-get b 3))
              ")))]"))
          (when
            (= viol v-escape-ref-capture)
            (bad-line!
              g
              in2
              (str_cat.str-cat
                "(let [esc (lambda () : i64 "
                p1
                ")] (set! hold esc))")))
          (while (< i n)
            (line!
              g
              in2
              (str_cat.str-cat
                (acc-line (str_cat.str-cat "(" (string.copy (& f)) ")"))
                (if (= i (- n 1))
                  ")"
                  "")))
            (+= i 1))
          (line!
            g
            ind
            (str_cat.str-cat
              "(set! "
              (string.copy (& mp))
              " (+ "
              mp
              " "
              (gen.num (blk-get b 6))
              "))")))]
      [(= kind b-mut-capture)
        (let
          [nested : bool (= (blk-get b 0) 1)]
          [w : String (nm "w" b)]
          [f : String (nm "g" b)]
          [field : String
            (if nested
              (pt-place-text (& w) (blk-get b 1))
              (ref-place-text (& w) (blk-get b 1)))]
          [n : i64 (blk-get b 3)]
          [i : i64 0]
          (line!
            g
            ind
            (str_cat.str-cat
              "(let ["
              (string.copy (& w))
              (if nested
                " : (&mut n0 Pt) (&mut n0.pt)] ["
                " : (&mut n0 Nest) (&mut n0)] [")
              (string.copy (& f))
              " (lambda () : unit (set! "
              (string.copy (& field))
              " (+ "
              field
              " "
              (gen.num (blk-get b 2))
              ")))]"))
          (while (< i n)
            (line!
              g
              in2
              (str_cat.str-cat
                "("
                (string.copy (& f))
                ")"
                (if (= i (- n 1))
                  ")"
                  "")))
            (+= i 1))
          (line! g ind (acc-line (place-text (blk-get b 1)))))]
      [(= kind b-moved-capture)
        (let
          [s : String (nm "s" b)]
          [f : String (nm "f" b)]
          [arena? : bool (= (blk-get b 3) 1)]
          (line!
            g
            ind
            (str_cat.str-cat
              "(let ["
              (string.copy (& s))
              " : String "
              (if arena?
                "(in-arena owner (string.int->string "
                "(string.int->string ")
              (place-text (blk-get b 0))
              (if arena?
                "))] ["
                ")] [")
              (string.copy (& f))
              " (lambda () : i64 (+ (string-length "
              (string.copy (& s))
              ") "
              (gen.num (blk-get b 1))
              "))]"))
          (when
            (= viol v-capture-moved)
            (bad-line!
              g
              in2
              (acc-line
                (str_cat.str-cat
                  "((lambda () : i64 (string-length "
                  (string.copy (& s))
                  ")))"))))
          (line! g in2 (acc-line (str_cat.str-cat "(" f ")")))
          (line!
            g
            in2
            (str_cat.str-cat
              "(set! "
              (string.copy (& s))
              (if arena?
                " (in-arena owner (string.int->string "
                " (string.int->string ")
              (place-text (blk-get b 2))
              (if arena?
                ")))"
                "))")))
          (line!
            g
            in2
            (str_cat.str-cat
              (acc-line (str_cat.str-cat "(string-length " s ")"))
              ")")))]
      [(= kind b-tasks)
        (let
          [ntasks : i64 (blk-get b 0)]
          [via-channel : bool (= (blk-get b 1) 1)]
          [header : String
            (str_cat.str-cat
              "(let ["
              (nm "nt" b)
              " : i64 "
              (gen.num ntasks)
              "]")]
          [joins : String "(let"]
          [closing : String ""]
          [i : i64 0]
          (while (< i ntasks)
            (when
              (= (blk-get b (+ 2 (* 3 i))) 1)
              (set!
                header
                (str_cat.str-cat
                  header
                  " ["
                  (nmi "s" b i)
                  " : String (in-arena owner (string.int->string "
                  (place-text (blk-get b (+ 3 (* 3 i))))
                  "))]")))
            (set!
              joins
              (str_cat.str-cat
                joins
                " ["
                (nmi "j" b i)
                " : i64 (jv (ti.join "
                (nmi "w" b i)
                "))]"))
            (set! closing (str_cat.str-cat closing "])"))
            (+= i 1))
          (line! g ind header)
          (set! i 0)
          (while (< i ntasks)
            (line!
              g
              (+ in2 (* 2 i))
              (str_cat.str-cat
                "(match (ti.spawn (lambda () : i64 "
                (task-body-text b i)
                "))"))
            (line!
              g
              (+ in2 (+ 1 (* 2 i)))
              "[(ti.I64SpawnErr _) (set! acc (mix acc 1))]")
            (line!
              g
              (+ in2 (+ 1 (* 2 i)))
              (str_cat.str-cat "[(ti.I64SpawnOk " (nmi "w" b i) ")"))
            (+= i 1))
          (let
            [jind : i64 (+ in2 (* 2 ntasks))]
            [k : i64 0]
            (line! g jind joins)
            (when
              (= viol v-double-join)
              (bad-line!
                g
                (+ jind 2)
                (acc-line
                  (str_cat.str-cat
                    "(jv (ti.join "
                    (nmi "w" b (blk-get b 15))
                    "))"))))
            (if via-channel
              (let
                [sends : String ""]
                [recvs : String "0"]
                (while (< k ntasks)
                  (set!
                    sends
                    (str_cat.str-cat
                      sends
                      " "
                      (acc-line
                        (str_cat.str-cat
                          "(sv (ich.send (& "
                          (nm "ch" b)
                          ") "
                          (nmi "j" b k)
                          "))"))))
                  (set!
                    recvs
                    (str_cat.str-cat
                      "(+ (rv (ich.recv (& "
                      (nm "ch" b)
                      "))) "
                      recvs
                      ")"))
                  (+= k 1))
                (line!
                  g
                  (+ jind 2)
                  (str_cat.str-cat
                    "(match (ich.create "
                    (gen.num ntasks)
                    ") [(ich.CreateErr _) (set! acc (mix acc 2))] [(ich.CreateOk "
                    (nm "c" b)
                    ") (with (["
                    (nm "ch" b)
                    " "
                    (nm "c" b)
                    " ich.release])"
                    sends
                    " "
                    (acc-line recvs)
                    ")]))")))
              (while (< k ntasks)
                (line!
                  g
                  (+ jind 2)
                  (str_cat.str-cat
                    (acc-line (nmi "j" b k))
                    (if (= k (- ntasks 1))
                      ")"
                      "")))
                (+= k 1))))
          (line! g ind (str_cat.str-cat closing ")")))]
      [(= kind b-channel)
        (let
          [c : String (nm "c" b)]
          [ch : String (nm "ch" b)]
          [nops : i64 (blk-get b 1)]
          [i : i64 0]
          (line!
            g
            ind
            (str_cat.str-cat "(match (ich.create " (gen.num (blk-get b 0)) ")"))
          (line! g in2 "[(ich.CreateErr _) (set! acc (mix acc 2))]")
          (line!
            g
            in2
            (str_cat.str-cat "[(ich.CreateOk " (string.copy (& c)) ")"))
          (line!
            g
            (+ in2 2)
            (str_cat.str-cat
              "(with (["
              (string.copy (& ch))
              " "
              c
              " ich.release])"))
          (while (< i nops)
            (let
              [op : i64 (blk-get b (+ 2 i))]
              [tail : String
                (if (= i (- nops 1))
                  ")])"
                  "")]
              (line!
                g
                (+ in2 4)
                (if (= op 0)
                  (str_cat.str-cat
                    (acc-line
                      (str_cat.str-cat
                        "(rv (ich.recv (& "
                        (string.copy (& ch))
                        ")))"))
                    tail)
                  (str_cat.str-cat
                    (acc-line
                      (str_cat.str-cat
                        "(sv (ich.send (& "
                        (string.copy (& ch))
                        ") (+ "
                        (place-text (/ (- op 1) 16))
                        " "
                        (gen.num (% (- op 1) 16))
                        ")))"))
                    tail))))
            (+= i 1)))]
      [(= kind b-text-channel)
        (let
          [c : String (nm "c" b)]
          [ch : String (nm "ch" b)]
          [nops : i64 (blk-get b 1)]
          [literal? : bool (= (blk-get b 15) 1)]
          [i : i64 0]
          [first-send : bool true]
          (line!
            g
            ind
            (str_cat.str-cat "(match (sch.create " (gen.num (blk-get b 0)) ")"))
          (line! g in2 "[(sch.CreateErr _) (set! acc (mix acc 2))]")
          (line!
            g
            in2
            (str_cat.str-cat "[(sch.CreateOk " (string.copy (& c)) ")"))
          (line!
            g
            (+ in2 2)
            (str_cat.str-cat
              "(with (["
              (string.copy (& ch))
              " "
              c
              " sch.release])"))
          (while (< i nops)
            (let
              [op : i64 (blk-get b (+ 2 i))]
              [tail : String
                (if (= i (- nops 1))
                  ")])"
                  "")]
              [msg : String (nmi "m" b i)]
              (if (= op 0)
                (line!
                  g
                  (+ in2 4)
                  (str_cat.str-cat
                    (acc-line
                      (str_cat.str-cat
                        "(srv (sch.recv (& "
                        (string.copy (& ch))
                        ")))"))
                    tail))
                (begin
                  (line!
                    g
                    (+ in2 4)
                    (str_cat.str-cat
                      "(let ["
                      (string.copy (& msg))
                      " : String "
                      (if literal?
                        (str_cat.str-cat "\"" (gen.num (% (- op 1) 16)) "\"]")
                        (str_cat.str-cat
                          "(in-arena owner (string.int->string (+ "
                          (place-text (/ (- op 1) 16))
                          " "
                          (gen.num (% (- op 1) 16))
                          ")))]"))))
                  (line!
                    g
                    (+ in2 6)
                    (acc-line
                      (str_cat.str-cat
                        "(ssv (sch.send (& "
                        (string.copy (& ch))
                        ") "
                        (string.copy (& msg))
                        "))")))
                  (when
                    (and first-send (= viol v-use-after-send))
                    (bad-line!
                      g
                      (+ in2 6)
                      (acc-line
                        (str_cat.str-cat
                          "(string-length "
                          (string.copy (& msg))
                          ")"))))
                  (set! first-send false)
                  (line!
                    g
                    (+ in2 6)
                    (str_cat.str-cat (acc-line (gen.num i)) ")" tail)))))
            (+= i 1)))]
      [(= kind b-vec-task)
        (let
          [w : String (nm "w" b)]
          [v : String (nm "v" b)]
          (line!
            g
            ind
            (str_cat.str-cat
              "(match (thread.spawn-i64-vec (lambda () : ivec.Vec (in-arena owner (let [v (ivec.new)] [i : i64 0] (while (< i "
              (gen.num (blk-get b 0))
              ") (ivec.push-ref! (&mut v) (+ i "
              (place-text (blk-get b 1))
              ")) (+= i 1)) v))))"))
          (line! g in2 "[(ThreadI64VecSpawnErr _) (set! acc (mix acc 1))]")
          (line!
            g
            in2
            (str_cat.str-cat "[(ThreadI64VecSpawnOk " (string.copy (& w)) ")"))
          (line!
            g
            (+ in2 2)
            (str_cat.str-cat "(match (thread.join-i64-vec " w ")"))
          (line!
            g
            (+ in2 4)
            (str_cat.str-cat
              "[(ThreadI64VecJoinOk "
              (string.copy (& v))
              ") "
              (acc-line
                (str_cat.str-cat
                  "(+ (ivec.len (& "
                  (string.copy (& v))
                  ")) (ivec.get (& "
                  v
                  ") "
                  (gen.num (blk-get b 2))
                  " 0))"))
              "]"))
          (line!
            g
            (+ in2 4)
            "[(ThreadI64VecJoinErr _) (set! acc (mix acc 2))])])"))]
      [else
        (let
          [rs : String (nm "rs" b)]
          (line!
            g
            ind
            (str_cat.str-cat
              "(let ["
              (string.copy (& rs))
              " : Res (Res "
              (gen.num (blk-get b 0))
              ")]"))
          (when
            (= (blk-get b 1) 1)
            (line!
              g
              in2
              (acc-line
                (str_cat.str-cat "(read-res (& " (string.copy (& rs)) "))"))))
          (cond
            [(= viol v-cleanup-owner-capture)
              (bad-line!
                g
                in2
                (str_cat.str-cat
                  "(let [esc (lambda () : i64 "
                  (string.copy (& rs))
                  ".v)] (set! acc (mix acc (esc))))"))]
            [(and
                (>= viol v-spawn-default-string)
                (<= viol v-spawn-cleanup-owner))
              (bad-line! g in2 (spawn-violation b viol))]
            [else unit])
          (line!
            g
            in2
            (str_cat.str-cat
              (acc-line (str_cat.str-cat "(consume-res " rs ")"))
              ")")))])))

;; Runs block `b` once on the model.
(define (sim-blk! [m : (&mut m Model)] [b : (& b Blk)]) : unit
  (let
    [kind : i64 b.kind]
    (cond
      [(= kind b-copy-capture)
        (let
          [v : i64
            (if (= (blk-get b 0) 2)
              (+ (m-val m 1) (* 2 (m-val m 2)))
              (+ (m-val m (blk-get b 1)) (m-val m (blk-get b 2))))]
          [call : i64 (+ (blk-get b 3) v)]
          (m-acc! m call)
          (m-add! m (blk-get b 4) (blk-get b 5))
          (m-acc! m call))]
      [(= kind b-ref-capture)
        (let
          [v : i64
            (+
              (m-val m (blk-get b 1))
              (+ (m-val m (blk-get b 2)) (blk-get b 3)))]
          [i : i64 0]
          (while (< i (blk-get b 4))
            (m-acc! m v)
            (+= i 1))
          (m-add! m (blk-get b 5) (blk-get b 6)))]
      [(= kind b-mut-capture)
        (m-add! m (blk-get b 1) (* (blk-get b 2) (blk-get b 3)))
        (m-acc! m (m-val m (blk-get b 1)))]
      [(= kind b-moved-capture)
        (m-acc! m (+ (digits (m-val m (blk-get b 0))) (blk-get b 1)))
        (m-acc! m (digits (m-val m (blk-get b 2))))]
      [(= kind b-tasks)
        (let
          [ntasks : i64 (blk-get b 0)]
          [sum : i64 0]
          [i : i64 0]
          (while (< i ntasks)
            (let
              [j : i64 (task-body-value m b i)]
              (if (= (blk-get b 1) 1)
                (begin
                  (m-acc! m 0)
                  (set! sum (+ sum j)))
                (m-acc! m j)))
            (+= i 1))
          (when (= (blk-get b 1) 1) (m-acc! m sum)))]
      [(or (= kind b-channel) (= kind b-text-channel))
        (let
          [q : (Array i64 16) (make-array i64 16)]
          [head : i64 0]
          [tail : i64 0]
          [i : i64 0]
          [literal? : bool (= (blk-get b 15) 1)]
          (while (< i (blk-get b 1))
            (let
              [op : i64 (blk-get b (+ 2 i))]
              (if (= op 0)
                (let
                  [v : i64 (array-ref q head)]
                  (+= head 1)
                  (m-acc!
                    m
                    (if (= kind b-channel)
                      v
                      (digits v))))
                (let
                  [c : i64 (% (- op 1) 16)]
                  [v : i64
                    (if (and (= kind b-text-channel) literal?)
                      c
                      (+ (m-val m (/ (- op 1) 16)) c))]
                  (set! (array-ref q tail) v)
                  (+= tail 1)
                  (m-acc! m 0)
                  (when (= kind b-text-channel) (m-acc! m i)))))
            (+= i 1)))]
      [(= kind b-vec-task)
        (let
          [count : i64 (blk-get b 0)]
          [idx : i64 (blk-get b 2)]
          (m-acc!
            m
            (+
              count
              (if (< idx count)
                (+ idx (m-val m (blk-get b 1)))
                0))))]
      [else
        (when (= (blk-get b 1) 1) (m-acc! m (blk-get b 0)))
        (m-acc! m (blk-get b 0))
        (set! m.hits (+ m.hits (blk-get b 0)))])))

;; ---------------------------------------------------------------------------
;; Wrappers: plain, `if` on the accumulator's parity, `match` on an enum built
;; from the accumulator, and a bounded `while`.
(define (gen-wrapped!
  [g : (&mut g gen.GenState)]
  [m : (&mut m Model)]
  [b : (& b Blk)]
  [wrap : i64]
  [viol : i64]) : unit
  (cond
    [(= wrap 0)
      (emit-blk! g b 4 viol)
      (sim-blk! m b)]
    [(= wrap 1)
      (let
        [parity : i64 (gen.gen-range! g 0 2)]
        [other : i64 (gen.gen-range! g 1 50)]
        (line! g 4 (str_cat.str-cat "(if (= (% acc 2) " (gen.num parity) ")"))
        (line! g 6 "(begin")
        (emit-blk! g b 8 viol)
        (line! g 8 "unit)")
        (line! g 6 (str_cat.str-cat (acc-line (gen.num other)) ")"))
        (if (= (% m.acc 2) parity)
          (sim-blk! m b)
          (m-acc! m other)))]
    [(= wrap 2)
      (let
        [limit : i64 (gen.gen-range! g 0 1048576)]
        [d : i64 (gen.gen-range! g 1 30)]
        [dn : String (nm "d" b)]
        (line!
          g
          4
          (str_cat.str-cat
            "(match (if (> acc "
            (gen.num limit)
            ") (Fast "
            (gen.num d)
            ") (Slow))"))
        (line! g 6 (str_cat.str-cat "[(Fast " (string.copy (& dn)) ")"))
        (emit-blk! g b 8 viol)
        (line! g 8 (str_cat.str-cat (acc-line dn) "]"))
        (line! g 6 "[(Slow) (set! acc (mix acc 3))])")
        (if (> m.acc limit)
          (begin
            (sim-blk! m b)
            (m-acc! m d))
          (m-acc! m 3)))]
    [else
      (let
        [n : i64 (gen.gen-range! g 1 4)]
        [it : String (nm "it" b)]
        [i : i64 0]
        (line! g 4 (str_cat.str-cat "(let [" (string.copy (& it)) " : i64 0]"))
        (line!
          g
          6
          (str_cat.str-cat
            "(while (< "
            (string.copy (& it))
            " "
            (gen.num n)
            ")"))
        (emit-blk! g b 8 viol)
        (line! g 8 (str_cat.str-cat "(+= " it " 1)))"))
        (while (< i n)
          (sim-blk! m b)
          (+= i 1)))]))

;; ---------------------------------------------------------------------------
;; Programs
(define (emit-prelude! [g : (&mut g gen.GenState)]) : unit
  (gen.emit! g "(import stdlib.runtime)")
  (gen.emit! g "(import stdlib.arena)")
  (gen.emit! g "(import stdlib.string)")
  (gen.emit! g "(import stdlib.thread)")
  (gen.emit! g "(import (thread.handle i64) as ti)")
  (gen.emit! g "(import stdlib.sync)")
  (gen.emit! g "(import (sync.channel i64) as ich)")
  (gen.emit! g "(import (sync.channel String) as sch)")
  (gen.emit! g "(import stdlib.vector)")
  (gen.emit! g "(import (vector.vector i64) as ivec)")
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
  (gen.emit! g "(defstruct Pt (a i64) (b i64))")
  (gen.emit! g "(defstruct Nest (id i64) (pt Pt) (tp (Tuple i64 i64)))")
  (gen.emit! g "(defenum Mode (Fast i64) (Slow))")
  (gen.emit! g "")
  (gen.emit!
    g
    "(define (mix [a : i64] [x : i64]) : i64 (bit-and (+ (* a 3) x) 1048575))")
  (gen.emit! g "(define (read-res [r : (& Res)]) : i64 r.v)")
  (gen.emit!
    g
    "(define (consume-res [r : Res]) : i64 (let [v : i64 r.v] (drop-res r) v))")
  (gen.emit!
    g
    "(define (make-adder [n : i64]) : (-> i64 i64) (lambda ([x : i64]) : i64 (+ x n)))")
  (gen.emit!
    g
    "(define (make-pt-adder [p : Pt]) : (-> i64 i64) (lambda ([x : i64]) : i64 (+ x (+ p.a (* 2 p.b)))))")
  (gen.emit!
    g
    "(define (jv [r : ti.JoinResult]) : i64 (match r [(ti.I64JoinOk v) v] [(ti.I64JoinErr _) -7]))")
  (gen.emit!
    g
    "(define (sv [r : ich.SendResult]) : i64 (match r [(ich.SendOk) 0] [(ich.SendCommittedPoisoned) 0] [(ich.SendErr _ _) -9]))")
  (gen.emit!
    g
    "(define (rv [r : ich.RecvResult]) : i64 (match r [(ich.RecvOk v) v] [(ich.RecvCommittedPoisoned v) v] [(ich.RecvErr _) -5]))")
  (gen.emit!
    g
    "(define (ssv [r : sch.SendResult]) : i64 (match r [(sch.SendOk) 0] [(sch.SendCommittedPoisoned) 0] [(sch.SendErr _ _) -9]))")
  (gen.emit!
    g
    "(define (srv [r : sch.RecvResult]) : i64 (match r [(sch.RecvOk v) (string-length v)] [(sch.RecvCommittedPoisoned v) (string-length v)] [(sch.RecvErr _) -5]))")
  (gen.emit! g ""))

;; Emits scenario `index`; returns its model.
(define (gen-scenario! [g : (&mut g gen.GenState)] [index : i64] [k : i64]) : Model
  (let
    [m : Model (Model (make-array i64 5) k 0)]
    [nblocks : i64 (gen.gen-range! g 2 7)]
    [j : i64 0]
    (let
      [p : i64 0]
      (while (< p place-count)
        (set! (array-ref m.vals p) (gen.gen-range! g 1 50))
        (+= p 1)))
    (when
      (= index g.viol-scen)
      (set! g.viol-block (gen.gen-range! g 0 nblocks)))
    (gen.emit!
      g
      (str_cat.str-cat "(define (sc" (gen.num index) " [k : i64]) : i64"))
    (gen.emit! g "  (let [acc : i64 k]")
    (gen.emit! g "    [owner : arena.Arena (arena.make-atomic)]")
    (gen.emit! g "    [hold : (-> i64) (lambda () : i64 0)]")
    (gen.emit!
      g
      (str_cat.str-cat
        "    [n0 : Nest (Nest "
        (gen.num (array-ref m.vals 0))
        " (Pt "
        (gen.num (array-ref m.vals 1))
        " "
        (gen.num (array-ref m.vals 2))
        ") (tuple "
        (gen.num (array-ref m.vals 3))
        " "
        (gen.num (array-ref m.vals 4))
        "))]"))
    (while (< j nblocks)
      (let
        [hosts? : bool (and (= index g.viol-scen) (= j g.viol-block))]
        [kind : i64
          (if hosts?
            (violation-host g.viol-class)
            (gen.gen-range! g 0 block-kind-count))]
        [b : Blk (gen-blk! g kind)]
        [wrap : i64
          (if hosts?
            g.viol-wrap
            (gen.gen-range! g 0 4))]
        (gen-wrapped!
          g
          (&mut m)
          (& b)
          wrap
          (if hosts?
            g.viol-class
            -1)))
      (+= j 1))
    (gen.emit! g "    (mix acc (hold))))")
    (gen.emit! g "")
    (m-acc! (&mut m) 0)
    m))

(define (generate! [g : (&mut g gen.GenState)]) : String
  (let
    [nscen : i64 (gen.gen-range! g 1 4)]
    [ks : (Array i64 4) (make-array i64 4)]
    [out : i64 0]
    [hits : i64 0]
    [j : i64 0]
    (set! g.viol-scen (gen.gen-range! g 0 nscen))
    (set! g.viol-class (gen.gen-range! g 0 violation-class-count))
    (set! g.viol-wrap (gen.gen-range! g 0 4))
    (emit-prelude! g)
    (while (< j nscen)
      (let
        [k : i64 (gen.gen-range! g 0 10)]
        [m : Model (gen-scenario! g j k)]
        (set! (array-ref ks j) k)
        (set! out (gen.mix out m.acc))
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

(define (generate [seed : i64]) : gen.Case
  (let
    [g : gen.GenState (gen.gen-init seed)]
    [expect : String (generate! (&mut g))]
    (gen.finish
      (& g)
      (violation-name g.viol-class)
      (wrap-name g.viol-wrap)
      (violation-code g.viol-class)
      expect)))