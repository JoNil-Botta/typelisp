(import stdlib.format)

(defstruct Item
  (value i64))

(defstruct Outer
  (value Item))

(define hook-calls : i64
  0)
(define write-calls : i64
  0)

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Item
  [item : (& Item)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (+= hook-calls 1)
  (format.debug-child! sink context item.value)
  (format.formatter-result sink))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Outer
  [outer : (& Outer)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-list sink context)]
    (format.debug-list-entry! (&mut builder) outer.value)
    (format.debug-list-entry! (&mut builder) outer.value)
    (format.debug-list-finish builder)))

(define (fail-second [_context : i64] [_data : String]) : i64
  (+= write-calls 1)
  (if (= write-calls 2)
    77
    0))

(define (main) : i64
  (let
    [outer (Outer (Item 42))]
    [result
      (format.format-write-callback-dispatch
        "{:?}{:?}tail"
        (operands outer outer)
        0
        fail-second
        0)]
    (if (and
      (match result
        [(FormatErr status) (= status 77)]
        [_ false])
      (= hook-calls 1)
      (= write-calls 2))
      42
      1)))