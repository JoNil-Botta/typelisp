;; C exports rendered by `typelisp header` (#7396/#7397). The C driver
;; includes the committed golden header ffi_header_basic.h, whose layout
;; _Static_asserts the C compiler checks, and calls every export through it.
;; scripts/verify-ffi-header-c.sh regenerates the header and diffs it.
(defstruct Vec3
  (:repr c)
  (x i32)
  (y i32)
  (z i32))

;; Kebab-case on purpose: exercises the `-` -> `_` C spelling.
;; lint-allow: type-name-case
(defstruct sample-rec
  (:repr c)
  (pos Vec3)
  (scale f64)
  (tags (Array u8 4))
  (is-live bool)
  (next (MutPtr sample-rec)))

(defstruct Counter
  (:opaque)
  (value i64))

(define (add [a : i32] [b : i32])
  (:export-symbol "fh_add") : i32
  (+ a b))

(define (widen [a : i8] [b : u16] [c : u32] [d : i64])
  (:export-symbol "fh_widen") : i64
  (+ (cast a : i64) (cast b : i64) (cast c : i64) d))

(define (mix [a : f32] [b : f64] [c : u8])
  (:export-symbol "fh_mix") : f64
  (+ (cast a : f64) b (cast c : f64)))

(define (vec-dot [a : (Ptr Vec3)] [b : (Ptr Vec3)])
  (:export-symbol "fh_vec_dot") : i64
  (unsafe
    (+
      (* (cast (deref a).x : i64) (cast (deref b).x : i64))
      (* (cast (deref a).y : i64) (cast (deref b).y : i64))
      (* (cast (deref a).z : i64) (cast (deref b).z : i64)))))

(define (rec-fill [r : (MutPtr sample-rec)] [seed : i32])
  (:export-symbol "fh_rec_fill") : unit
  (unsafe
    (begin
      (set! (deref r).pos (Vec3 seed (+ seed 1) (+ seed 2)))
      (set! (deref r).scale 2.5)
      (set! (deref r).tags (array 1 2 3 (cast seed : u8)))
      (set! (deref r).is-live true)
      (set! (deref r).next r))))

(define (is-positive [x : i64])
  (:export-symbol "fh_is_positive") : bool
  (> x 0))

(define (counter-bump [c : (MutPtr Counter)])
  (:export-symbol "fh_counter_bump") : i64
  (unsafe
    (begin
      (set! (deref c).value (+ (deref c).value 1))
      (deref c).value)))

(define (answer)
  (:export-symbol "fh_answer") : i64
  42)

;; Seven integer and three float arguments: the seventh integer goes on the
;; stack on System V, and every argument after the fourth on Win64.
(define (spill
  [a : i64]
  [b : f64]
  [c : i32]
  [d : f32]
  [e : u8]
  [f : i64]
  [g : f64]
  [h : i16]
  [i : i64]
  [j : u32])
  (:export-symbol "fh_spill") : f64
  (+
    (cast a : f64)
    (* b 2.0)
    (* (cast c : f64) 3.0)
    (* (cast d : f64) 4.0)
    (* (cast e : f64) 5.0)
    (* (cast f : f64) 6.0)
    (* g 7.0)
    (* (cast h : f64) 8.0)
    (* (cast i : f64) 9.0)
    (* (cast j : f64) 10.0)))

;; A raw link symbol with a non-C signature: never in the header.
(define (raw-hidden [_s : String])
  (:export-symbol "fh_raw_hidden") : i64
  0)

(extern (ffi_header_basic_drive) : i64)

(define (main) : i64
  (ffi_header_basic_drive))