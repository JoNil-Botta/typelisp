;; FORCING TEST for the static inliner's per-caller block cap at a loop site.
;;
;; `slab-hit` is loop-free and call-free once its `f32-min`/`f32-max` helpers
;; are band-inlined, but every helper leaves a diamond behind, so the body
;; carries several times more blocks than its instruction count would suggest.
;; `trace` calls it at two sites inside its traversal loop. The first copy fits
;; the ordinary block cap; the second one used to be refused on blocks alone
;; while the caller sat well under its instruction cap. A loop-free callee at a
;; loop site now takes the larger block cap, and both copies are inlined.
;;
;; The exit code proves the values; the shape is pinned in
;; tests/codegen/asm-shape.d/static-inliner.cases.
(import stdlib.iterator)
(import stdlib.vector)

(defstruct Box
  (min-x f32)
  (min-y f32)
  (min-z f32)
  (max-x f32)
  (max-y f32)
  (max-z f32)
  (left i32)
  (leaf i32))

(import (vector.vector Box core) as boxvec)

(define far : f32
  (cast 1000000.0 : f32))

(define (f32-min [a : f32] [b : f32]) : f32
  (if (< a b)
    a
    b))

(define (f32-max [a : f32] [b : f32]) : f32
  (if (> a b)
    a
    b))

(define (slab-hit
  [box : (& Box)]
  [ox : f32]
  [oy : f32]
  [oz : f32]
  [inv-dx : f32]
  [inv-dy : f32]
  [inv-dz : f32]
  [best : f32]) : f32
  (let
    [tx1 : f32 (* (- box.min-x ox) inv-dx)]
    [tx2 : f32 (* (- box.max-x ox) inv-dx)]
    [tmin : f32 (f32-min tx1 tx2)]
    [tmax : f32 (f32-max tx1 tx2)]
    [ty1 : f32 (* (- box.min-y oy) inv-dy)]
    [ty2 : f32 (* (- box.max-y oy) inv-dy)]
    [tmin-y : f32 (f32-max tmin (f32-min ty1 ty2))]
    [tmax-y : f32 (f32-min tmax (f32-max ty1 ty2))]
    [tz1 : f32 (* (- box.min-z oz) inv-dz)]
    [tz2 : f32 (* (- box.max-z oz) inv-dz)]
    [tmin-z : f32 (f32-max tmin-y (f32-min tz1 tz2))]
    [tmax-z : f32 (f32-min tmax-y (f32-max tz1 tz2))]
    (if (and (>= tmax-z tmin-z) (< tmin-z best) (> tmax-z (cast 0.0 : f32)))
      (if (> tmin-z (cast 0.0 : f32))
        tmin-z
        (cast 0.0 : f32))
      far)))

;; Walk the box tree front to back and return the nearest leaf entry distance.
(define (trace
  [boxes : (& boxes (Slice Box))]
  [ox : f32]
  [oy : f32]
  [oz : f32]
  [inv-dx : f32]
  [inv-dy : f32]
  [inv-dz : f32]) : f32
  (let
    [best : f32 far]
    [stack : (Array i32 64) (make-array i32 64)]
    [sp : i64 0]
    [curr : i64 0]
    [active : bool true]
    (while active
      (let
        [box : (& boxes Box) (& (array-ref boxes curr))]
        [pop? : bool false]
        (if (!= box.leaf (cast 0 : i32))
          (begin
            (set!
              best
              (f32-min best (slab-hit box ox oy oz inv-dx inv-dy inv-dz best)))
            (set! pop? true))
          (let
            [left : i64 (cast box.left : i64)]
            [right : i64 (+ left 1)]
            [dist-l : f32
              (slab-hit
                (& (array-ref boxes left))
                ox
                oy
                oz
                inv-dx
                inv-dy
                inv-dz
                best)]
            [dist-r : f32
              (slab-hit
                (& (array-ref boxes right))
                ox
                oy
                oz
                inv-dx
                inv-dy
                inv-dz
                best)]
            (cond
              [(and (< dist-l far) (< dist-r far))
                (if (<= dist-l dist-r)
                  (begin
                    (set! (array-ref stack sp) (cast right : i32))
                    (set! curr left))
                  (begin
                    (set! (array-ref stack sp) (cast left : i32))
                    (set! curr right)))
                (set! sp (+ sp 1))]
              [(< dist-l far) (set! curr left)]
              [(< dist-r far) (set! curr right)]
              [else (set! pop? true)])))
        (when
          pop?
          (if (= sp 0)
            (set! active false)
            (begin
              (set! sp (- sp 1))
              (set! curr (cast (array-ref stack sp) : i64)))))))
    best))

(define (unit-box [lo : f32] [hi : f32] [left : i32] [leaf : i32]) : Box
  (Box lo lo lo hi hi hi left leaf))

(define (main) : i64
  (let
    [boxes : boxvec.Vec (boxvec.with-capacity 8)]
    [total : i64 0]
    ;; A root over two inner boxes over four leaves along the diagonal.
    (boxvec.push! boxes (unit-box (cast 0.0 : f32) (cast 16.0 : f32) 1 0))
    (boxvec.push! boxes (unit-box (cast 0.0 : f32) (cast 8.0 : f32) 3 0))
    (boxvec.push! boxes (unit-box (cast 8.0 : f32) (cast 16.0 : f32) 5 0))
    (boxvec.push! boxes (unit-box (cast 0.0 : f32) (cast 4.0 : f32) 0 1))
    (boxvec.push! boxes (unit-box (cast 4.0 : f32) (cast 8.0 : f32) 0 1))
    (boxvec.push! boxes (unit-box (cast 8.0 : f32) (cast 12.0 : f32) 0 1))
    (boxvec.push! boxes (unit-box (cast 12.0 : f32) (cast 16.0 : f32) 0 1))
    (for [i (iterator.range 0 64)]
      (let
        [start : f32 (cast (- (% i 8) 4) : f32)]
        [t : f32
          (trace
            (boxvec.view (& boxes))
            start
            start
            start
            (cast 1.0 : f32)
            (cast 1.0 : f32)
            (cast 1.0 : f32))]
        (set! total (+ total (cast t : i64)))))
    total))