;; Physical debug sections occupy a separate range from allocated graph classes.
(import stdlib.string)

(define first : i64
  64)
(define count : i64
  6)
(define abbrev : i64
  0)
(define line : i64
  1)
(define info : i64
  2)
(define ranges : i64
  3)
(define rnglists : i64
  4)
(define loclists : i64
  5)

(define (name [i : i64]) : String
  (cond
    [(= i abbrev) ".debug_abbrev"]
    [(= i line) ".debug_line"]
    [(= i info) ".debug_info"]
    [(= i ranges) ".debug_ranges"]
    [(= i rnglists) ".debug_rnglists"]
    [else ".debug_loclists"]))

(define (storage [s : (& str)]) : i64
  (let
    [i : i64 0]
    (while (< i count)
      (let
        [key (name i)]
        (when (string.eq s (& key)) (return (+ first i))))
      (+= i 1))
    -1))