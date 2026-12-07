;; Regression tests for `compiler-owned-box-field-shared-view` (#8911):
;; borrowed payload array fields, Box values, temporary references,
;; single evaluation of the operand, and preservation of sibling owned fields.
(import compiler_owned_view as views)
(import stdlib.string)
(import stdlib.test)

(defstruct OwnedPayload
  (items (__tl_dyn-array i64))
  (label String)
  (count i64))

(defenum PayloadHolder
  (Wrap (Box OwnedPayload)))

(define (make-payload [len : i64] [label : String] [count : i64]) : OwnedPayload
  (let
    [items : (__tl_dyn-array i64) (__tl_make-array i64 len)]
    (when (> len 0) (set! (array-ref items 0) 42))
    (when (> len 1) (set! (array-ref items 1) 99))
    (OwnedPayload items label count)))

(define (borrow-payload-once
  [payload : (& payload OwnedPayload)]
  [calls : (&mut i64)]) : (& payload OwnedPayload)
  (set! (deref calls) (+ (deref calls) 1))
  payload)

(test
  borrowed-payload-array-field-view-8911
  (let
    [payload : OwnedPayload (make-payload 2 "kept" 7)]
    [borrowed (& payload)]
    [items : (__tl_dyn-array i64)
      (views.compiler-owned-box-field-shared-view borrowed items)]
    [label : String (views.compiler-owned-box-field-shared-view borrowed label)]
    [count : i64 (views.compiler-owned-box-field-shared-view borrowed count)]
    (test.assert-i64-eq (array-length items) 2 "array length")
    (test.assert-i64-eq (array-ref items 0) 42 "first element")
    (test.assert-i64-eq (array-ref items 1) 99 "second element")
    (test.assert-true (string.eq (& label) "kept") "string field view")
    (test.assert-i64-eq count 7 "scalar field view")
    (test.assert-true
      (string.eq (& payload.label) "kept")
      "sibling field intact")
    (test.assert-i64-eq (array-length payload.items) 2 "owner array intact")))

(test
  borrowed-temporary-and-enum-match-box-field-view-8911
  (let
    [payload : OwnedPayload (make-payload 3 "temp" 11)]
    [calls : i64 0]
    [items : (__tl_dyn-array i64)
      (views.compiler-owned-box-field-shared-view
        (borrow-payload-once (& payload) (&mut calls))
        items)]
    [holder : PayloadHolder (Wrap (box (make-payload 2 "boxed" 13)))]
    (test.assert-i64-eq calls 1 "borrowed operand evaluated once")
    (test.assert-i64-eq (array-length items) 3 "temporary ref array length")
    (match (& holder)
      [(Wrap inner)
        (let
          [matched-items : (__tl_dyn-array i64)
            (views.compiler-owned-box-field-shared-view inner items)]
          [matched-label : String
            (views.compiler-owned-box-field-shared-view inner label)]
          (test.assert-i64-eq
            (array-length matched-items)
            2
            "matched ref array")
          (test.assert-true
            (string.eq (& matched-label) "boxed")
            "matched ref label"))])))

(test
  box-value-field-view-8911
  (let
    [boxed : (Box OwnedPayload) (box (make-payload 2 "box-val" 19))]
    [items : (__tl_dyn-array i64)
      (views.compiler-owned-box-field-shared-view boxed items)]
    [count : i64 (views.compiler-owned-box-field-shared-view boxed count)]
    (test.assert-i64-eq (array-length items) 2 "box array length")
    (test.assert-i64-eq (array-ref items 1) 99 "box array element")
    (test.assert-i64-eq count 19 "box scalar field")
    (test.assert-true
      (string.eq (& (deref boxed).label) "box-val")
      "box sibling field intact")))