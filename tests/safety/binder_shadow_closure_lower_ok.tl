;; #8890: lowering a function whose shadowed local binders carry distinct
;; lifetimes into a closure parameter type must match typecheck's shadowing.
(defstruct BoxedVal
  (value i64))

(define (read-boxed [b : (& caller BoxedVal)]) : i64
  b.value)

(define (make-boxed) : BoxedVal
  (BoxedVal 24))

(define (make-tag) : String
  "123456789")

(define (main) : i64
  (let
    [slot (make-boxed)]
    (let
      [first (& slot)]
      (let
        [slot (make-tag)]
        (let
          [second (& slot)]
          (let
            [pair
              (tuple
                (lambda ([args : (Tuple (& slot BoxedVal) (& slot str))]) : i64
                  (+
                    (read-boxed (tuple-ref args 0))
                    (string-length (tuple-ref args 1))))
                (tuple first second))]
            (+ ((tuple-ref pair 0) (tuple-ref pair 1)) 9)))))))