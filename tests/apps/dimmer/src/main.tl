;; dimmer turns a string of lighting cue digits into 8-bit PWM duty cycles.
(import levels.src.lib as levels)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64) as duties)
(cfg test (import stdlib.test))

;: The largest PWM duty value representable by an unsigned byte.
;:
;: ```typelisp
;: (import levels.src.lib as levels)
;:
;: (define (main) : i64
;:   (if (= (levels.duty 9 255) 255) 0 1))
;: ```
(define maximum-duty : u8
  (cast (comptime (- (shl 1 (* 8 (size-of (type u8)))) 1)) : u8))

(defenum CueResult
  (Valid duties.Vec)
  (Invalid i64))

;: Convert each digit in order or return the byte offset of the first invalid digit.
(define (decode-cues [text : (& str)]) : CueResult
  (let
    [values : duties.Vec (duties.new)]
    (for [index (iterator.range 0 (string.string-length text))]
      (let
        [digit : char (string.string-ref text index)]
        (unless (and (>= digit '0') (<= digit '9')) (return (Invalid index)))
        (duties.push!
          values
          (levels.duty
            (cast (- (cast digit : i64) (cast '0' : i64)) : u8)
            maximum-duty))))
    (Valid values)))

(define (main) : i64
  (unless (= (io.arg-count) 2) (io.eprintln "usage: dimmer CUES") (return 2))
  (match (decode-cues (& (io.arg 1)))
    [(Valid values)
      (io.println "cues: {}" (duties.len (& values)))
      (for [duty (& values)]
        (io.println "{}" duty))
      0]
    [(Invalid offset)
      (io.eprintln "dimmer: expected a cue digit at byte {}" (+ offset 1))
      1]))

(test
  decode-boundaries
  (match (decode-cues "09")
    [(Valid values)
      (test.assert-i64-eq (duties.len (& values)) 2 "both cues decoded")
      (test.assert-i64-eq (duties.get (& values) 0 -1) 0 "off")
      (test.assert-i64-eq (duties.get (& values) 1 -1) 255 "full duty")]
    [(Invalid _) (test.assert-true false "valid boundary digits")]))