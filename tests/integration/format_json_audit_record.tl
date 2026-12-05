(import stdlib.json)
(import stdlib.serialize)

(defstruct AuditJsonRecord
  (number i64)
  (flags (Tuple bool bool))
  (samples (Array i64 2)))

(import (serialize.serialize json AuditJsonRecord) as audit_json_record)
(import stdlib.string)

(define (main) : i64
  (let
    [record (AuditJsonRecord -7 (tuple true false) (array 11 19))]
    [encoded (audit_json_record.to-json record)]
    [text (json.stringify encoded)]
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