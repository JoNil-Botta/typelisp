;; main -> mutual_a <-> mutual_b, each generating a declaration the other
;; uses in a type-directed operand: both directions of the cycle (#11320).
(import mutual_a)
(import mutual_b)

(define (main) : i64
  (+ (mutual_a.use-b 'x') (mutual_b.use-a 'q')))