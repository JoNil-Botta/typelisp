;; %rbp frame anchoring of cold functions. A cold function whose register
;; plan leaves %rbp unused is anchored (`%rbp = %rsp + A`) whenever the anchor
;; scorer's net byte estimate clears its margin, whatever the frame size (warm
;; -O2 functions need a frame of at least 1 KiB). `wide-frame` copies a
;; by-value struct and seven scalars through stack slots, so moving those %rsp
;; SIB and disp32 accesses to disp8 %rbp accesses outweighs the extra push,
;; anchor setup and pop. `narrow-frame` only stores a few outgoing stack
;; arguments, too few frame accesses for any anchor to pay off.
(defstruct Quad
  (a i64)
  (b i64)
  (c i64)
  (d i64))

;; Never-taken self-recursion in each function below keeps inlining and TCO
;; from folding the named bodies away, so the asm-shape gate can inspect them.
(define (quad-mix
  [q : Quad]
  [x : i64]
  [y : i64]
  [z : i64]
  [w : i64]
  [v : i64]
  [u : bool]
  [t : bool]
  [s : i64]) : Quad
  (if (< x -999999)
    (quad-mix q (- x 1) y z w v u t s)
    (Quad
      (+ q.a x)
      (+
        q.b
        (if u
          y
          z))
      (+
        q.c
        (if t
          w
          v))
      (+ q.d s))))

(define (quad-seed [x : i64]) : i64
  (if (< x -999999)
    (quad-seed (- x 1))
    (* x 3)))

(define (wide-frame
  [q : Quad]
  [x : i64]
  [y : i64]
  [z : i64]
  [w : i64]
  [v : i64]
  [u : bool]
  [t : bool])
  (:cold) : Quad
  (if (< x -999999)
    (wide-frame q (- x 1) y z w v u t)
    (quad-mix q x y z w v u t (quad-seed x))))

(define (sum8
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [g : i64]
  [h : i64]) : i64
  (if (< a -999999)
    (sum8 (- a 1) b c d e f g h)
    (+ (+ (+ a b) (+ c d)) (+ (+ e f) (+ g h)))))

(define (narrow-frame [x : i64])
  (:cold) : i64
  (if (< x -999999)
    (narrow-frame (- x 1))
    (+ (sum8 x 1 2 3 4 5 6 7) x)))

;; (1 + 5) + (2 + 6) + (3 + 9) + (4 + 15) = 45, and 2 + 28 + 2 = 32.
(define (main) : i64
  (let
    [q : Quad (wide-frame (Quad 1 2 3 4) 5 6 7 8 9 true false)]
    (+ (+ (+ q.a q.b) (+ q.c q.d)) (narrow-frame 2))))