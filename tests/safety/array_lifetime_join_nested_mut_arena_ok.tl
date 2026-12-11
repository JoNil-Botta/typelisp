;; Joins that keep every `&mut` arena region: two arena `&mut`s nested in
;; tuples join, and a holder of shared views joins a caller view with an arena
;; view, since only a `&mut` region is invariant (#9089).
(defstruct View
  (:lifetimes r)
  (value (& r i64)))

(define (main) : i64
  (let
    [caller : i64 30]
    (with-arena
      r
      (let
        [a : (__tl_dyn-array i64) (__tl_make-array 1 2)]
        [b : (__tl_dyn-array i64) (__tl_make-array 3 4)]
        [c : (__tl_dyn-array i64) (__tl_make-array 5)]
        [d : (__tl_dyn-array i64) (__tl_make-array 6)]
        [local : i64 5]
        [views (array (View (& caller)) (View (& local)))]
        [sum : i64
          (+
            (deref (array-ref views 0).value)
            (deref (array-ref views 1).value))]
        (let
          [targets (array (tuple (&mut a)) (tuple (&mut b)))]
          (__tl_array-push! (deref (tuple-ref (array-ref targets 1) 0)) 7))
        (let
          [picked
            (if (= local 5)
              (tuple (&mut c))
              (tuple (&mut d)))]
          (__tl_array-push! (deref (tuple-ref picked 0)) 2))
        (+ sum (array-ref b 2) (array-length c) (array-length a))))))