;; #10275: twin of nullary_variant_expected_lifetimes. An invariant lifetime
;; chosen by the annotation is exact: the value is not a (Cell y) for a
;; shorter-lived `y`, as it would be if the variant kept no lifetime.
(defenum Cell
  (:lifetimes a)
  (Empty)
  (Full (&mut a (& a i64))))

(define (main) : i64
  (let
    [x : i64 42]
    [c : (Cell x) Empty]
    (let
      [y : i64 1]
      [d : (Cell y) c]
      (match d
        [(Empty) 0]
        [(Full r) (deref (deref r))]))))