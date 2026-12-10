;; Scalar float mul-add lowering, CTFE folding, and non-contraction fixture (#7890).
(import stdlib.math)

(define (fma64 [a : f64] [b : f64] [c : f64]) : f64
  (math.f64-mul-add a b c))

(define (fma32 [a : f32] [b : f32] [c : f32]) : f32
  (math.f32-mul-add a b c))

(define (fma64-macro [a : f64] [b : f64] [c : f64]) : f64
  (math.mul-add a b c))

(define (fma32-macro [a : f32] [b : f32] [c : f32]) : f32
  (math.mul-add a b c))

(define (no-contract64 [a : f64] [b : f64] [c : f64]) : f64
  (+ (* a b) c))

(define (call64 [f : (-> f64 f64 f64 f64)] [a : f64] [b : f64] [c : f64]) : f64
  (f a b c))

(define (call32 [f : (-> f32 f32 f32 f32)] [a : f32] [b : f32] [c : f32]) : f32
  (f a b c))

(define (ctfe-vs-runtime-ok?) : bool
  (let
    [argc : i64 (program-argc)]
    [f64-fn : (-> f64 f64 f64 f64)
      (if (= argc -1)
        fma64-macro
        fma64)]
    [f64-macro-fn : (-> f64 f64 f64 f64)
      (if (= argc -1)
        fma64
        fma64-macro)]
    [f64-nocontract-fn : (-> f64 f64 f64 f64)
      (if (= argc -1)
        fma64
        no-contract64)]
    [f32-fn : (-> f32 f32 f32 f32)
      (if (= argc -1)
        fma32-macro
        fma32)]
    [f32-macro-fn : (-> f32 f32 f32 f32)
      (if (= argc -1)
        fma32
        fma32-macro)]
    ;; Exact double-rounding witnesses: CTFE must match unfolded runtime bits.
    [x64 : f64 1.0000000009313226]
    [ctfe64-cancel : f64
      (comptime (__tl_float_mul_add 1.0000000009313226 1.0000000009313226 -1.0))]
    [rt64-cancel : f64 (call64 f64-fn x64 x64 -1.0)]
    [ctfe64-dec : f64 (comptime (__tl_float_mul_add 0.1 10.0 -1.0))]
    [rt64-dec : f64 (call64 f64-fn 0.1 10.0 -1.0)]
    [ctfe64-neg0 : f64 (comptime (__tl_float_mul_add -0.0 5.0 -0.0))]
    [rt64-neg0 : f64 (call64 f64-fn -0.0 5.0 -0.0)]
    [ctfe64-pos0 : f64 (comptime (__tl_float_mul_add 3.0 5.0 -15.0))]
    [rt64-pos0 : f64 (call64 f64-fn 3.0 5.0 -15.0)]
    [x32 : f32 (cast 1.00006103515625 : f32)]
    [ctfe32-cancel : f32
      (comptime
        (__tl_float_mul_add
          (cast 1.00006103515625 : f32)
          (cast 1.00006103515625 : f32)
          (cast -1.0 : f32)))]
    [rt32-cancel : f32 (call32 f32-fn x32 x32 (cast -1.0 : f32))]
    [rt64-macro : f64 (call64 f64-macro-fn x64 x64 -1.0)]
    [rt32-macro : f32 (call32 f32-macro-fn x32 x32 (cast -1.0 : f32))]
    [uncontracted : f64 (call64 f64-nocontract-fn x64 x64 -1.0)]
    (and
      (= (math.f64-to-bits ctfe64-cancel) 0x3e20000000200000)
      (= (math.f64-to-bits ctfe64-cancel) (math.f64-to-bits rt64-cancel))
      (= (math.f64-to-bits rt64-macro) (math.f64-to-bits rt64-cancel))
      (= (math.f64-to-bits ctfe64-dec) 0x3c90000000000000)
      (= (math.f64-to-bits ctfe64-dec) (math.f64-to-bits rt64-dec))
      (= (math.f64-to-bits ctfe64-neg0) 0x8000000000000000)
      (= (math.f64-to-bits ctfe64-neg0) (math.f64-to-bits rt64-neg0))
      (= (math.f64-to-bits ctfe64-pos0) 0)
      (= (math.f64-to-bits ctfe64-pos0) (math.f64-to-bits rt64-pos0))
      (= (math.f32-to-bits ctfe32-cancel) (cast 0x39000100 : u32))
      (= (math.f32-to-bits ctfe32-cancel) (math.f32-to-bits rt32-cancel))
      (= (math.f32-to-bits rt32-macro) (math.f32-to-bits rt32-cancel))
      (= (math.f64-to-bits uncontracted) 0x3e20000000000000))))

(define (main) : i64
  (if (ctfe-vs-runtime-ok?)
    42
    1))