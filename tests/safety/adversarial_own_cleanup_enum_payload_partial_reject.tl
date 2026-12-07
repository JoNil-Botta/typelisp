;; Cleaning one payload of a cleanup enum leaves an undischarged obligation.
(define (close-fd [fd : i64]) : unit
  unit)

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(defenum Pair
  (:cleanup close-pair)
  (Two Handle (:owned) Handle (:owned)))

(define (main) : i64
  (let
    [p : Pair (Two (Handle 1) (Handle 2))]
    (match p
      [(Two a _) (close-handle a)])
    0))