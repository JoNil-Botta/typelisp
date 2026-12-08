;; #8586: this module's own bare `ResB` and `Pt` name its own types, even
;; though the importing entry module declares types spelled the same.
(defenum ResB
  (Err i64)
  (Ok i64))

(defstruct Pt
  (x i64))

(define (mk [x : i64]) : ResB
  (ResB.Ok x))

(define (pt [x : i64]) : Pt
  (Pt x))

(define (pt-x [p : Pt]) : i64
  p.x)