(import stdlib.comptime)
(import stdlib.debug)
(import stdlib.format)
(import stdlib.str_cat)
(import stdlib.string)

(defenum Link
  (End i64)
  (Next (Box Link)))

(defstruct Left
  (link Link))

(defstruct Right
  (link Link))

(defstruct Diamond
  (left Left)
  (right Right))

(defenum MutualLeft
  (Empty)
  (Forward (Box MutualRight)))

(defenum MutualRight
  (Back (Box MutualLeft)))

;; Each distinct length contributes an ordinal. All columns converge on the
;; same double Box, then on the recursive Link and its i64 payload.
(defstruct Wide
  (f1 (Array (Box (Box Link)) 1))
  (f2 (Array (Box (Box Link)) 2))
  (f3 (Array (Box (Box Link)) 3))
  (f4 (Array (Box (Box Link)) 4))
  (f5 (Array (Box (Box Link)) 5))
  (f6 (Array (Box (Box Link)) 6))
  (f7 (Array (Box (Box Link)) 7))
  (f8 (Array (Box (Box Link)) 8))
  (f9 (Array (Box (Box Link)) 9))
  (f10 (Array (Box (Box Link)) 10))
  (f11 (Array (Box (Box Link)) 11))
  (f12 (Array (Box (Box Link)) 12))
  (f13 (Array (Box (Box Link)) 13))
  (f14 (Array (Box (Box Link)) 14))
  (f15 (Array (Box (Box Link)) 15))
  (f16 (Array (Box (Box Link)) 16))
  (f17 (Array (Box (Box Link)) 17))
  (f18 (Array (Box (Box Link)) 18))
  (f19 (Array (Box (Box Link)) 19))
  (f20 (Array (Box (Box Link)) 20))
  (f21 (Array (Box (Box Link)) 21))
  (f22 (Array (Box (Box Link)) 22))
  (f23 (Array (Box (Box Link)) 23))
  (f24 (Array (Box (Box Link)) 24))
  (f25 (Array (Box (Box Link)) 25))
  (f26 (Array (Box (Box Link)) 26))
  (f27 (Array (Box (Box Link)) 27))
  (f28 (Array (Box (Box Link)) 28))
  (f29 (Array (Box (Box Link)) 29))
  (f30 (Array (Box (Box Link)) 30))
  (f31 (Array (Box (Box Link)) 31))
  (f32 (Array (Box (Box Link)) 32)))

(import (stdlib.debug.derive MutualLeft) as mutual)
(import (stdlib.debug.derive Wide) as wide)
(import (stdlib.debug.derive Diamond) as graph)
(import (stdlib.debug.derive Link) as chain)

; Diamond, Left, Right, Link, i64, Box<Link>. The second path to Link
; and the back edge must reuse the already assigned ordinal.
(defmacro (writer-for? [mod : Module] [name : Expr] [T : type]) : bool
  (let
    [owner : String (comptime.module-name mod)]
    [entry : String (comptime.expr-string-value name)]
    (if (comptime.module-value? owner entry)
      (let
        [signature : Expr (comptime.module-value-type owner entry)]
        (comptime.expr-bool
          (string.eq
            (type-key
              (reference-element-type (function-param-type signature 0)))
            (type-key T))))
      (comptime.expr-bool false))))

(defmacro (has-writer? [mod : Module] [name : Expr]) : bool
  (comptime.expr-bool
    (comptime.module-value?
      (comptime.module-name mod)
      (comptime.expr-string-value name))))

(define (links [n : i64]) : Link
  (if (= n 0)
    (End 7)
    (Next (box (links (- n 1))))))

(define (expected [n : i64] [end : String]) : String
  (if (= n 0)
    end
    (str_cat.str-cat "Next(" (expected (- n 1) end) ")")))

(define (main) : i64
  (let
    [shallow (links 0)]
    [near (links 31)]
    [limit (links 32)]
    [beyond (links 33)]
    (if (and
      (writer-for? mutual "debug-root" MutualLeft)
      (writer-for? mutual "debug-node-1" (Box MutualRight))
      (writer-for? mutual "debug-node-2" MutualRight)
      (writer-for? mutual "debug-node-3" (Box MutualLeft))
      (not (has-writer? mutual "debug-node-4"))
      (writer-for? wide "debug-root" Wide)
      (writer-for? wide "debug-node-1" (Array (Box (Box Link)) 1))
      (writer-for? wide "debug-node-32" (Array (Box (Box Link)) 32))
      (writer-for? wide "debug-node-33" (Box (Box Link)))
      (writer-for? wide "debug-node-34" (Box Link))
      (writer-for? wide "debug-node-35" Link)
      (writer-for? wide "debug-node-36" i64)
      (not (has-writer? wide "debug-node-37"))
      (writer-for? graph "debug-root" Diamond)
      (writer-for? graph "debug-node-1" Left)
      (writer-for? graph "debug-node-2" Right)
      (writer-for? graph "debug-node-3" Link)
      (writer-for? graph "debug-node-4" i64)
      (writer-for? graph "debug-node-5" (Box Link))
      (not (has-writer? graph "debug-node-6"))
      (string.eq (format.format "{:?}" shallow) "End(7)")
      (string.eq (format.format "{:?}" near) (expected 31 "End(7)"))
      (string.eq (format.format "{:?}" limit) (expected 32 "End(...)"))
      (string.eq (format.format "{:?}" beyond) (expected 32 "Next(...)")))
      42
      1)))