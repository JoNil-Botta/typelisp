;; main.tl - Regression for #11300: lambda capture snapshots of cross-module
;; structs and enums must resolve field/payload types and layouts in the
;; aggregate's defining module, not the capturing module.
(import pm)
(import pm.Plan as PlanAlias)

;; Deliberately shadow pm.Span with an 8-byte local struct so any accidental
;; resolution in main's module context produces the wrong stride and fails.
(defstruct Span
  (x i64))

(define (call1 [f : (-> i64 i64)] [i : i64]) : i64
  (f i))

(define (call0 [f : (-> i64)]) : i64
  (f))

(define (test-repro-and-isolation) : bool
  (let
    [p (pm.Plan (make-array pm.Span 4))]
    (set! (array-ref p.sections 1).rva 10)
    (set! (array-ref p.sections 2).rva 20)
    (set! (array-ref p.sections 3).rva 30)
    (let
      [f
        (lambda ([i : i64]) : i64
          (array-ref p.sections i).rva)]
      ;; Mutate outer p after capture to verify snapshot isolation.
      (set! (array-ref p.sections 1).rva 99)
      (set! (array-ref p.sections 2).rva 99)
      (set! (array-ref p.sections 3).rva 99)
      (= (+ (* 10000 (call1 f 1)) (* 100 (call1 f 2)) (call1 f 3)) 102030))))

(define (test-borrowed-capture) : bool
  (let
    [p (pm.Plan (make-array pm.Span 4))]
    (set! (array-ref p.sections 1).rva 12)
    (set! (array-ref p.sections 2).rva 24)
    (set! (array-ref p.sections 3).rva 36)
    (let
      [r (& p)]
      [f
        (lambda ([i : i64]) : i64
          (array-ref r.sections i).rva)]
      (= (+ (* 10000 (f 1)) (* 100 (f 2)) (f 3)) 122436))))

(define (test-nested-struct-and-transitive-module) : bool
  (let
    [o (pm.make-outer)]
    [f
      (lambda ([i : i64]) : i64
        (+
          o.nested.head.rva
          (array-ref o.nested.plan.sections i).rva
          (array-ref o.nested.entries 2).c
          o.nested.tail
          (tuple-ref o.pair 0).rva
          (tuple-ref o.pair 1).c))]
    (and
      (= (call1 f 3) (+ 55 44 303 77 66 403))
      (= (call1 f 1) (+ 55 22 303 77 66 403)))))

(define (test-cross-module-enum-capture) : bool
  (let
    [cm (pm.make-choice-many)]
    [cd (pm.make-choice-deep)]
    [fm
      (lambda ([i : i64]) : i64
        (pm.choice-read cm i))]
    [fd
      (lambda ([i : i64]) : i64
        (pm.choice-read cd i))]
    (and
      (= (call1 fm 1) 120)
      (= (call1 fm 2) 240)
      (= (call1 fm 3) 360)
      (= (call1 fd 0) 24)
      (= (call1 fd 1) 44))))

(define (test-enum-in-array-inside-struct-capture) : bool
  (let
    [eb (pm.make-enum-box)]
    [f
      (lambda ([i : i64]) : i64
        (+
          eb.tag
          (pm.choice-read (array-ref eb.items 0) i)
          (pm.choice-read (array-ref eb.items 1) 1)))]
    (and (= (call1 f 2) (+ 99 240 44)) (= (call1 f 3) (+ 99 360 44)))))

(define (test-alias-and-nested-lambda-capture) : bool
  (let
    [p : PlanAlias (pm.Plan (make-array pm.Span 4))]
    [local : Span (Span 7)]
    (set! (array-ref p.sections 2).rva 25)
    (set! (array-ref p.sections 3).rva 35)
    (let
      [outer
        (lambda () : i64
          (let
            [inner
              (lambda ([i : i64]) : i64
                (+ local.x (array-ref p.sections i).rva))]
            (+ (call1 inner 2) (call1 inner 3))))]
      (= (call0 outer) (+ 7 25 7 35)))))

(define (main) : i64
  (cond
    [(not (test-repro-and-isolation)) 1]
    [(not (test-borrowed-capture)) 2]
    [(not (test-nested-struct-and-transitive-module)) 3]
    [(not (test-cross-module-enum-capture)) 4]
    [(not (test-enum-in-array-inside-struct-capture)) 5]
    [(not (test-alias-and-nested-lambda-capture)) 6]
    [else 42]))