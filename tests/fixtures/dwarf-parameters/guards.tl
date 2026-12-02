(define (constant [_unused : i64]) : i64
  0)

(define (probe
  [data : (Tuple u8)]
  [mutable : i64]
  [keep : u64]
  [copied : i64]
  [out : (&mut i64)]) : i64
  (set! (deref out) copied)
  (set! mutable (+ mutable 1))
  (+ (cast (tuple-ref data 0) : i64) mutable (cast keep : i64)))

(define (main) : i64
  (let
    [base : i64 2]
    [f : (-> i64 i64)
      (lambda ([delta : i64]) : i64
        (+ base delta))]
    [g
      : (-> i64 i64)
      ;; lint-allow: local-name-case -- source spelling matches the injected parameter.
      (lambda ([__tl_env : i64]) : i64
        (+ __tl_env 1))]
    [out : i64 0]
    [unused (constant 712345)]
    [captured (f 10)]
    [user (g 44)]
    [checked
      (probe (tuple (cast 17 : u8)) captured (cast 33 : u64) 71 (&mut out))]
    (+ unused (- (+ checked user out) 179))))