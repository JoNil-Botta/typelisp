;; gen - generator primitives shared by every soundness-fuzz family: the
;; seeded draw stream, the paired valid/invalid emitters, and the case record
;; a family returns.
(import stdlib.random)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)

(defstruct GenState
  (seed i64)
  (good svec.Vec)
  (bad svec.Vec)
  (names i64)
  (viol-scen i64)
  (viol-block i64)
  (viol-class i64)
  (viol-wrap i64))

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
  (let
    [mixed : i64 (scramble-seed seed)]
    [s0 : random.RandomState (random.seed mixed)]
    [d1 : random.RandomDraw (random.next s0)]
    [d2 : random.RandomDraw (random.next (random.draw-state d1))]
    (GenState
      (random.state-seed (random.draw-state d2))
      (svec.new)
      (svec.new)
      0
      -1
      -1
      0
      0)))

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
      (+ lo (% (gen-next! g) span)))))

(define (fresh-name! [g : (&mut g GenState)] [prefix : (& prefix str)]) : String
  (set! g.names (+ g.names 1))
  (str_cat.str-cat (string.copy prefix) (string.int->string g.names)))

;; Append to both the valid program and its invalid twin.
(define (emit! [g : (&mut g GenState)] [text : String]) : unit
  (svec.push-ref! (&mut g.bad) (string.copy (& text)))
  (svec.push-ref! (&mut g.good) text)
  (svec.push-ref! (&mut g.good) "\n")
  (svec.push-ref! (&mut g.bad) "\n"))

;; Append to the invalid twin only.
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
;; expected stdout (`out=<value> hits=<cleanup-sum>`).
(defstruct Case
  (good String)
  (bad String)
  (class String)
  (wrap String)
  (code String)
  (expect String))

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
    expect))