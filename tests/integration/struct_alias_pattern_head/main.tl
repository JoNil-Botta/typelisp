;; main.tl - Regression for #10636: struct patterns through a selected type
;; alias resolve the alias before comparing with the scrutinee's struct.
(import sdefs.Pt as P)
(import sdefs.Seg as S)

;; A local struct spelled like the imported one must stay distinct.
(defstruct Pt
  (x i64))

(define (sum [p : P]) : i64
  (match p
    [(P x y) (+ x y)]))

(define (span [s : S]) : i64
  (match s
    [(S (P ax ay) (P bx by)) (- (+ bx by) (+ ax ay))]))

(define (local-x [p : Pt]) : i64
  (match p
    [(Pt x) x]))

(define (main) : i64
  (+ (sum (P 3 4)) (span (S (P 1 2) (P 10 20))) (local-x (Pt 8))))