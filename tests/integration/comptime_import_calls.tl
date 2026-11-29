(import comptime_import_picks)
(import comptime_import_picks as p)
(import comptime_import_picks as shadow)

(defstruct CallerRecord
  (value i64)
  (second i64)
  (third i64))

(defstruct Dispatch
  (pick (-> i64)))

(define (field-pick) : i64
  2)

(define shadow : Dispatch
  (Dispatch field-pick))

(define (pick [comptime T : type] [value : T]) : T
  (+ value 1))

(define (p [comptime n : i64]) : i64
  n)

(define (lexical-shadow [p : Dispatch]) : i64
  (p.pick))

(define (main) : i64
  (let
    [imported : p.Picked (p.pick (type p.Picked) (p.Picked 42))]
    [local : CallerRecord (p.pick (type CallerRecord) (CallerRecord 40 1 1))]
    [qualified-error : i64
      (if (= (comptime_import_picks.pick (type i64) 42) 42)
        0
        1)]
    [aliased-error : i64
      (if (= (p.pick (type i64) 42) 42)
        0
        1)]
    [comptime-value-error : i64
      (if (= (p.addn 2 40) 42)
        0
        1)]
    [runtime-call-error : i64
      (if (= (p.plain 42) 42)
        0
        1)]
    [local-call-error : i64
      (if (= (+ (pick (type i64) 40) (p 1)) 42)
        0
        1)]
    [global-shadow-error : i64
      (if (= (shadow.pick) 2)
        0
        1)]
    [lexical-shadow-error : i64
      (if (= (lexical-shadow shadow) 2)
        0
        1)]
    [imported-type-error : i64
      (if (= imported.value 42)
        0
        1)]
    [local-type-error : i64
      (if (= (+ local.value (+ local.second local.third)) 42)
        0
        1)]
    [errors : i64
      (+
        (+ qualified-error aliased-error)
        (+
          (+ comptime-value-error runtime-call-error)
          (+
            (+ local-call-error global-shadow-error)
            (+ lexical-shadow-error (+ imported-type-error local-type-error)))))]
    (if (= errors 0)
      42
      errors)))