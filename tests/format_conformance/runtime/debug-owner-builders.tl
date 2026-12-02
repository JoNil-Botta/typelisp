(import stdlib.format)
(import stdlib.io)

(defstruct Signals
  (code i8))

(defstruct Id
  (code i8))

(defstruct Flags
  (code i8))

(defstruct Lookup
  (code i8))

(defstruct Report
  (code i8))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Signals
  [value : (& Signals)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-list sink context)]
    (format.debug-list-entry! (&mut builder) value.code)
    (format.debug-list-entry! (&mut builder) "line\nbreak")
    (format.debug-list-finish builder)))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Id
  [value : (& Id)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-tuple sink context)]
    (format.debug-tuple-entry! (&mut builder) value.code)
    (format.debug-tuple-finish builder)))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Flags
  [value : (& Flags)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-set sink context)]
    (format.debug-set-entry! (&mut builder) true)
    (format.debug-set-entry! (&mut builder) (Id value.code))
    (format.debug-set-finish builder)))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Lookup
  [value : (& Lookup)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-map sink context)]
    (format.debug-map-entry!
      (&mut builder)
      (Id value.code)
      (Signals value.code))
    (format.debug-map-entry! (&mut builder) "off\tline" (Flags (cast -17 : i8)))
    (format.debug-map-finish builder)))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Report
  [value : (& Report)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-struct sink context "Report")]
    (format.debug-struct-field! (&mut builder) "lookup" (Lookup value.code))
    (format.debug-struct-field! (&mut builder) "active" true)
    (format.debug-struct-finish builder)))

(define (main) : unit
  (let
    [report (Report (cast 42 : i8))]
    (io.println
      "{}"
      (format.format "{0:?}\n{0:#?}\n{0:x?}\n{0:X?}\n{0:#X?}" report))))