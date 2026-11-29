(import macro_reflect_text_defs as refl)
(import stdlib.string)

(define count : i64
  5)

(define (main) : i64
  (if (and
    (string.eq (refl.count-text) "count")
    (string.eq (refl.unbound-text) "unbound")
    (let
      [count : i64 7]
      [reflected-value : i64 31]
      (and
        (string.eq (refl.count-text) "count")
        (string.eq (refl.name-text reflected-value) "reflected-value")
        (= (refl.name-reference reflected-value) reflected-value)
        (= (refl.definition-reference) 11)
        (= (refl.caller-reference) reflected-value)
        (= count 7))))
    42
    1))