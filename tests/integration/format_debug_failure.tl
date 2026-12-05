(import stdlib.format)
(import stdlib.string)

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

(define selections : i64
  0)
(define child-evaluations : i64
  0)

(define (select-formatter [sinks : (&mut sinks (Array format.Formatter 2))]) : (&mut
    sinks
    format.Formatter)
  (let
    [index (% selections 2)]
    (+= selections 1)
    (&mut (array-ref sinks index))))

(define (select-child) : i64
  (+= child-evaluations 1)
  42)

(define (write-selected [expected : i64] [data : String]) : i64
  (+= write-calls 1)
  (if (if (= expected 1)
    (string.eq data "...")
    (string.eq data "42"))
    (if (= expected 2)
      0
      77)
    88))

(define (single-selection? [depth : i64] [expected : i64]) : bool
  (let
    [sinks
      (array
        (format.formatter-writer expected write-selected)
        (format.formatter-writer 0 format.formatter-unreachable-write-raw))]
    [context
      (format.DebugContext
        (format.DebugOptions
          (format.FormatOptions ' ' 0 0 false false 0 false 0)
          format.DebugDecimal)
        depth
        0
        false)]
    (set! selections 0)
    (set! child-evaluations 0)
    (set! write-calls 0)
    (format.debug-child! (select-formatter (&mut sinks)) context (select-child))
    (and
      (= selections 1)
      (=
        child-evaluations
        (if (= depth 0)
          0
          1))
      (= write-calls 1)
      (=
        (array-ref sinks 0).status
        (if (= expected 2)
          0
          77))
      (= (array-ref sinks 1).status 0))))

(define (fail-at [position : i64] [_data : String]) : i64
  (+= write-calls 1)
  (if (= position write-calls)
    77
    0))

(define (render-at [outer : Outer] [position : i64]) : format.FormatResult
  (set! write-calls 0)
  (format.format-write-callback-dispatch
    "{:?}{:?}tail"
    (operands outer outer)
    position
    fail-at
    0))

(define (each-append? [outer : Outer]) : bool
  (match (render-at outer 0)
    [(FormatErr _) (return false)]
    [(FormatOk) unit])
  (let
    [count write-calls]
    [i : i64 1]
    (when (< count 3) (return false))
    (while (<= i count)
      (match (render-at outer i)
        [(FormatOk) (return false)]
        [(FormatErr status)
          (unless (and (= status 77) (= write-calls i)) (return false))])
      (+= i 1))
    true))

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
      (= write-calls 2)
      (single-selection? 3 2)
      (single-selection? 3 0)
      (single-selection? 0 1)
      (each-append? outer))
      42
      1)))