;; A parameter or local that shadows a sqrt helper's name is an ordinary call
;; inside `foreach`, never a packed sqrt (#7009). The indirect argument is
;; uniform. At xs[0] = 0, inc1 adds 1 to each lane, while sqrt adds 0.
;; `main` returns the bit mask of the maps that differ.
;; import-shadow-map shadows stdlib `f32-sqrt` with a let-local of that name.
(import stdlib.math)

(define kk : f32
  16.0)

;; A helper whose body is a sqrt intrinsic of a variable, but not its parameter.
(define (pseudo [_x : f32]) : f32
  (math.f32-sqrt kk))

;; A real sqrt helper, shadowed below by a parameter and by a local.
(define (my-sqrt [x : f32]) : f32
  (math.f32-sqrt x))

(define (inc1 [x : f32]) : f32
  (+ x 1.0))

(define (pseudo-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (pseudo (array-ref xs i)))))

(define (param-shadow-map
  [my-sqrt : (-> f32 f32)]
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (+ (array-ref xs i) (my-sqrt (array-ref xs 0))))))

(define (local-shadow-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [my-sqrt : (-> f32 f32) inc1]
    (foreach
      ([i : i64 0 n])
      (set! (array-ref out i) (+ (array-ref xs i) (my-sqrt (array-ref xs 0)))))))

(define (import-shadow-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [f32-sqrt : (-> f32 f32) inc1]
    (foreach
      ([i : i64 0 n])
      (set! (array-ref out i) (+ (array-ref xs i) (f32-sqrt (array-ref xs 0)))))))

(define (main) : i64
  (let
    [n : i64 19]
    [xs : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [out : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [i : i64 0]
    [bad : i64 0]
    (while (< i n)
      (set! (array-ref xs i) (cast (* i i) : f32))
      (+= i 1))
    (pseudo-map (& xs) (&mut out) n)
    (set! i 0)
    (while (< i n)
      (when (!= (array-ref out i) (ann 4.0 : f32)) (set! bad (bit-or bad 1)))
      (+= i 1))
    (param-shadow-map inc1 (& xs) (&mut out) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (array-ref out i) (+ (array-ref xs i) 1.0))
        (set! bad (bit-or bad 2)))
      (+= i 1))
    (local-shadow-map (& xs) (&mut out) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (array-ref out i) (+ (array-ref xs i) 1.0))
        (set! bad (bit-or bad 4)))
      (+= i 1))
    (import-shadow-map (& xs) (&mut out) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (array-ref out i) (+ (array-ref xs i) 1.0))
        (set! bad (bit-or bad 8)))
      (+= i 1))
    bad))