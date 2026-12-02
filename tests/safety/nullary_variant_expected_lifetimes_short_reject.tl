;; #10275: twin of nullary_variant_expected_lifetimes. The annotation fixes the
;; enum's lifetime to `x`, so a later store of a shorter-lived reference fails.
(defenum Opt
  (:lifetimes a)
  (None)
  (Some (& a i64)))

(define (main) : i64
  (let
    [x : i64 42]
    [o : (Opt x) (None)]
    (let
      [y : i64 1]
      (set! o (Some (& y))))
    (match o
      [(None) 0]
      [(Some r) (deref r)])))