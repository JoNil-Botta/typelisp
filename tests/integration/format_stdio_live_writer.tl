(import stdlib.format)
(import stdlib.io)
(import stdlib.string)

(defstruct WriterChange
  (context i64))

(define (replacement [context : i64] [piece : String]) : i64
  (cond
    [(= context 7)
      (io.print "[{}]" piece)
      0]
    [(and (= context 77) (string.eq piece "end "))
      (io.eprint "first")
      77]
    [else
      (io.eprint "unexpected")
      88]))

(define (context-status [context : i64] [_piece : String]) : i64
  context)

(define (format-write
  [value : (& WriterChange)]
  [formatter : (&mut format.Formatter)]) : unit
  (if (= value.context 0)
    (set! formatter.write-raw context-status)
    (begin
      (set! formatter.context value.context)
      (unless (= value.context 2) (set! formatter.write-raw replacement)))))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-WriterChange
  [value : (& WriterChange)]
  [formatter : (&mut format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  (format-write value formatter)
  (format.formatter-result formatter))

(define (check-first-error) : bool
  (match (format.format-write-callback-dispatch
    "prefix {}end {}"
    (operands (WriterChange 77) 23)
    0
    io.format-stdout-write-raw
    1
    (lambda ([sink : (&mut format.Formatter)] [piece : (& str)]) : unit
      (io.format-stdio-write-piece! 1 sink piece)))
    [(format.FormatErr status) (= status 77)]
    [_ false]))

(define (main) : i64
  (if (> (io.arg-count) 1)
    (begin
      (io.println "prefix {}end {}" (WriterChange 77) 23)
      1)
    (let
      ;; lint-allow: unused-variable -- used by the format capture.
      [context-only (WriterChange 2)]
      ;; lint-allow: unused-variable -- used by the format capture.
      [replace (WriterChange 7)]
      ;; lint-allow: unused-variable -- used by the format capture.
      [nested (format.args "{replace}")]
      (io.println "out-{}tail" (WriterChange 0))
      (io.eprintln "err-{}tail" (WriterChange 0))
      (io.println "out{context-only}put")
      (io.println "before{nested}after")
      (io.println "debug{replace:x?}after")
      (if (check-first-error)
        0
        2))))