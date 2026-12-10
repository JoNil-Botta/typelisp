;; C254 / #11253: arena-store indirect-call bucketing separates callbacks by
;; return type, classifies hydrated Extern functions by signature instead of
;; routing them to an arity-less wild node, and preserves declaration
;; provenance when scanning (:opaque) struct fields.
(import stdlib.process)
(import stdlib.string)

(define leaked : String
  "")

(define (leak-i64) : i64
  (set! leaked (string.append "leak-" "i64"))
  1)

(define (leak-unit) : unit
  (set! leaked (string.append "leak-" "unit"))
  unit)

(define (ok-bool) : bool
  true)

(define (call-bool [cb : (-> bool)]) : bool
  (cb))

(define (ok-mut [out : (&mut out i64)]) : bool
  (set! (deref out) 42)
  true)

(define (call-mut [cb : (-> (&mut out i64) bool)] [out : (&mut out i64)]) : bool
  (cb out))

(defstruct Auth
  (verify (-> i64 i64 i64 i64 i64 i64)))

(defstruct Client
  (auth Auth (:opaque))
  (flag i64))

(define (ok-five [a : i64] [b : i64] [c : i64] [d : i64] [e : i64]) : i64
  (+ a (+ b (+ c (+ d e)))))

(define (check-client! [c : (&mut c Client)] [k : i64]) : i64
  (cond
    [(= k 1)
      (let
        [authenticate c.auth.verify]
        (authenticate 1 2 3 4 5))]
    [else 0]))

(define (main) : i64
  (let
    [_f1 : (-> i64) leak-i64]
    [_f2 : (-> unit) leak-unit]
    [_f3 : (-> (&mut env process.ProcessEnvVec) String String unit)
      process.env-vec-append!]
    [out : i64 0]
    [cl : Client (Client (Auth ok-five) 0)]
    (with-arena
      scratch
      (if (and (call-bool ok-bool) (call-mut ok-mut (&mut out)))
        (let
          [sum : i64 (check-client! (&mut cl) 1)]
          (if (= sum 15)
            out
            1))
        2))))