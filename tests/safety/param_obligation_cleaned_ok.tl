;; Passing an owner by value transfers its obligation to the parameter; a
;; callee that cleans it discharges it, and the cleanup runs exactly once.
(define cleaned : i64
  0)

(define (record [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Token
  (:cleanup cleanup-token)
  (n i64 (:cleanup record)))

(define (sink [t : Token]) : i64
  (cleanup-token t)
  1)

(define (pass [t : Token]) : Token
  t)

(define (main) : i64
  (let
    [held : Token (Token 40)]
    [moved : Token held]
    (+ (sink (pass moved)) cleaned)))