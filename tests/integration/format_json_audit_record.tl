(import stdlib.json)
(import stdlib.serialize)

(defstruct AuditJsonRecord
  (number i64)
  (flags (Tuple bool bool))
  (samples (Array i64 2)))

(import (serialize.serialize json AuditJsonRecord) as audit_json_record)
(import stdlib.string)

(define (rejects-prefixes? [text : (& str)]) : bool
  (let
    [end : i64 0]
    (while (< end (string-length text))
      (let
        [prefix (string.substring text 0 end)]
        (match (json.parse (& prefix))
          [(OkJson _) (return false)]
          [(ErrJson _) unit]))
      (+= end 1))
    true))

(define (record-error? [text : String]) : bool
  (match (json.parse (& text))
    [(OkJson value)
      (match (audit_json_record.from-json value)
        [(Ok _) false]
        [(Err message) (> (string-length message) 0)])]
    [(ErrJson _) false]))

(define (nested-roundtrip?) : bool
  (let
    [text : String "null"]
    [depth : i64 0]
    (while (< depth 12)
      (set! text (string.concat3 "[" text "]"))
      (+= depth 1))
    (match (json.parse (& text))
      [(OkJson doc) (string.eq text (json.stringify doc))]
      [(ErrJson _) false])))

(define (significant-limit?) : bool
  (let
    [text : String "1."]
    [digits : i64 1]
    (while (< digits 300)
      (set! text (string.append (& text) "0"))
      (+= digits 1))
    (match (json.number->f64 (& text))
      [(OkJsonNumberF64 x) (unless (= x (cast 1 : f64)) (return false))]
      [(ErrJsonNumberF64 _) (return false)])
    (set! text (string.append (& text) "0"))
    (match (json.number->f64 (& text))
      [(OkJsonNumberF64 _) false]
      [(ErrJsonNumberF64 message)
        (string.eq message "json: number has too many significant digits")])))

(define (main) : i64
  (let
    [record (AuditJsonRecord -7 (tuple true false) (array 11 19))]
    [encoded (audit_json_record.to-json record)]
    [text (json.stringify encoded)]
    [fallback (AuditJsonRecord 42 (tuple false true) (array 7 8))]
    [chosen (audit_json_record.value-or (audit_json_record.Ok record) fallback)]
    [recovered
      (audit_json_record.value-or (audit_json_record.Err "missing") fallback)]
    (unless (audit_json_record.is-ok? (audit_json_record.Ok record)) (return 2))
    (when
      (audit_json_record.is-ok? (audit_json_record.Err "missing"))
      (return 3))
    (unless (= (array-ref chosen.samples 1) 19) (return 4))
    (unless (= (array-ref recovered.samples 1) 8) (return 5))
    (unless
      (string.eq
        (audit_json_record.error-or (audit_json_record.Ok record) "backup")
        "backup")
      (return 6))
    (unless
      (string.eq
        (audit_json_record.error-or (audit_json_record.Err "missing") "backup")
        "missing")
      (return 7))
    (unless (nested-roundtrip?) (return 12))
    (unless (significant-limit?) (return 13))
    (unless (rejects-prefixes? (& text)) (return 8))
    (unless (record-error? "{\"number\":1,\"flags\":[true,false]}") (return 9))
    (unless
      (record-error? "{\"number\":1,\"flags\":[true,false],\"samples\":[1]}")
      (return 10))
    (unless
      (record-error?
        "{\"number\":1,\"flags\":[true,false],\"samples\":[1,true]}")
      (return 11))
    (if (and
      (stdlib.string.eq
        text
        "{\"number\":-7,\"flags\":[true,false],\"samples\":[11,19]}")
      (match (json.parse (& text))
        [(OkJson doc)
          (match (audit_json_record.from-json doc)
            [(Ok value)
              (and
                (= value.number -7)
                (tuple-ref value.flags 0)
                (not (tuple-ref value.flags 1))
                (= (array-ref value.samples 0) 11)
                (= (array-ref value.samples 1) 19))]
            [(Err _) false])]
        [(ErrJson _) false]))
      42
      1)))