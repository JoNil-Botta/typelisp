;; Clean scalar fallback when a bitcast helper uses unsupported control-flow
;; (varying `if`) or unsupported ops (comparison returning `bool`), and when a
;; caller defines a local shadow of the intrinsic name.
(import stdlib.math)

;; lint-allow: function-name-case -- intrinsic provenance fixture
(define (__tl_float_to_bits [_value : f64]) : u64
  (cast 77 : u64))

(define (conditional-abs64 [x : f64]) : f64
  (if (!= (bit-and (math.f64-to-bits x) 0x8000000000000000) (cast 0 : u64))
    (math.f64-from-bits (bit-and (math.f64-to-bits x) 0x7fffffffffffffff))
    x))

(define (fallback-if-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (conditional-abs64 (array-ref xs i)))))

(define (fallback-bool-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-finite? (array-ref xs i)))))

(define (fallback-shadow-abs64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-abs (array-ref xs i)))))

(define (main) : i64
  (let
    [n : i64 13]
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [out64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [outb : (__tl_dyn-array bool) (__tl_make-array bool n)]
    [i : i64 0]
    (when (!= (__tl_float_to_bits 1.0) (cast 77 : u64)) (return 1))
    (while (< i n)
      (set!
        (array-ref xs64 i)
        (cond
          [(= i 0) -0.0]
          [(= i 1) (math.f64-negative-infinity)]
          [(= i 2) (math.f64-from-bits (cast 0xfff8000000000001 : u64))]
          [else (cast (- i 6) : f64)]))
      (set!
        (array-ref xs32 i)
        (cond
          [(= i 0) (ann -0.0 : f32)]
          [(= i 1) (math.f32-positive-infinity)]
          [(= i 2) (math.f32-quiet-nan)]
          [else (cast (- i 6) : f32)]))
      (+= i 1))
    (fallback-if-map (& xs64) (&mut out64) n)
    (set! i 0)
    (while (< i n)
      (when
        (!=
          (math.f64-to-bits (array-ref out64 i))
          (math.f64-to-bits (conditional-abs64 (array-ref xs64 i))))
        (return 2))
      (+= i 1))
    (fallback-bool-map (& xs32) (&mut outb) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (array-ref outb i) (math.f32-finite? (array-ref xs32 i)))
        (return 3))
      (+= i 1))
    (fallback-shadow-abs64-map (& xs64) (&mut out64) n)
    (set! i 0)
    (while (< i n)
      (when
        (!=
          (math.f64-to-bits (array-ref out64 i))
          (math.f64-to-bits (math.f64-abs (array-ref xs64 i))))
        (return 4))
      (+= i 1))
    42))