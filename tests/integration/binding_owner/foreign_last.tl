(import foreign)
(import decoy)

(define (main) : i64
  (if (= decoy.probe 9)
    (foreign.read)
    1))