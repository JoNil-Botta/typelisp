;; Global CSE replaces a repeated address computation with a copy of the first
;; one (#10189). The copy is an address: typing it with the Gep's f32 element
;; type moved the 64-bit Slice data pointer through a 32-bit float move and
;; truncated it. `run-pass` is inlined into `main`, so both `slice-view` calls
;; scale the same data pointer, and `stage` stays a call, so the second view's
;; pointer reaches it through that copy. Inputs come from the argument count so
;; no path folds away.
(import stdlib.io)

(define (stage
  [src : (& src (Slice f32))]
  [dst : (&mut dst (Slice f32))]
  [bias : f32]) : unit
  (let
    [len : i64 (- (length src) 2)]
    [v0 : (& src (Slice f32)) (slice-view src 0 len)]
    [v1 : (& src (Slice f32)) (slice-view src 1 len)]
    [v2 : (& src (Slice f32)) (slice-view src 2 len)]
    [vd : (&mut dst (Slice f32)) (slice-mut-view dst 0 len)]
    (foreach
      ([x : i64 0 len])
      (set!
        (array-ref vd x)
        (+ (+ (array-ref v0 x) (array-ref v1 x)) (+ (array-ref v2 x) bias))))))

(define (run-pass
  [in-buf : (&mut in-buf (Slice f32))]
  [scratch : (&mut scratch (Slice f32))]
  [out : (&mut out (Slice f32))]
  [len : i64]
  [pass-idx : i64]) : unit
  (let
    [first : (& in-buf (Slice f32)) (slice-view in-buf 1 len)]
    [again : (& in-buf (Slice f32)) (slice-view in-buf 1 len)]
    (stage first scratch (ann 1.0 : f32))
    (stage again out (cast pass-idx : f32))))

(define (main) : i64
  (let
    [a : (Array f32 16) (make-array f32 16)]
    [b : (Array f32 16) (make-array f32 16)]
    [c : (Array f32 16) (make-array f32 16)]
    [n : i64 (io.arg-count)]
    [i : i64 0]
    (while (< i 16)
      (set! (array-ref a i) (cast i : f32))
      (set! i (+ i 1)))
    (run-pass (&mut a) (&mut b) (&mut c) (+ 13 n) (+ 2 n))
    (let
      [sum : f32 (ann 0.0 : f32)]
      [j : i64 0]
      (while (< j 16)
        (set! sum (+ (+ sum (array-ref c j)) (array-ref b j)))
        (set! j (+ j 1)))
      (if (= (cast sum : i64) 588)
        42
        1))))