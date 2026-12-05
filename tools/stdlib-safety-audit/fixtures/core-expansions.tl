(import stdlib.iterator)
(import stdlib.runtime)

;; The drift control substitutes a null-address conversion at this template site.
(defmacro (initial-total) : i64
  `0)

(defstruct Sample
  (number i64))

(define (main) : i64
  (let
    [cell : (Box i64) (box 3)]
    [record : Sample (Sample 1)]
    [total : i64 (initial-total)]
    (__tl-project-set-field record number 2)
    (__tl-project-set-field-name record "number" (__tl-box-place cell))
    (for [i (iterator.range 0 2)]
      (+= total i))
    (when
      (any? [i (iterator.range 2 4)]
        (= i 3))
      (+= total (__tl-project-field record number)))
    (unless
      (all? [i (iterator.range 0 2)]
        (= i 0))
      (-= total (__tl-project-field-name record "number")))
    (cond
      [(and
          (= total 1)
          (or false (= (__tl-clone-out total) (runtime.string-length "x"))))
        42]
      [else 1])))