(import helper_math)

;; Helpers a foreach inlines. Each names something of its own module, which the
;; calling module also declares.
(define bias : i64
  41)

(define (lane [x : i64]) : i64
  (+ x 41))

(define (chained [x : i64]) : i64
  (lane x))

(define (reads-global [x : i64]) : i64
  (+ x bias))

;; Too large to inline, so its call stays a call.
(define (large [x : i64]) : i64
  (+ (- (+ (- (+ (- (+ x 1) 1) 2) 2) 3) 3) 41))

(define (keeps-call [x : i64]) : i64
  (large x))

(define (qualified [x : i64]) : i64
  (helper_math.offset x))