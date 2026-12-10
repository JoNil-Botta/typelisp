;; gen - generator primitives shared by every soundness-fuzz family: the
;; seeded draw stream, the paired valid/invalid emitters, and the case record
;; a family returns.
;;
;; Every choice a family makes is one `gen-range!` draw. The state records the
;; normalized draw sequence (each value is the offset `v` in `lo + v`), and a
;; state built by `gen-replay` takes its draws from such a sequence instead of
;; the seeded stream, so the reducer can shrink the sequence and regenerate a
;; well-formed case. Recording never changes a draw.
(import stdlib.random)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector i64) as ivec)

(defstruct GenState
  (seed i64)
  (good svec.Vec)
  (bad svec.Vec)
  (names i64)
  (viol-scen i64)
  (viol-block i64)
  (viol-class i64)
  (viol-wrap i64)
  (choices ivec.Vec)
  (replaying bool)
  (replay ivec.Vec)
  (replay-pos i64))

;; The stdlib generator is linear, so neighbouring seeds would start with
;; correlated draws. Xor-shift rounds make the start state nonlinear in `seed`.
(define (scramble-seed [seed : i64]) : i64
  (let
    [v : i64
      (bit-and
        (if (< seed 0)
          (neg seed)
          seed)
        2147483647)]
    [round : i64 0]
    (while (< round 4)
      (set! v (bit-xor (% (+ (* v 48271) 12345) 2147483647) (shr v 11)))
      (+= round 1))
    v))

(define (gen-init [seed : i64]) : GenState
  (gen-start seed false (ivec.new)))

;; A state that draws from `choices` (one offset per `gen-range!`, reduced
;; modulo the draw's span) and draws 0 once the sequence is exhausted.
(define (gen-replay [seed : i64] [choices : ivec.Vec]) : GenState
  (gen-start seed true choices))

(define (gen-start [seed : i64] [replaying : bool] [replay : ivec.Vec]) : GenState
  (GenState
    (stream-start seed)
    (svec.new)
    (svec.new)
    0
    -1
    -1
    0
    0
    (ivec.new)
    replaying
    replay
    0))

;; The draw stream state a fresh `gen-init seed` starts from.
(define (stream-start [seed : i64]) : i64
  (let
    [mixed : i64 (scramble-seed seed)]
    [s0 : random.RandomState (random.seed mixed)]
    [d1 : random.RandomDraw (random.next s0)]
    [d2 : random.RandomDraw (random.next (random.draw-state d1))]
    (random.state-seed (random.draw-state d2))))

;; Starts a second generation pass on `g` as if from `gen-init seed`: the
;; output, names and violation are cleared and the seeded stream restarts
;; from `seed`, while the recorded choices and a replay continue, so a
;; family built from two passes (family 6) still records one draw sequence.
(define (gen-reseed! [g : (&mut g GenState)] [seed : i64]) : unit
  (set! g.seed (stream-start seed))
  (set! g.good (svec.new))
  (set! g.bad (svec.new))
  (set! g.names 0)
  (set! g.viol-scen -1)
  (set! g.viol-block -1)
  (set! g.viol-class 0)
  (set! g.viol-wrap 0))

(define (gen-next! [g : (&mut g GenState)]) : i64
  (let
    [draw : random.RandomDraw (random.next (random.seed g.seed))]
    [v : i64 (random.draw-value draw)]
    (set! g.seed (random.state-seed (random.draw-state draw)))
    (if (< v 0)
      (bit-and (neg v) 1073741823)
      v)))

(define (gen-range! [g : (&mut g GenState)] [lo : i64] [hi : i64]) : i64
  (let
    [span : i64 (- hi lo)]
    (if (<= span 0)
      lo
      (let
        [v : i64
          (cond
            [(not g.replaying) (% (gen-next! g) span)]
            [(< g.replay-pos (ivec.len (& g.replay)))
              (% (ivec.get (& g.replay) g.replay-pos 0) span)]
            [else 0])]
        (+= g.replay-pos 1)
        (ivec.push-ref! (&mut g.choices) v)
        (+ lo v)))))

(define (copy-choices [src : (& src ivec.Vec)]) : ivec.Vec
  (let
    [out : ivec.Vec (ivec.new)]
    [i : i64 0]
    (while (< i (ivec.len src))
      (ivec.push-ref! (&mut out) (ivec.get src i 0))
      (+= i 1))
    out))

(define (fresh-name! [g : (&mut g GenState)] [prefix : (& prefix str)]) : String
  (+= g.names 1)
  (str_cat.str-cat (string.copy prefix) (string.int->string g.names)))

;; Append to both the valid program and its invalid twin.
(define (emit! [g : (&mut g GenState)] [text : String]) : unit
  (svec.push-ref! (&mut g.bad) (string.copy (& text)))
  (svec.push-ref! (&mut g.good) text)
  (svec.push-ref! (&mut g.good) "\n")
  (svec.push-ref! (&mut g.bad) "\n"))

;; Append to the invalid twin only.
;; What every family's program declares after its imports: the arena-poison
;; hook and the `report` line the driver reads back.
(define (emit-report-prelude! [g : (&mut g GenState)]) : unit
  (emit! g "")
  (emit! g "(extern (tl_arena_poison_enable) : unit)")
  (emit! g "")
  (emit! g "(define (write-str [s : (& s str)]) : unit")
  (emit! g "  (let [len : i64 (runtime.string-length s)]")
  (emit! g "    (unsafe (runtime.os-write 1 (string-data s) len))")
  (emit! g "    unit))")
  (emit! g "")
  (emit! g "(define (report [out : i64] [hits : i64]) : unit")
  (emit!
    g
    "  (let [s1 : String (runtime.int-to-string out)] [s2 : String (runtime.int-to-string hits)]")
  (emit! g "    (write-str \"out=\")")
  (emit! g "    (write-str (& s1))")
  (emit! g "    (write-str \" hits=\")")
  (emit! g "    (write-str (& s2))")
  (emit! g "    (write-str \"\\n\")))")
  (emit! g ""))

;; Every family's `main`: run scenarios `sc0`..`sc<count-1>` with their drawn
;; `k`s, mix the results and report them with the `hits` global.
(define (emit-main!
  [g : (&mut g GenState)]
  [ks : (& ks (Slice i64))]
  [count : i64]
  [hits : (& hits str)]) : unit
  (let
    [j : i64 0]
    (emit! g "(define (main) : i64")
    (emit! g "  (tl_arena_poison_enable)")
    (emit! g "  (let [out : i64 0]")
    (while (< j count)
      (emit!
        g
        (str_cat.str-cat
          "    (set! out (mix out (sc"
          (num j)
          " "
          (num (array-ref ks j))
          ")))"))
      (+= j 1))
    (emit! g (str_cat.str-cat "    (report out " (string.copy hits) ")"))
    (emit! g "    0))")))

;; The lines of `text`, without their newlines.
(define (split-lines [text : (& text str)]) : svec.Vec
  (let
    [lines : svec.Vec (svec.new)]
    [n : i64 (string.string-length text)]
    [start : i64 0]
    (while (< start n)
      (let
        [nl : i64 (string.index-of-byte text start (cast 10 : u8))]
        [end : i64
          (if (< nl 0)
            n
            nl)]
        (svec.push-ref!
          (&mut lines)
          (string.substring text start (- end start)))
        (set! start (+ end 1))))
    lines))

(define (emit-bad! [g : (&mut g GenState)] [text : String]) : unit
  (svec.push-ref! (&mut g.bad) text)
  (svec.push-ref! (&mut g.bad) "\n"))

(define (render-chunks [chunks : (& chunks svec.Vec)]) : String
  (let
    [buf : text_buf.TextBuf (text_buf.empty)]
    [n : i64 (svec.len chunks)]
    [i : i64 0]
    (while (< i n)
      (text_buf.append! buf (svec.get chunks i ""))
      (+= i 1))
    (text_buf.render buf)))

(define (num [v : i64]) : String
  (string.int->string v))

(define (mix [a : i64] [x : i64]) : i64
  (bit-and (+ (* a 3) x) 1048575))

;; One generated case: the valid program, its invalid twin, the twin's
;; violation class, the control-flow wrapper around the violation, the error
;; code the twin's first diagnostic must carry, and the valid program's exact
;; expected stdout (`out=<value> hits=<cleanup-sum>`), and the draw sequence
;; that generated it.
(defstruct Case
  (good String)
  (bad String)
  (class String)
  (wrap String)
  (code String)
  (expect String)
  (choices ivec.Vec))

;; Seed identity: seed = family * family-span + index. Family 0 is the core
;; ownership generator in main.tl; its seeds generate exactly what they did
;; before families existed, so the CI smoke range never moves.
(define family-span : i64
  1000000)

;; Wraps a family's finished generator state into a case.
(define (finish
  [g : (& g GenState)]
  [class : String]
  [wrap : String]
  [code : String]
  [expect : String]) : Case
  (Case
    (render-chunks (& g.good))
    (render-chunks (& g.bad))
    class
    wrap
    code
    expect
    (copy-choices (& g.choices))))