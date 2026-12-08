;; By-value C exports rendered by `typelisp header` (#10949, #10983). The C
;; driver includes the committed golden header ffi_header_byvalue.h and calls
;; every export through it, so C passes bool parameters and (:repr c) structs
;; by value and receives bool and struct results per the platform C ABI
;; (System V AMD64 on Linux, Microsoft x64 on Windows).
;; scripts/verify-ffi-header-c.sh regenerates the header and diffs it.
(defstruct Vec3
  (:repr c)
  (x i32)
  (y i32)
  (z i32))

(defstruct IntFloat
  (:repr c)
  (i i32)
  (f f32))

(defstruct Rgb
  (:repr c)
  (r u8)
  (g u8)
  (b u8))

(defstruct Big
  (:repr c)
  (a i64)
  (b i64)
  (c i64))

(defstruct Mixed
  (:repr c)
  (n i64)
  (d f64))

(defstruct Pair
  (:repr c)
  (x f32)
  (y f32))

(defstruct Segment
  (:repr c)
  (from Pair)
  (to Pair))

(defstruct Tagged
  (:repr c)
  (tag Rgb)
  (value IntFloat)
  (count i32))

(define (bool-xor [a : bool] [b : bool])
  (:export-symbol "fb_bool_xor") : bool
  (not (= a b)))

(define (bool-count
  [a : bool]
  [b : bool]
  [c : bool]
  [d : bool]
  [e : bool]
  [f : bool]
  [g : bool]
  [h : bool])
  (:export-symbol "fb_bool_count") : i64
  (+
    (if a
      1
      0)
    (if b
      2
      0)
    (if c
      4
      0)
    (if d
      8
      0)
    (if e
      16
      0)
    (if f
      32
      0)
    (if g
      64
      0)
    (if h
      128
      0)))

(define (vec3-scale [v : Vec3] [k : i32])
  (:export-symbol "fb_vec3_scale") : Vec3
  (Vec3 (* v.x k) (* v.y k) (* v.z k)))

(define (int-float-step [v : IntFloat])
  (:export-symbol "fb_int_float_step") : IntFloat
  (IntFloat (+ v.i 1) (* v.f 2.0)))

(define (rgb-invert [c : Rgb] [keep-green : bool])
  (:export-symbol "fb_rgb_invert") : Rgb
  (Rgb
    (- (cast 255 : u8) c.r)
    (if keep-green
      c.g
      (- (cast 255 : u8) c.g))
    (- (cast 255 : u8) c.b)))

(define (rgb-bright [c : Rgb])
  (:export-symbol "fb_rgb_bright") : bool
  (> (+ (cast c.r : i64) (cast c.g : i64) (cast c.b : i64)) 384))

(define (big-shift [v : Big] [by : i64])
  (:export-symbol "fb_big_shift") : Big
  (Big (+ v.b by) (+ v.c by) (+ v.a by)))

(define (big-sum [lead : i64] [v : Big] [tail : i64])
  (:export-symbol "fb_big_sum") : i64
  (+ lead (* v.a 10) (* v.b 100) (* v.c 1000) (* tail 10000)))

(define (mixed-swap [v : Mixed])
  (:export-symbol "fb_mixed_swap") : Mixed
  (Mixed (cast v.d : i64) (cast v.n : f64)))

(define (segment-flip [s : Segment])
  (:export-symbol "fb_segment_flip") : Segment
  (Segment s.to s.from))

(define (tagged-bump [t : Tagged] [on : bool])
  (:export-symbol "fb_tagged_bump") : Tagged
  (Tagged
    (Rgb (+ t.tag.r (cast 1 : u8)) t.tag.g t.tag.b)
    (IntFloat (+ t.value.i 10) (+ t.value.f 0.5))
    (if on
      (+ t.count 1)
      t.count)))

;; Every class at once: integer and SSE registers run out, so the later
;; structs and the bool go on the stack on both targets.
(define (spill
  [a : i32]
  [v : Vec3]
  [d : f64]
  [m : Mixed]
  [b : Big]
  [s : Segment]
  [f : IntFloat]
  [c : Rgb]
  [on : bool]
  [p : Pair])
  (:export-symbol "fb_spill") : f64
  (+
    (cast a : f64)
    (cast (+ v.x v.y v.z) : f64)
    d
    (cast m.n : f64)
    m.d
    (cast (+ b.a b.b b.c) : f64)
    (cast (+ s.from.x s.from.y s.to.x s.to.y) : f64)
    (cast f.i : f64)
    (cast f.f : f64)
    (cast (+ (cast c.r : i64) (cast c.g : i64) (cast c.b : i64)) : f64)
    (if on
      1000.0
      0.0)
    (cast (+ p.x p.y) : f64)))

(extern (ffi_header_byvalue_drive) : i64)

(define (main) : i64
  (ffi_header_byvalue_drive))