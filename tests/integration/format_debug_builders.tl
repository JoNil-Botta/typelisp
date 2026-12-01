(import stdlib.format)
(import stdlib.string)

(defstruct ListCase
  (count i64))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-ListCase
  [value : (& ListCase)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-list sink context)]
    (when (> value.count 0) (format.debug-list-entry! (&mut builder) 42))
    (when (> value.count 1) (format.debug-list-entry! (&mut builder) 43))
    (when
      (> value.count 2)
      (let
        [plan (format.args "nested={}" 44)]
        (format.debug-list-entry! (&mut builder) plan)))
    (format.debug-list-finish builder)))

(defstruct TupleCase
  (count i64))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-TupleCase
  [value : (& TupleCase)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-tuple sink context)]
    (when (> value.count 0) (format.debug-tuple-entry! (&mut builder) 42))
    (when
      (> value.count 1)
      (format.debug-tuple-entry! (&mut builder) (ListCase 1)))
    (format.debug-tuple-finish builder)))

(defstruct StructCase
  (count i64))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-StructCase
  [value : (& StructCase)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-struct sink context "Record")]
    (when (> value.count 0) (format.debug-struct-field! (&mut builder) "a" 42))
    (when
      (> value.count 1)
      (format.debug-struct-field! (&mut builder) "b" (ListCase 1)))
    (format.debug-struct-finish builder)))

(defstruct MapCase
  (count i64))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-MapCase
  [value : (& MapCase)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-map sink context)]
    (when (> value.count 0) (format.debug-map-entry! (&mut builder) "a" 42))
    (when
      (> value.count 1)
      (format.debug-map-entry! (&mut builder) "b" (ListCase 1)))
    (format.debug-map-finish builder)))

(defstruct SetCase
  (count i64))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-SetCase
  [value : (& SetCase)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-set sink context)]
    (when (> value.count 0) (format.debug-set-entry! (&mut builder) 42))
    (when
      (> value.count 1)
      (format.debug-set-entry! (&mut builder) (ListCase 1)))
    (format.debug-set-finish builder)))

(define (main) : i64
  (if (and
    (string.eq (format.format "{:X?}" (ListCase 3)) "[2A, 2B, nested=44]")
    (string.eq (format.format "{:?}" (ListCase 0)) "[]")
    (string.eq (format.format "{:#?}" (ListCase 0)) "[]")
    (string.eq (format.format "{:?}" (ListCase 1)) "[42]")
    (string.eq (format.format "{:?}" (ListCase 2)) "[42, 43]")
    (string.eq (format.format "{:x?}" (ListCase 2)) "[2a, 2b]")
    (string.eq (format.format "{:X?}" (ListCase 2)) "[2A, 2B]")
    (string.eq
      (format.format "{:#X?}" (ListCase 2))
      "[\n    0x2A,\n    0x2B,\n]")
    (string.eq (format.format "{:?}" (TupleCase 0)) "()")
    (string.eq (format.format "{:#?}" (TupleCase 0)) "()")
    (string.eq (format.format "{:?}" (TupleCase 1)) "(42,)")
    (string.eq (format.format "{:?}" (TupleCase 2)) "(42, [42])")
    (string.eq (format.format "{:x?}" (TupleCase 2)) "(2a, [2a])")
    (string.eq (format.format "{:X?}" (TupleCase 2)) "(2A, [2A])")
    (string.eq
      (format.format "{:#X?}" (TupleCase 2))
      "(\n    0x2A,\n    [\n        0x2A,\n    ],\n)")
    (string.eq (format.format "{:?}" (StructCase 0)) "Record")
    (string.eq (format.format "{:#?}" (StructCase 0)) "Record")
    (string.eq (format.format "{:?}" (StructCase 1)) "Record { a: 42 }")
    (string.eq
      (format.format "{:?}" (StructCase 2))
      "Record { a: 42, b: [42] }")
    (string.eq
      (format.format "{:x?}" (StructCase 2))
      "Record { a: 2a, b: [2a] }")
    (string.eq
      (format.format "{:X?}" (StructCase 2))
      "Record { a: 2A, b: [2A] }")
    (string.eq
      (format.format "{:#X?}" (StructCase 2))
      "Record {\n    a: 0x2A,\n    b: [\n        0x2A,\n    ],\n}")
    (string.eq (format.format "{:?}" (MapCase 0)) "{}")
    (string.eq (format.format "{:#?}" (MapCase 0)) "{}")
    (string.eq (format.format "{:?}" (MapCase 1)) "{\"a\": 42}")
    (string.eq (format.format "{:?}" (MapCase 2)) "{\"a\": 42, \"b\": [42]}")
    (string.eq (format.format "{:x?}" (MapCase 2)) "{\"a\": 2a, \"b\": [2a]}")
    (string.eq (format.format "{:X?}" (MapCase 2)) "{\"a\": 2A, \"b\": [2A]}")
    (string.eq
      (format.format "{:#X?}" (MapCase 2))
      "{\n    \"a\": 0x2A,\n    \"b\": [\n        0x2A,\n    ],\n}")
    (string.eq (format.format "{:?}" (SetCase 0)) "{}")
    (string.eq (format.format "{:#?}" (SetCase 0)) "{}")
    (string.eq (format.format "{:?}" (SetCase 1)) "{42}")
    (string.eq (format.format "{:?}" (SetCase 2)) "{42, [42]}")
    (string.eq (format.format "{:x?}" (SetCase 2)) "{2a, [2a]}")
    (string.eq (format.format "{:X?}" (SetCase 2)) "{2A, [2A]}")
    (string.eq
      (format.format "{:#X?}" (SetCase 2))
      "{\n    0x2A,\n    [\n        0x2A,\n    ],\n}"))
    42
    1))