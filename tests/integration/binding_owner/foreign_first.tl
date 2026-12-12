(import decoy)
(import foreign)

(define (main) : i64
  (if (= decoy.probe 9)
    (foreign.read)
    1))