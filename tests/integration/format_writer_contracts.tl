(import stdlib.format)
(import stdlib.string)

(define write-calls : i64
  0)

(define (write-status [context : i64] [data : String]) : i64
  (+= write-calls 1)
  (cond [(string.eq data "ok") 0] [(string.eq data "fail") context] [else 7]))

(define (unused-writer [_context : i64] [_data : String]) : i64
  9)

(define (ok? [result : format.FormatResult]) : bool
  (match result
    [(FormatOk) true]
    [_ false]))

(define (min-error? [result : format.FormatResult]) : bool
  (match result
    [(FormatErr status) (= status -9223372036854775808)]
    [_ false]))

(define (status-helpers?) : bool
  (let
    [sink (format.formatter-writer 0 unused-writer)]
    [other (format.formatter-writer 0 unused-writer)]
    [initial-result (format.formatter-result (& sink))]
    [initial-ready (format.debug-formatter-ready? (& sink))]
    (format.debug-note-result! (&mut sink) format.FormatOk)
    (let
      [after-ok sink.status]
      (let
        [selected (format.formatter-borrow (&mut sink))]
        (format.debug-note-result!
          selected
          (format.FormatErr -9223372036854775808)))
      (let
        [first-error sink.status]
        (format.debug-note-result!
          (&mut sink)
          (format.FormatErr 9223372036854775807))
        (format.debug-note-result! (&mut sink) format.FormatOk)
        (and
          (ok? initial-result)
          (= initial-ready true)
          (= after-ok 0)
          (= first-error -9223372036854775808)
          (= sink.status first-error)
          (= other.status 0)
          (not (format.debug-formatter-ready? (& sink)))
          (min-error? (format.formatter-result (& sink))))))))

(define (resume-helpers?) : bool
  (let
    [sink (format.Formatter unused-writer 8 -9223372036854775808)]
    [other (format.formatter-writer 4 unused-writer)]
    [cleared
      (format.formatter-resume!
        (&mut sink)
        (format.formatter-writer 42 write-status))]
    [cleared-status sink.status]
    [cleared-context sink.context]
    [cleared-callback (sink.write-raw sink.context "fail")]
    [failed
      (format.formatter-resume!
        (&mut sink)
        (format.Formatter unused-writer -1 9223372036854775807))]
    (and
      (= cleared 0)
      (= cleared-status 0)
      (= cleared-context 42)
      (= cleared-callback 42)
      (= failed 9223372036854775807)
      (= sink.status 9223372036854775807)
      (= sink.context -1)
      (= (sink.write-raw sink.context "fail") 9)
      (= other.context 4)
      (= write-calls 1))))

(define (write-helpers?) : bool
  (let
    [raw (format.formatter-writer -9223372036854775808 write-status)]
    [text (format.formatter-writer 9223372036854775807 write-status)]
    (set! write-calls 0)
    (format.formatter-write-raw! (&mut raw) "")
    (let
      [calls-after-empty-raw write-calls]
      (format.formatter-write-string! (&mut text) "")
      (let
        [calls-after-empty-text write-calls]
        (format.formatter-write-raw! (&mut raw) "ok")
        (let
          [raw-ok (format.formatter-result (& raw))]
          [calls-after-raw-ok write-calls]
          (format.formatter-write-string! (&mut text) "ok")
          (let
            [text-ok (format.formatter-result (& text))]
            [calls-after-text-ok write-calls]
            (format.formatter-write-raw! (&mut raw) "fail")
            (format.formatter-write-string! (&mut text) "fail")
            (format.formatter-write-raw! (&mut raw) "later")
            (format.formatter-write-string! (&mut text) "later")
            (and
              (= calls-after-empty-raw 0)
              (= calls-after-empty-text 0)
              (ok? raw-ok)
              (= calls-after-raw-ok 1)
              (ok? text-ok)
              (= calls-after-text-ok 2)
              (= write-calls 4)
              (= raw.status -9223372036854775808)
              (= text.status 9223372036854775807))))))))

(define (main) : i64
  (if (and (status-helpers?) (resume-helpers?) (write-helpers?))
    42
    1))