;; Positive control: a top-level function declaration lowers to a static code
;; address with no closure environment, so storing one through a mutable
;; parameter or into a global under with-arena/with-scratch is sound.
(defstruct Hook
  (cb (-> i64 i64)))

(define (add-one [x : i64]) : i64
  (+ x 1))

(define (add-two [x : i64]) : i64
  (+ x 2))

(define global-cb : (-> i64 i64)
  add-one)

(define (install-hook [h : (&mut Hook)]) : unit
  (set! h.cb add-two)
  (set! global-cb add-two))

(define (main) : i64
  (let
    [h : Hook (Hook add-one)]
    (with-scratch (install-hook (&mut h)))
    (+ (h.cb 19) (global-cb 19))))