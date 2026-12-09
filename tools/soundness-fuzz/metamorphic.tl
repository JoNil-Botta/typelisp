;; metamorphic - family 6: the core case of seed n re-emitted through hygienic
;; macros, `for` loops and comptime-generated declarations (#7863).
;;
;; The model program, its expectation and its violation are the core ones by
;; definition; only the emission changes, so any difference in verdict is a
;; metamorphic mismatch. The rewrite works line by line on the core invalid
;; twin: every output line goes to both programs except the output of the
;; injected line, which goes to the twin only, so the twin stays the valid
;; program plus exactly one line. Strategy choices come from the family
;; seed's own draw stream, restarted after the core draws, so the core bytes
;; are those of core seed n; both passes record one replayable sequence.
(import gen)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

;; Strategy flags.
(define f-expr : i64
  1)
(define f-twice : i64
  2)
(define f-shadow : i64
  4)
(define f-seq : i64
  8)
(define f-body : i64
  16)
(define f-for : i64
  32)
(define f-decl : i64
  64)
(define strategy-count : i64
  8)

(define (strategy-name [s : i64]) : String
  (cond
    [(= s 0) "macro-expr"]
    [(= s 1) "macro-twice"]
    [(= s 2) "macro-shadow"]
    [(= s 3) "macro-seq"]
    [(= s 4) "macro-body"]
    [(= s 5) "for-loop"]
    [(= s 6) "comptime-decl"]
    [else "macro-mix"]))

(define (strategy-flags [s : i64]) : i64
  (cond
    [(= s 0) f-expr]
    [(= s 1) f-twice]
    [(= s 2) f-shadow]
    [(= s 3) f-seq]
    [(= s 4) f-body]
    [(= s 5) f-for]
    [(= s 6) f-decl]
    [else 127]))

(define (has? [flags : i64] [flag : i64]) : bool
  (!= (bit-and flags flag) 0))

;; Every macro a strategy may call. Template binders named like caller locals
;; (`acc`, `o`, `k`, `e`, `i`) check hygiene: a capture changes the result or
;; the types.
(define (emit-macros! [g : (&mut g gen.GenState)]) : unit
  (gen.emit! g "(defmacro (fz-stmt [x : Expr]) : unit x)")
  (gen.emit! g "(defmacro (fz-take [p : Expr]) : i64 `(take ,p))")
  (gen.emit! g "(defmacro (fz-peek [r : Expr]) : i64 `(peek ,r))")
  (gen.emit!
    g
    "(defmacro (fz-bump [r : Expr] [d : Expr]) : unit `(bump ,r ,d))")
  (gen.emit!
    g
    "(defmacro (fz-twice [c : i64] [x : unit]) : unit `(if (< ,c 0) ,x ,x))")
  (gen.emit!
    g
    "(defmacro (fz-mix2 [a : Expr] [x : Expr]) : i64 `(if (< ,a 0) (mix ,a ,x) (mix ,a ,x)))")
  ;; A use-after-closure-capture twin under `fz-shadow` is rejected with E0211
  ;; instead of E0208 (#10963), so it reports reject-wrong-reason until fixed.
  (gen.emit!
    g
    "(defmacro (fz-shadow [x : Expr]) : unit `(let [acc : i64 1000] [o : i64 2] [k : i64 3] [e : i64 4] [i : i64 5] ,x (set! acc (+ acc (+ o (+ k (+ e i))))) unit))")
  (gen.emit!
    g
    "(defmacro (fz-mixs [a : Expr] [x : Expr]) : i64 `(let [acc : i64 ,a] [o : i64 0] [k : i64 0] [e : i64 0] [i : i64 0] (mix (+ acc (* o (+ k (+ e i)))) ,x)))")
  (gen.emit!
    g
    "(defmacro (fz-seq [body : Expr ...]) : unit `(begin ,@body unit))")
  (gen.emit!
    g
    "(defmacro (fz-body [b : i64]) : i64 `(let [fz-r : i64 ,b] fz-r))")
  (gen.emit! g "(defmacro (fz-body-e [b : Expr]) : Expr b)")
  (gen.emit! g "(defmacro (fz-decl [d : Expr]) : Decls d)")
  (gen.emit! g ""))

;; ---------------------------------------------------------------------------
;; Text helpers
(define (split-lines [text : (& text str)]) : svec.Vec
  (let
    [lines : svec.Vec (svec.new)]
    [n : i64 (string.string-length text)]
    [start : i64 0]
    [i : i64 0]
    (while (< i n)
      (when
        (= (cast (string.string-ref text i) : i64) 10)
        (svec.push-ref! (&mut lines) (string.substring text start (- i start)))
        (set! start (+ i 1)))
      (+= i 1))
    (when
      (< start n)
      (svec.push-ref! (&mut lines) (string.substring text start (- n start))))
    lines))

(define (indent-of [line : (& line str)]) : i64
  (let
    [n : i64 (string.string-length line)]
    [i : i64 0]
    (while (and (< i n) (= (cast (string.string-ref line i) : i64) 32))
      (+= i 1))
    i))

(define (starts? [line : (& line str)] [at : i64] [prefix : (& prefix str)]) : bool
  (string.is-string-prefix-at line prefix at))

;; Bracket balance of one line, outside string literals.
(define (balance [line : (& line str)]) : i64
  (let
    [n : i64 (string.string-length line)]
    [i : i64 0]
    [depth : i64 0]
    [in-str : bool false]
    (while (< i n)
      (let
        [c : i64 (cast (string.string-ref line i) : i64)]
        (cond
          [in-str
            (cond
              [(= c 92) (+= i 1)]
              [(= c 34) (set! in-str false)]
              [else unit])]
          [(= c 34) (set! in-str true)]
          [(or (= c 40) (= c 91)) (+= depth 1)]
          [(or (= c 41) (= c 93)) (-= depth 1)]
          [else unit]))
      (+= i 1))
    depth))

;; The decimal integer starting at `at`.
(define (int-at [line : (& line str)] [at : i64]) : i64
  (let
    [n : i64 (string.string-length line)]
    [i : i64 at]
    [v : i64 0]
    (while (and
      (< i n)
      (>= (cast (string.string-ref line i) : i64) 48)
      (<= (cast (string.string-ref line i) : i64) 57))
      (set! v (+ (* v 10) (- (cast (string.string-ref line i) : i64) 48)))
      (+= i 1))
    v))

(define (replace-all [text : String] [old : (& old str)] [new : (& new str)]) : String
  (let
    [s : String text]
    (while (string.contains (& s) old)
      (set! s (string.replace s (string.copy old) (string.copy new))))
    s))

(define (pad [n : i64]) : String
  (string.substring "                    " 0 n))

;; ---------------------------------------------------------------------------
;; Strategies
;; One of the enabled kinds in `kinds` (a subset of expr/twice/shadow), or 0
;; for none; a kind is chosen three times as often as none.
(define (pick-kind! [g : (&mut g gen.GenState)] [kinds : i64]) : i64
  (let
    [cands : (Array i64 3) (array f-expr f-twice f-shadow)]
    [c : i64 0]
    [j : i64 0]
    (while (< j 3)
      (when (has? kinds (array-ref cands j)) (+= c 1))
      (+= j 1))
    (if (= c 0)
      0
      (let
        [d : i64 (gen.gen-range! g 0 (+ (* c 3) 1))]
        [want : i64 (% (- d 1) c)]
        [picked : i64 0]
        (set! j 0)
        (when
          (> d 0)
          (while (< j 3)
            (when
              (has? kinds (array-ref cands j))
              (when (= want 0) (set! picked (array-ref cands j)))
              (-= want 1))
            (+= j 1)))
        picked))))

;; Operands through macros: Expr parameters used once (take/peek/bump),
;; several times (mix in both arms) or under shadowing binders.
(define (rewrite-operands [text : String] [kind : i64]) : String
  (cond
    [(= kind f-expr)
      (replace-all
        (replace-all
          (replace-all text "(take " "(fz-take ")
          "(peek "
          "(fz-peek ")
        "(bump "
        "(fz-bump ")]
    [(= kind f-twice) (replace-all text "(mix acc " "(fz-mix2 acc ")]
    [(= kind f-shadow) (replace-all text "(mix acc " "(fz-mixs acc ")]
    [else text]))

(define (wrap-stmt [body : String] [kind : i64]) : String
  (cond
    [(= kind f-expr) (str_cat.str-cat "(fz-stmt (begin " body "))")]
    [(= kind f-twice) (str_cat.str-cat "(fz-twice k (begin " body "))")]
    [(= kind f-shadow) (str_cat.str-cat "(fz-shadow (begin " body "))")]
    [else body]))

;; A one-line statement: operand rewrite, then statement wrap.
(define (rewrite-stmt
  [g : (&mut g gen.GenState)]
  [flags : i64]
  [line : (& line str)]) : String
  (let
    [ind : i64 (indent-of line)]
    [body : String
      (string.substring line ind (- (string.string-length line) ind))]
    [op-kind : i64 (pick-kind! g flags)]
    [stmt-kind : i64 (pick-kind! g flags)]
    (str_cat.str-cat
      (pad ind)
      (wrap-stmt (rewrite-operands body op-kind) stmt-kind))))

(define (emit-line!
  [g : (&mut g gen.GenState)]
  [text : String]
  [bad-only : bool]) : unit
  (if bad-only
    (gen.emit-bad! g text)
    (gen.emit! g text)))

;; Re-emits a core case through strategy `strategy`.
(define (transform
  [g : (&mut g gen.GenState)]
  [lines : (& lines svec.Vec)]
  [inj : i64]
  [flags : i64]) : unit
  (let
    [n : i64 (svec.len lines)]
    [i : i64 0]
    [in-scen : bool false]
    [macros-done : bool false]
    [group-open : bool false]
    [group-left : i64 0]
    [body-kind : i64 0]
    (while (< i n)
      (let
        [line : String (svec.get lines i "")]
        [bad-only : bool (= i inj)]
        [ind : i64 (indent-of (& line))]
        [top-stmt : bool
          (and
            in-scen
            (= ind 4)
            (not (starts? (& line) 4 "["))
            (not (string.eq (& line) "    acc))")))]
        (when
          (and top-stmt (has? flags f-seq) (not bad-only))
          (when
            (and group-open (<= group-left 0))
            (gen.emit! g "    )")
            (set! group-open false))
          (when
            (and (not group-open) (= (gen.gen-range! g 0 2) 0))
            (gen.emit! g "    (fz-seq")
            (set! group-open true)
            (set! group-left (gen.gen-range! g 1 5)))
          (when group-open (-= group-left 1)))
        (cond
          [(starts? (& line) 0 "(define (sc")
            (when (not macros-done) (emit-macros! g) (set! macros-done true))
            (set! in-scen true)
            (gen.emit! g line)]
          [(starts? (& line) 0 "(define (main)")
            (set! in-scen false)
            (gen.emit! g line)]
          [(not in-scen)
            ;; Only one-line prelude declarations: a scenario function
            ;; spliced by a `: Decls` macro loses its parameters inside a
            ;; nested expression macro (#11151).
            (if (and
              (has? flags f-decl)
              (starts? (& line) 0 "(def")
              (= (balance (& line)) 0)
              (> (gen.gen-range! g 0 4) 0))
              (gen.emit! g (str_cat.str-cat "(fz-decl " line ")"))
              (gen.emit! g line))
            (when
              (and (= i 0) (has? flags f-for))
              (gen.emit! g "(import stdlib.iterator)"))]
          [(and (= ind 2) (starts? (& line) 2 "(let "))
            (set!
              body-kind
              (if (has? flags f-body)
                (gen.gen-range! g 0 3)
                0))
            (gen.emit!
              g
              (cond
                [(= body-kind 1) (str_cat.str-cat "  (fz-body " line)]
                [(= body-kind 2) (str_cat.str-cat "  (fz-body-e " line)]
                [else line]))]
          [(string.eq (& line) "    acc))")
            (when group-open (gen.emit! g "    )") (set! group-open false))
            (gen.emit!
              g
              (if (> body-kind 0)
                "    acc)))"
                line))]
          [(and (has? flags f-for) (starts? (& line) ind "(let [i : i64 0]"))
            ;; `(let [i 0] (while (< i N) (+= i 1) ...))` and the `while true`
            ;; form with `(when (> i N) (break))` both run i = 1..N.
            (let
              [head : String (svec.get lines (+ i 1) "")]
              [limit-line : String
                (if (starts? (& head) (+ ind 1) "(while (< i ")
                  (string.copy (& head))
                  (svec.get lines (+ i 3) ""))]
              [limit : i64 (int-at (& limit-line) (+ ind 13))]
              (gen.emit! g (str_cat.str-cat (pad ind) "(begin"))
              (gen.emit!
                g
                (str_cat.str-cat
                  (pad (+ ind 1))
                  (if (= (gen.gen-range! g 0 2) 0)
                    (str_cat.str-cat
                      "(for [i (iterator.range 1 "
                      (gen.num (+ limit 1)))
                    (str_cat.str-cat
                      "(for [i (iterator.range-inclusive 1 "
                      (gen.num limit)))
                  ")]"))
              ;; Skip the `while` head and the `(+= i 1)` step.
              (+= i 2))]
          [(and
              (> ind 2)
              (not (starts? (& line) ind "["))
              (= (balance (& line)) 0))
            (let
              [text : String
                (if (has? flags f-for)
                  (replace-all
                    line
                    "(let [vj : i64 0] (while (< vj 2) (+= vj 1) "
                    "(begin (for [vj (iterator.range 1 3)] ")
                  line)]
              (emit-line! g (rewrite-stmt g flags (& text)) bad-only))]
          [else (emit-line! g line bad-only)]))
      (+= i 1))))

;; Family 6 case from the core case of the same index; `state` is the core
;; pass's state after `gen-reseed!` to the family seed.
(define (generate [core : gen.Case] [state : gen.GenState]) : gen.Case
  (let
    [good : svec.Vec (split-lines (& core.good))]
    [bad : svec.Vec (split-lines (& core.bad))]
    [inj : i64 0]
    [g : gen.GenState state]
    [strategy : i64 (gen.gen-range! (&mut g) 0 strategy-count)]
    (while (and
      (< inj (svec.len (& good)))
      (string.eq (& (svec.get (& good) inj "")) (& (svec.get (& bad) inj ""))))
      (+= inj 1))
    (transform (&mut g) (& bad) inj (strategy-flags strategy))
    (gen.finish
      (& g)
      core.class
      (str_cat.str-cat (strategy-name strategy) "+" core.wrap)
      core.code
      core.expect)))