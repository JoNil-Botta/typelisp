;; Regression for #10949: C-ABI export entries for bool params (dirty upper bits,
;; reg + stack) and repr(C) structs by value across Linux SysV and Win64 MSVC.
;; Takes each C export's address via a data alias and invokes it through a CFunc
;; pointer so both the C-ABI caller and C-ABI export entry are exercised end-to-end.
(defstruct S1
  (:repr c)
  (a u8))

(defstruct S2
  (:repr c)
  (a u16))

(defstruct S3
  (:repr c)
  (a u8)
  (b u8)
  (c u8))

(defstruct Arr4
  (:repr c)
  (bytes (Array u8 4)))

(defstruct S7
  (:repr c)
  (bytes (Array u8 7)))

(defstruct F1
  (:repr c)
  (a f32))

(defstruct F2
  (:repr c)
  (a f32)
  (b f32))

(defstruct Vec3
  (:repr c)
  (x i32)
  (y i32)
  (z i32))

(defstruct Mix
  (:repr c)
  (a i32)
  (b f32))

(defstruct S16
  (:repr c)
  (a i64)
  (b i64))

(defstruct D2
  (:repr c)
  (a f64)
  (b f64))

(defstruct Mix16
  (:repr c)
  (a i64)
  (b f64))

(defstruct NestedInner
  (:repr c)
  (a u8)
  (b f32))

(defstruct NestedPad
  (:repr c)
  (x NestedInner)
  (y NestedInner))

(defstruct Big24
  (:repr c)
  (a i64)
  (b i64)
  (c i64))

(defstruct BigNonC
  (a i64)
  (b i64)
  (c i64))

(define (export-bool [x : bool])
  (:export-symbol "tl_cabi_repro_bool") : i64
  (if x
    1
    0))

(define (export-bool-stack
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : bool]
  [g : bool]
  [h : bool])
  (:export-symbol "tl_cabi_repro_bool_stack") : i64
  (+
    a
    b
    c
    d
    e
    (if f
      100
      0)
    (if g
      10
      0)
    (if h
      1
      0)))

(define (export-s1 [v : S1])
  (:export-symbol "tl_cabi_repro_s1") : S1
  (S1 (+ v.a (cast 1 : u8))))

(define (export-s2 [v : S2])
  (:export-symbol "tl_cabi_repro_s2") : S2
  (S2 (+ v.a (cast 2 : u16))))

(define (export-s3 [v : S3])
  (:export-symbol "tl_cabi_repro_s3") : S3
  (S3 (+ v.a (cast 1 : u8)) (+ v.b (cast 2 : u8)) (+ v.c (cast 3 : u8))))

(define (export-arr4 [v : Arr4])
  (:export-symbol "tl_cabi_repro_arr4") : Arr4
  (let
    [out : (Array u8 4)
      (array
        (+ (array-ref v.bytes 0) (cast 1 : u8))
        (array-ref v.bytes 1)
        (array-ref v.bytes 2)
        (+ (array-ref v.bytes 3) (cast 4 : u8)))]
    (Arr4 out)))

(define (export-s7 [v : S7])
  (:export-symbol "tl_cabi_repro_s7") : S7
  (let
    [out : (Array u8 7)
      (array
        (+ (array-ref v.bytes 0) (cast 1 : u8))
        (array-ref v.bytes 1)
        (array-ref v.bytes 2)
        (array-ref v.bytes 3)
        (array-ref v.bytes 4)
        (array-ref v.bytes 5)
        (+ (array-ref v.bytes 6) (cast 7 : u8)))]
    (S7 out)))

(define (export-f1 [v : F1])
  (:export-symbol "tl_cabi_repro_f1") : F1
  (F1 (+ v.a 2.0)))

(define (export-f2 [v : F2])
  (:export-symbol "tl_cabi_repro_f2") : F2
  (F2 v.b (+ v.a 1.0)))

(define (export-vec3-sum [v : Vec3])
  (:export-symbol "tl_cabi_repro_vec3_sum") : i32
  (+ v.x (+ v.y v.z)))

(define (export-vec3-make [x : i32])
  (:export-symbol "tl_cabi_repro_vec3_make") : Vec3
  (Vec3 x (+ x 1) (+ x 2)))

(define (export-mix [v : Mix])
  (:export-symbol "tl_cabi_repro_mix") : Mix
  (Mix (+ v.a 1) (+ v.b 0.5)))

(define (export-s16 [v : S16])
  (:export-symbol "tl_cabi_repro_s16") : S16
  (S16 v.b (+ v.a 1)))

(define (export-d2 [v : D2])
  (:export-symbol "tl_cabi_repro_d2") : D2
  (D2 v.b (+ v.a 1.0)))

(define (export-mix16 [v : Mix16])
  (:export-symbol "tl_cabi_repro_mix16") : Mix16
  (Mix16 (+ v.a 10) (+ v.b 1.25)))

(define (export-nested [v : NestedPad])
  (:export-symbol "tl_cabi_repro_nested") : NestedPad
  (NestedPad
    (NestedInner (+ v.x.a (cast 1 : u8)) (+ v.x.b 1.0))
    (NestedInner (+ v.y.a (cast 2 : u8)) (+ v.y.b 2.0))))

(define (export-big24-sum [a : i64] [b : Big24] [c : i64])
  (:export-symbol "tl_cabi_repro_big24_sum") : i64
  (+ a (* b.a 10) (* b.b 100) (* b.c 1000) (* c 10000)))

(define (export-big24-make [x : i64])
  (:export-symbol "tl_cabi_repro_big24_make") : Big24
  (Big24 x (+ x 1) (+ x 2)))

(define (export-bool-bignonc [b : bool])
  (:export-symbol "tl_cabi_repro_bool_bignonc") : BigNonC
  (if b
    (BigNonC 101 202 303)
    (BigNonC 11 22 33)))

(define (export-bool-tup2 [b : bool])
  (:export-symbol "tl_cabi_repro_bool_tup2") : (Tuple i64 i64)
  (if b
    (tuple 77 88)
    (tuple 12 34)))

(define (export-bool-takes-tup2 [b : bool] [t : (Tuple i64 i64)])
  (:export-symbol "tl_cabi_repro_bool_takes_tup2") : i64
  (match t
    [(tuple x y)
      (if b
        (+ x (* y 10))
        (- y x))]))

(define (export-bool-takes-arr2 [b : bool] [a : (Array i64 2)])
  (:export-symbol "tl_cabi_repro_bool_takes_arr2") : i64
  (if b
    (+ (array-ref a 0) (* (array-ref a 1) 100))
    (- (array-ref a 1) (array-ref a 0))))

(define (export-bool-takes-arr3 [b : bool] [a : (Array i64 3)])
  (:export-symbol "tl_cabi_repro_bool_takes_arr3") : i64
  (if b
    (+ (array-ref a 0) (* (array-ref a 1) 10) (* (array-ref a 2) 100))
    (- (array-ref a 2) (array-ref a 0))))

(define (export-s1-tup2 [s : S1] [t : (Tuple i64 i64)])
  (:export-symbol "tl_cabi_repro_s1_tup2") : (Tuple i64 i64)
  (match t
    [(tuple x y) (tuple (+ x (cast s.a : i64)) (+ y 5))]))

(extern sym-bool (:symbol "tl_cabi_repro_bool") : u8)
(extern sym-bool-stack (:symbol "tl_cabi_repro_bool_stack") : u8)
(extern sym-s1 (:symbol "tl_cabi_repro_s1") : u8)
(extern sym-s2 (:symbol "tl_cabi_repro_s2") : u8)
(extern sym-s3 (:symbol "tl_cabi_repro_s3") : u8)
(extern sym-arr4 (:symbol "tl_cabi_repro_arr4") : u8)
(extern sym-s7 (:symbol "tl_cabi_repro_s7") : u8)
(extern sym-f1 (:symbol "tl_cabi_repro_f1") : u8)
(extern sym-f2 (:symbol "tl_cabi_repro_f2") : u8)
(extern sym-vec3-sum (:symbol "tl_cabi_repro_vec3_sum") : u8)
(extern sym-vec3-make (:symbol "tl_cabi_repro_vec3_make") : u8)
(extern sym-mix (:symbol "tl_cabi_repro_mix") : u8)
(extern sym-s16 (:symbol "tl_cabi_repro_s16") : u8)
(extern sym-d2 (:symbol "tl_cabi_repro_d2") : u8)
(extern sym-mix16 (:symbol "tl_cabi_repro_mix16") : u8)
(extern sym-nested (:symbol "tl_cabi_repro_nested") : u8)
(extern sym-big24-sum (:symbol "tl_cabi_repro_big24_sum") : u8)
(extern sym-big24-make (:symbol "tl_cabi_repro_big24_make") : u8)
(extern sym-bool-bignonc (:symbol "tl_cabi_repro_bool_bignonc") : u8)
(extern sym-bool-tup2 (:symbol "tl_cabi_repro_bool_tup2") : u8)
(extern sym-bool-takes-tup2 (:symbol "tl_cabi_repro_bool_takes_tup2") : u8)
(extern sym-bool-takes-arr2 (:symbol "tl_cabi_repro_bool_takes_arr2") : u8)
(extern sym-bool-takes-arr3 (:symbol "tl_cabi_repro_bool_takes_arr3") : u8)
(extern sym-s1-tup2 (:symbol "tl_cabi_repro_s1_tup2") : u8)

(define (main) : i64
  (unsafe
    (let
      [a-bool : u64 (ptr->int (ptr-addr-of sym-bool))]
      [fn-bool : (CFunc non-null (-> u64 i64))
        (ptr-read
          (ptr-cast (ptr-addr-of a-bool) : (Ptr (CFunc non-null (-> u64 i64)))))]
      [a-bool-stack : u64 (ptr->int (ptr-addr-of sym-bool-stack))]
      [fn-bool-stack : (CFunc non-null (-> i64 i64 i64 i64 i64 u64 u64 u64 i64))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-bool-stack)
            : (Ptr (CFunc non-null (-> i64 i64 i64 i64 i64 u64 u64 u64 i64)))))]
      [a-s1 : u64 (ptr->int (ptr-addr-of sym-s1))]
      [fn-s1 : (CFunc non-null (-> S1 S1))
        (ptr-read
          (ptr-cast (ptr-addr-of a-s1) : (Ptr (CFunc non-null (-> S1 S1)))))]
      [a-s2 : u64 (ptr->int (ptr-addr-of sym-s2))]
      [fn-s2 : (CFunc non-null (-> S2 S2))
        (ptr-read
          (ptr-cast (ptr-addr-of a-s2) : (Ptr (CFunc non-null (-> S2 S2)))))]
      [a-s3 : u64 (ptr->int (ptr-addr-of sym-s3))]
      [fn-s3 : (CFunc non-null (-> S3 S3))
        (ptr-read
          (ptr-cast (ptr-addr-of a-s3) : (Ptr (CFunc non-null (-> S3 S3)))))]
      [a-arr4 : u64 (ptr->int (ptr-addr-of sym-arr4))]
      [fn-arr4 : (CFunc non-null (-> Arr4 Arr4))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-arr4)
            : (Ptr (CFunc non-null (-> Arr4 Arr4)))))]
      [a-s7 : u64 (ptr->int (ptr-addr-of sym-s7))]
      [fn-s7 : (CFunc non-null (-> S7 S7))
        (ptr-read
          (ptr-cast (ptr-addr-of a-s7) : (Ptr (CFunc non-null (-> S7 S7)))))]
      [a-f1 : u64 (ptr->int (ptr-addr-of sym-f1))]
      [fn-f1 : (CFunc non-null (-> F1 F1))
        (ptr-read
          (ptr-cast (ptr-addr-of a-f1) : (Ptr (CFunc non-null (-> F1 F1)))))]
      [a-f2 : u64 (ptr->int (ptr-addr-of sym-f2))]
      [fn-f2 : (CFunc non-null (-> F2 F2))
        (ptr-read
          (ptr-cast (ptr-addr-of a-f2) : (Ptr (CFunc non-null (-> F2 F2)))))]
      [a-vec3-sum : u64 (ptr->int (ptr-addr-of sym-vec3-sum))]
      [fn-vec3-sum : (CFunc non-null (-> Vec3 i32))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-vec3-sum)
            : (Ptr (CFunc non-null (-> Vec3 i32)))))]
      [a-vec3-make : u64 (ptr->int (ptr-addr-of sym-vec3-make))]
      [fn-vec3-make : (CFunc non-null (-> i32 Vec3))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-vec3-make)
            : (Ptr (CFunc non-null (-> i32 Vec3)))))]
      [a-mix : u64 (ptr->int (ptr-addr-of sym-mix))]
      [fn-mix : (CFunc non-null (-> Mix Mix))
        (ptr-read
          (ptr-cast (ptr-addr-of a-mix) : (Ptr (CFunc non-null (-> Mix Mix)))))]
      [a-s16 : u64 (ptr->int (ptr-addr-of sym-s16))]
      [fn-s16 : (CFunc non-null (-> S16 S16))
        (ptr-read
          (ptr-cast (ptr-addr-of a-s16) : (Ptr (CFunc non-null (-> S16 S16)))))]
      [a-d2 : u64 (ptr->int (ptr-addr-of sym-d2))]
      [fn-d2 : (CFunc non-null (-> D2 D2))
        (ptr-read
          (ptr-cast (ptr-addr-of a-d2) : (Ptr (CFunc non-null (-> D2 D2)))))]
      [a-mix16 : u64 (ptr->int (ptr-addr-of sym-mix16))]
      [fn-mix16 : (CFunc non-null (-> Mix16 Mix16))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-mix16)
            : (Ptr (CFunc non-null (-> Mix16 Mix16)))))]
      [a-nested : u64 (ptr->int (ptr-addr-of sym-nested))]
      [fn-nested : (CFunc non-null (-> NestedPad NestedPad))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-nested)
            : (Ptr (CFunc non-null (-> NestedPad NestedPad)))))]
      [a-big24-sum : u64 (ptr->int (ptr-addr-of sym-big24-sum))]
      [fn-big24-sum : (CFunc non-null (-> i64 Big24 i64 i64))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-big24-sum)
            : (Ptr (CFunc non-null (-> i64 Big24 i64 i64)))))]
      [a-big24-make : u64 (ptr->int (ptr-addr-of sym-big24-make))]
      [fn-big24-make : (CFunc non-null (-> i64 Big24))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-big24-make)
            : (Ptr (CFunc non-null (-> i64 Big24)))))]
      [a-bool-bignonc : u64 (ptr->int (ptr-addr-of sym-bool-bignonc))]
      [fn-bool-bignonc : (CFunc
        non-null
        (-> (MutPtr BigNonC) u64 (MutPtr BigNonC)))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-bool-bignonc)
            : (Ptr (CFunc non-null (-> (MutPtr BigNonC) u64 (MutPtr BigNonC))))))]
      [a-bool-tup2 : u64 (ptr->int (ptr-addr-of sym-bool-tup2))]
      [fn-bool-tup2 : (CFunc non-null (-> u64 S16))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-bool-tup2)
            : (Ptr (CFunc non-null (-> u64 S16)))))]
      [a-bool-takes-tup2 : u64 (ptr->int (ptr-addr-of sym-bool-takes-tup2))]
      [fn-bool-takes-tup2 : (CFunc non-null (-> u64 S16 i64))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-bool-takes-tup2)
            : (Ptr (CFunc non-null (-> u64 S16 i64)))))]
      [a-bool-takes-arr2 : u64 (ptr->int (ptr-addr-of sym-bool-takes-arr2))]
      [fn-bool-takes-arr2 : (CFunc non-null (-> u64 S16 i64))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-bool-takes-arr2)
            : (Ptr (CFunc non-null (-> u64 S16 i64)))))]
      [a-bool-takes-arr3 : u64 (ptr->int (ptr-addr-of sym-bool-takes-arr3))]
      [fn-bool-takes-arr3 : (CFunc non-null (-> u64 Big24 i64))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-bool-takes-arr3)
            : (Ptr (CFunc non-null (-> u64 Big24 i64)))))]
      [a-s1-tup2 : u64 (ptr->int (ptr-addr-of sym-s1-tup2))]
      [fn-s1-tup2 : (CFunc non-null (-> S1 S16 S16))
        (ptr-read
          (ptr-cast
            (ptr-addr-of a-s1-tup2)
            : (Ptr (CFunc non-null (-> S1 S16 S16)))))]
      [dirty-false : u64 (cast 0x123456789abcde00 : u64)]
      [dirty-true : u64 (cast 0x123456789abcde01 : u64)]
      (when (!= (fn-bool dirty-false) 0) (return 1))
      (when (!= (fn-bool dirty-true) 1) (return 2))
      (when
        (!= (fn-bool-stack 1 2 3 4 5 dirty-false dirty-true dirty-false) 25)
        (return 3))
      (when
        (!= (fn-bool-stack 1 2 3 4 5 dirty-true dirty-false dirty-true) 116)
        (return 4))
      (let
        [r-s1 : S1 (fn-s1 (S1 (cast 41 : u8)))]
        (when (!= (cast r-s1.a : i64) 42) (return 5)))
      (let
        [r-s2 : S2 (fn-s2 (S2 (cast 1000 : u16)))]
        (when (!= (cast r-s2.a : i64) 1002) (return 6)))
      (let
        [r-s3 : S3 (fn-s3 (S3 (cast 10 : u8) (cast 20 : u8) (cast 30 : u8)))]
        (when
          (or
            (!= (cast r-s3.a : i64) 11)
            (!= (cast r-s3.b : i64) 22)
            (!= (cast r-s3.c : i64) 33))
          (return 7)))
      (let
        [r-arr4 : Arr4
          (fn-arr4
            (Arr4
              (array (cast 1 : u8) (cast 2 : u8) (cast 3 : u8) (cast 4 : u8))))]
        (when
          (or
            (!= (cast (array-ref r-arr4.bytes 0) : i64) 2)
            (!= (cast (array-ref r-arr4.bytes 3) : i64) 8))
          (return 8)))
      (let
        [r-s7 : S7
          (fn-s7
            (S7
              (array
                (cast 1 : u8)
                (cast 2 : u8)
                (cast 3 : u8)
                (cast 4 : u8)
                (cast 5 : u8)
                (cast 6 : u8)
                (cast 7 : u8))))]
        (when
          (or
            (!= (cast (array-ref r-s7.bytes 0) : i64) 2)
            (!= (cast (array-ref r-s7.bytes 6) : i64) 14))
          (return 9)))
      (let
        [r-f1 : F1 (fn-f1 (F1 1.5))]
        (when (!= r-f1.a 3.5) (return 10)))
      (let
        [r-f2 : F2 (fn-f2 (F2 1.5 2.5))]
        (when (or (!= r-f2.a 2.5) (!= r-f2.b 2.5)) (return 11)))
      (let
        [r-vec-sum : i32 (fn-vec3-sum (Vec3 1 2 3))]
        (when (!= (cast r-vec-sum : i64) 6) (return 12)))
      (let
        [r-vec-mk : Vec3 (fn-vec3-make 10)]
        (when
          (or
            (!= (cast r-vec-mk.x : i64) 10)
            (!= (cast r-vec-mk.y : i64) 11)
            (!= (cast r-vec-mk.z : i64) 12))
          (return 13)))
      (let
        [r-mix : Mix (fn-mix (Mix 7 2.5))]
        (when (or (!= (cast r-mix.a : i64) 8) (!= r-mix.b 3.0)) (return 14)))
      (let
        [r-s16 : S16 (fn-s16 (S16 10 20))]
        (when (or (!= r-s16.a 20) (!= r-s16.b 11)) (return 15)))
      (let
        [r-d2 : D2 (fn-d2 (D2 1.5 2.5))]
        (when (or (!= r-d2.a 2.5) (!= r-d2.b 2.5)) (return 16)))
      (let
        [r-mix16 : Mix16 (fn-mix16 (Mix16 5 1.5))]
        (when (or (!= r-mix16.a 15) (!= r-mix16.b 2.75)) (return 17)))
      (let
        [r-nested : NestedPad
          (fn-nested
            (NestedPad
              (NestedInner (cast 1 : u8) 1.5)
              (NestedInner (cast 2 : u8) 2.5)))]
        (when
          (or
            (!= (cast r-nested.x.a : i64) 2)
            (!= r-nested.x.b 2.5)
            (!= (cast r-nested.y.a : i64) 4)
            (!= r-nested.y.b 4.5))
          (return 18)))
      (let
        [r-big-sum : i64 (fn-big24-sum 1 (Big24 2 3 4) 5)]
        (when (!= r-big-sum 54321) (return 19)))
      (let
        [r-big-mk : Big24 (fn-big24-make 50)]
        (when
          (or (!= r-big-mk.a 50) (!= r-big-mk.b 51) (!= r-big-mk.c 52))
          (return 20)))
      (let
        [out-t : BigNonC (BigNonC 0 0 0)]
        [ret-t : (MutPtr BigNonC)
          (fn-bool-bignonc (ptr-addr-of out-t) dirty-true)]
        (when
          (or
            (!= (ptr->int ret-t) (ptr->int (ptr-addr-of out-t)))
            (!= out-t.a 101)
            (!= out-t.b 202)
            (!= out-t.c 303))
          (return 21)))
      (let
        [out-f : BigNonC (BigNonC 0 0 0)]
        [ret-f : (MutPtr BigNonC)
          (fn-bool-bignonc (ptr-addr-of out-f) dirty-false)]
        (when
          (or
            (!= (ptr->int ret-f) (ptr->int (ptr-addr-of out-f)))
            (!= out-f.a 11)
            (!= out-f.b 22)
            (!= out-f.c 33))
          (return 22)))
      (let
        [rt-t : S16 (fn-bool-tup2 dirty-true)]
        [rt-f : S16 (fn-bool-tup2 dirty-false)]
        (when
          (or (!= rt-t.a 77) (!= rt-t.b 88) (!= rt-f.a 12) (!= rt-f.b 34))
          (return 23)))
      (when (!= (fn-bool-takes-tup2 dirty-true (S16 5 7)) 75) (return 24))
      (when (!= (fn-bool-takes-tup2 dirty-false (S16 5 7)) 2) (return 25))
      (when (!= (fn-bool-takes-arr2 dirty-true (S16 3 9)) 903) (return 26))
      (when (!= (fn-bool-takes-arr2 dirty-false (S16 3 9)) 6) (return 27))
      (when (!= (fn-bool-takes-arr3 dirty-true (Big24 4 5 6)) 654) (return 28))
      (when (!= (fn-bool-takes-arr3 dirty-false (Big24 4 5 6)) 2) (return 29))
      (let
        [rs : S16 (fn-s1-tup2 (S1 (cast 10 : u8)) (S16 30 40))]
        (when (or (!= rs.a 40) (!= rs.b 45)) (return 30)))
      42)))