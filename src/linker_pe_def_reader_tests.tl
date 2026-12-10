;; Bounded `.def` reader conformance (#7223), discovered by inline-test CI.
;; Hermetic: no Microsoft or LLVM tool is needed.
(import linker_pe_def_reader as def)
(import linker_pe_def_reader_test_dump as dump)
(import stdlib.byte_buf_core as bytes)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.test)

(define (bytes-of [text : (& str)]) : (__tl_dyn-array u8)
  (let
    [out : bytes.ByteBufBuilder (bytes.byte-buf-builder-new)]
    (bytes.byte-buf-builder-append-string (&mut out) (string.copy text))
    (bytes.byte-buf-builder-to-array (& out))))

;; `text` with every LF turned into CRLF, and optionally a UTF-8 BOM first.
(define (variant [text : (& str)] [crlf : bool] [bom : bool]) : (__tl_dyn-array
    u8)
  (let
    [out : bytes.ByteBufBuilder (bytes.byte-buf-builder-new)]
    (when
      bom
      (bytes.byte-buf-builder-push (&mut out) (cast 0xef : u8))
      (bytes.byte-buf-builder-push (&mut out) (cast 0xbb : u8))
      (bytes.byte-buf-builder-push (&mut out) (cast 0xbf : u8)))
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c (string.string-ref text i)]
        (when
          (and crlf (= c '\n'))
          (bytes.byte-buf-builder-push (&mut out) (cast 13 : u8)))
        (bytes.byte-buf-builder-push (&mut out) (cast c : u8))))
    (bytes.byte-buf-builder-to-array (& out))))

(define (read-bytes [data : (__tl_dyn-array u8)] [limits : def.DefLimits]) : def.ResultDef
  (def.read "exports.def" (& data) (& limits)))

(define (read-text [text : (& str)]) : def.ResultDef
  (read-bytes (bytes-of text) (def.default-limits)))

(define (dump-of [result : (& def.ResultDef)]) : String
  (match result
    [(Ok file) (dump.dump file)]
    [(Err e) (cat.str-cat "error: " (string.copy (& e.message)))]))

;; The dump without byte offsets: identical across LF, CRLF and a BOM.
(define (positions [text : (& str)]) : String
  (let
    [out : bytes.ByteBufBuilder (bytes.byte-buf-builder-new)]
    [skip false]
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c (string.string-ref text i)]
        (cond
          [(= c '[') (set! skip true)]
          [(= c ']') (set! skip false)]
          [skip unit]
          [else (bytes.byte-buf-builder-push (&mut out) (cast c : u8))])))
    (bytes.byte-buf-builder-to-string (& out))))

(define (kind-name [kind : (& def.DefErrorKind)]) : String
  (match kind
    [(InvalidLimits) "InvalidLimits"]
    [(TooLarge) "TooLarge"]
    [(TooManyLines) "TooManyLines"]
    [(TooManyEntries) "TooManyEntries"]
    [(TooManyTokens) "TooManyTokens"]
    [(TokenTooLong) "TokenTooLong"]
    [(NulByte) "NulByte"]
    [(MalformedUtf8) "MalformedUtf8"]
    [(BareCarriageReturn) "BareCarriageReturn"]
    [(UnterminatedQuote) "UnterminatedQuote"]
    [(MisplacedQuote) "MisplacedQuote"]
    [(EmptyName) "EmptyName"]
    [(TrailingComment) "TrailingComment"]
    [(TrailingToken) "TrailingToken"]
    [(MissingExports) "MissingExports"]
    [(DuplicateStatement) "DuplicateStatement"]
    [(StatementOrder) "StatementOrder"]
    [(UnsupportedStatement) "UnsupportedStatement"]
    [(UnsupportedOption) "UnsupportedOption"]
    [(UnsupportedAttribute) "UnsupportedAttribute"]
    [(ReservedName) "ReservedName"]
    [(MissingName) "MissingName"]
    [(MissingTarget) "MissingTarget"]
    [(MalformedOrdinal) "MalformedOrdinal"]
    [(OrdinalOverflow) "OrdinalOverflow"]
    [(AttributeOrder) "AttributeOrder"]
    [(DuplicateAttribute) "DuplicateAttribute"]
    [(ConflictingAttribute) "ConflictingAttribute"]
    [(NonameWithoutOrdinal) "NonameWithoutOrdinal"]))

(define (rejected-bytes
  [data : (__tl_dyn-array u8)]
  [limits : def.DefLimits]
  [kind : (& str)]
  [message : (& str)]) : unit
  (match (read-bytes data limits)
    [(Ok file)
      (test.assert-true
        false
        (cat.str-cat
          "accepted, expected "
          (string.copy kind)
          ":\n"
          (dump.dump (& file))))]
    [(Err e)
      (test.assert-string-eq
        (& (kind-name (& e.kind)))
        kind
        (string.copy message))
      (test.assert-string-eq (& e.message) message "diagnostic text")]))

(define (rejected [text : (& str)] [kind : (& str)] [message : (& str)]) : unit
  (rejected-bytes (bytes-of text) (def.default-limits) kind message))

(define (sample) : String
  "; exports of the sample DLL\n\nLIBRARY sample.dll\n  ; between statements\nEXPORTS\n  alpha\n\talias = alpha @0x10\n  ; between entries\n  hidden=alpha @7 NONAME\n  \"has space\" @8 DATA\n  fwd = other.thing PRIVATE\n  byord = other.#4\n  \"NONAME\" = \"internal name\" @65535 NONAME PRIVATE\n")

(define (valid-tests) : unit
  (let
    [lf (dump-of (& (read-text (& (sample)))))]
    (test.assert-string-eq
      (& lf)
      "def exports.def\nlibrary @3:1 [29..36] name \"sample.dll\" @3:9 [37..47]\nexports @5:1 [71..78]\nentry 0 name \"alpha\" @6:3 [81..86]\nentry 1 name \"alias\" @7:2 [88..93] target \"alpha\" @7:10 [96..101] ordinal 16 as \"@0x10\" @7:16 [102..107]\nentry 2 name \"hidden\" @9:3 [130..136] target \"alpha\" @9:10 [137..142] ordinal 7 as \"@7\" @9:16 [143..145] NONAME @9:19 [146..152]\nentry 3 name \"has space\" @10:3 [155..166] ordinal 8 as \"@8\" @10:15 [167..169] DATA @10:18 [170..174]\nentry 4 name \"fwd\" @11:3 [177..180] target \"other.thing\" @11:9 [183..194] PRIVATE @11:21 [195..202]\nentry 5 name \"byord\" @12:3 [205..210] target \"other.#4\" @12:11 [213..221]\nentry 6 name \"NONAME\" @13:3 [224..232] target \"internal name\" @13:14 [235..250] ordinal 65535 as \"@65535\" @13:30 [251..257] NONAME @13:37 [258..264] PRIVATE @13:44 [265..272]\n"
      "canonical LF dump")
    (test.assert-string-eq
      (& (dump-of (& (read-text (& (sample))))))
      (& lf)
      "repeated reads dump byte-identically")
    (for [v (iterator.range 1 4)]
      (test.assert-string-eq
        (&
          (positions
            (&
              (dump-of
                (&
                  (read-bytes
                    (variant (& (sample)) (>= v 2) (!= v 2))
                    (def.default-limits)))))))
        (& (positions (& lf)))
        "LF, CRLF and BOM read the same records at the same line:column"))
    ;; LIBRARY is optional, its basename too, and EXPORTS may be empty.
    (test.assert-string-eq
      (& (dump-of (& (read-text "EXPORTS\n"))))
      "def exports.def\nexports @1:1 [0..7]\n"
      "empty export list")
    (test.assert-string-eq
      (& (dump-of (& (read-text "LIBRARY\r\nEXPORTS\r\n  f"))))
      "def exports.def\nlibrary @1:1 [0..7]\nexports @2:1 [9..16]\nentry 0 name \"f\" @3:3 [20..21]\n"
      "LIBRARY without a basename, last line without a newline")
    (test.assert-string-eq
      (&
        (dump-of
          (& (read-text "EXPORTS\n  exports @1 DATA\n  name = \"DATA\"\n"))))
      "def exports.def\nexports @1:1 [0..7]\nentry 0 name \"exports\" @2:3 [10..17] ordinal 1 as \"@1\" @2:11 [18..20] DATA @2:14 [21..25]\nentry 1 name \"name\" @3:3 [28..32] target \"DATA\" @3:10 [35..41]\n"
      "keywords are exact uppercase; a quoted keyword is a name")
    ;; A NONAME entry keeps its public name for the export policy.
    (match (read-text "EXPORTS\n  secret @3 NONAME\n")
      [(Ok file)
        (let
          [e : (& file def.DefEntry) (& (array-ref file.entries.slots 0))]
          (test.assert-string-eq
            (& e.name.text)
            "secret"
            "NONAME keeps the source name")
          (test.assert-true
            (and e.noname e.has-ordinal (= e.ordinal 3))
            "NONAME flags"))]
      [(Err e) (test.assert-true false (string.copy (& e.message)))])
    (test.assert-string-eq
      (& (dump-of (& (read-text "EXPORTS\n  big @4294967295\n  zero @0\n"))))
      "def exports.def\nexports @1:1 [0..7]\nentry 0 name \"big\" @2:3 [10..13] ordinal 4294967295 as \"@4294967295\" @2:7 [14..25]\nentry 1 name \"zero\" @3:3 [28..32] ordinal 0 as \"@0\" @3:8 [33..35]\n"
      "u32 ordinals parse; the PE range is policy")))

(define (rejection-tests) : unit
  (rejected
    "LIBRARY a\nLIBRARY b\nEXPORTS\n"
    "DuplicateStatement"
    "exports.def:2:1: duplicate LIBRARY statement")
  (rejected
    "EXPORTS\n  f\nEXPORTS\n  g\n"
    "DuplicateStatement"
    "exports.def:3:1: duplicate EXPORTS statement; list every export under one EXPORTS")
  (rejected
    "EXPORTS\nLIBRARY a\n"
    "StatementOrder"
    "exports.def:2:1: LIBRARY must precede EXPORTS")
  (rejected
    "f @1\n"
    "StatementOrder"
    "exports.def:1:1: expected LIBRARY or EXPORTS before export entries")
  (rejected
    "LIBRARY a\n"
    "MissingExports"
    "exports.def:0:0: a .def file needs one EXPORTS statement")
  (rejected
    ""
    "MissingExports"
    "exports.def:0:0: a .def file needs one EXPORTS statement")
  (rejected
    "LIBRARY a BASE=0x10000000\nEXPORTS\n"
    "UnsupportedStatement"
    "exports.def:1:9: LIBRARY BASE= is not admitted; the image base comes from the typed native-link manifest")
  (let
    [statements : (Array String 8)
      (array
        "NAME"
        "DESCRIPTION"
        "HEAPSIZE"
        "STACKSIZE"
        "SECTIONS"
        "SEGMENTS"
        "STUB"
        "VERSION")]
    (for [statement (& statements)]
      (rejected
        (& (cat.str-cat (string.copy statement) " x\nEXPORTS\n"))
        "UnsupportedStatement"
        (&
          (cat.str-cat
            "exports.def:1:1: "
            (string.copy statement)
            " is not admitted: the bounded .def subset has only LIBRARY and EXPORTS; image name, base, heap, stack, section, stub and version policy come from the typed native-link manifest")))))
  (rejected
    "EXPORTS\n  /EXPORT:f\n"
    "UnsupportedOption"
    "exports.def:2:3: command option /EXPORT:f is not admitted in a .def file; link options come from the typed native-link manifest")
  (rejected
    "EXPORTS\n  c @1 CONST\n"
    "UnsupportedAttribute"
    "exports.def:2:8: CONST and CONSTANT are not admitted export attributes; mark data exports DATA, and constness comes from the resolved target's typed symbol kind")
  (rejected
    "EXPORTS\n  c CONSTANT\n"
    "UnsupportedAttribute"
    "exports.def:2:5: CONST and CONSTANT are not admitted export attributes; mark data exports DATA, and constness comes from the resolved target's typed symbol kind")
  (rejected
    "EXPORTS\n  f DATA @1\n"
    "AttributeOrder"
    "exports.def:2:10: @ordinal must precede NONAME, DATA and PRIVATE")
  (rejected
    "EXPORTS\n  f @1 DATA NONAME\n"
    "AttributeOrder"
    "exports.def:2:13: NONAME must directly follow @ordinal")
  (rejected
    "EXPORTS\n  f @1 @2\n"
    "DuplicateAttribute"
    "exports.def:2:8: duplicate @ordinal")
  (rejected
    "EXPORTS\n  f @1 NONAME NONAME\n"
    "DuplicateAttribute"
    "exports.def:2:15: duplicate NONAME")
  (rejected
    "EXPORTS\n  f DATA DATA\n"
    "DuplicateAttribute"
    "exports.def:2:10: duplicate DATA")
  (rejected
    "EXPORTS\n  f DATA PRIVATE\n"
    "ConflictingAttribute"
    "exports.def:2:10: an entry takes at most one of DATA and PRIVATE")
  (rejected
    "EXPORTS\n  f NONAME\n"
    "NonameWithoutOrdinal"
    "exports.def:2:5: NONAME requires a preceding @ordinal")
  (rejected
    "EXPORTS\n  f ; why\n"
    "TrailingComment"
    "exports.def:2:5: a comment must be a whole line; `;` after a statement or entry is not admitted")
  (rejected
    "EXPORTS ; all\n"
    "TrailingComment"
    "exports.def:1:9: a comment must be a whole line; `;` after a statement or entry is not admitted")
  (rejected
    "EXPORTS\n  f @1 junk\n"
    "TrailingToken"
    "exports.def:2:8: unexpected junk in an export entry")
  (rejected
    "EXPORTS\n  f \"g\"\n"
    "TrailingToken"
    "exports.def:2:5: unexpected token after the export name")
  (rejected
    "EXPORTS f\n"
    "TrailingToken"
    "exports.def:1:9: EXPORTS stands alone on its line")
  (rejected
    "LIBRARY a b\nEXPORTS\n"
    "TrailingToken"
    "exports.def:1:11: unexpected token after the LIBRARY basename")
  (rejected
    "EXPORTS\n  f @\n"
    "MalformedOrdinal"
    "exports.def:2:5: `@` must be directly followed by a decimal or 0x hexadecimal ordinal")
  (rejected
    "EXPORTS\n  f @ 1\n"
    "MalformedOrdinal"
    "exports.def:2:5: `@` must be directly followed by a decimal or 0x hexadecimal ordinal")
  (rejected
    "EXPORTS\n  f @0x\n"
    "MalformedOrdinal"
    "exports.def:2:5: `@` must be directly followed by a decimal or 0x hexadecimal ordinal")
  (rejected
    "EXPORTS\n  f @12a\n"
    "MalformedOrdinal"
    "exports.def:2:5: malformed ordinal digits")
  (rejected
    "EXPORTS\n  f @-1\n"
    "MalformedOrdinal"
    "exports.def:2:5: malformed ordinal digits")
  (rejected
    "EXPORTS\n  f @0x1g\n"
    "MalformedOrdinal"
    "exports.def:2:5: malformed ordinal digits")
  (rejected
    "EXPORTS\n  f @4294967296\n"
    "OrdinalOverflow"
    "exports.def:2:5: ordinal exceeds the unsigned 32-bit range")
  (rejected
    "EXPORTS\n  f @0x99999999999999999999999999\n"
    "OrdinalOverflow"
    "exports.def:2:5: ordinal exceeds the unsigned 32-bit range")
  (rejected
    "EXPORTS\n  \"f\n"
    "UnterminatedQuote"
    "exports.def:2:3: unterminated quote; a quoted name ends on its own line")
  (rejected
    "EXPORTS\n  \"\"\n"
    "EmptyName"
    "exports.def:2:3: empty quoted name")
  (rejected
    "EXPORTS\n  \"f\"g\n"
    "MisplacedQuote"
    "exports.def:2:3: a quoted name must be followed by a blank, `=` or the line end")
  (rejected
    "EXPORTS\n  f\"g\"\n"
    "MisplacedQuote"
    "exports.def:2:3: a quote may only start a name")
  (rejected
    "EXPORTS\n  DATA\n"
    "ReservedName"
    "exports.def:2:3: DATA is a keyword; quote it to use it as an export name")
  (rejected
    "EXPORTS\n  f = NONAME\n"
    "ReservedName"
    "exports.def:2:7: NONAME is a keyword; quote it to use it as a target name")
  (rejected
    "EXPORTS\n  = g\n"
    "MissingName"
    "exports.def:2:3: an export entry starts with its public name")
  (rejected
    "EXPORTS\n  f =\n"
    "MissingTarget"
    "exports.def:2:5: `=` must be followed by an internal name or forwarder")
  (rejected
    "EXPORTS\n  f = = g\n"
    "MissingTarget"
    "exports.def:2:5: `=` must be followed by an internal name or forwarder")
  (rejected
    "EXPORTS\n  f\r"
    "BareCarriageReturn"
    "exports.def:2:4: carriage return outside a CRLF line end")
  (rejected
    "EXPORTS\r  f\n"
    "BareCarriageReturn"
    "exports.def:1:8: carriage return outside a CRLF line end")
  (let
    [nul (bytes-of "EXPORTS\n  fx\n")]
    (set! (array-ref nul 11) (cast 0 : u8))
    (rejected-bytes
      nul
      (def.default-limits)
      "NulByte"
      "exports.def:2:4: NUL byte"))
  (let
    [bad (bytes-of "EXPORTS\n  fx\n")]
    (set! (array-ref bad 11) (cast 0xc3 : u8))
    (rejected-bytes
      bad
      (def.default-limits)
      "MalformedUtf8"
      "exports.def:2:1: malformed UTF-8"))
  ;; Valid UTF-8 names are admitted; their ASCII policy is #7125's.
  (test.assert-string-eq
    (& (positions (& (dump-of (& (read-text "EXPORTS\n  café\n"))))))
    "def exports.def\nexports @1:1 \nentry 0 name \"café\" @2:3 \n"
    "UTF-8 name"))

(define (budget-tests) : unit
  (let
    [two (bytes-of "EXPORTS\n  a\n  b\n  c\n")]
    (rejected-bytes
      (bytes-of "EXPORTS\n")
      (def.DefLimits 0 1 1 1 1)
      "InvalidLimits"
      "exports.def:0:0: invalid .def limits")
    (rejected-bytes
      (bytes-of "EXPORTS\n  a\n")
      (def.DefLimits 8 100 100 100 100)
      "TooLarge"
      "exports.def:0:0: file exceeds 8 bytes")
    (rejected-bytes
      (bytes-of "EXPORTS\n  a\n  b\n  c\n")
      (def.DefLimits 100 3 100 100 100)
      "TooManyLines"
      "exports.def:4:1: more than 3 lines")
    (rejected-bytes
      two
      (def.DefLimits 100 100 2 100 100)
      "TooManyEntries"
      "exports.def:4:3: more than 2 export entries")
    (rejected-bytes
      (bytes-of "EXPORTS\n  a = b @1\n")
      (def.DefLimits 100 100 100 3 100)
      "TooManyTokens"
      "exports.def:2:7: more than 3 tokens")
    (rejected-bytes
      (bytes-of "EXPORTS\n  abcdefgh\n")
      (def.DefLimits 100 100 100 100 7)
      "TokenTooLong"
      "exports.def:2:3: name exceeds 7 bytes")
    (rejected-bytes
      (bytes-of "EXPORTS\n  \"abcdefgh\"\n")
      (def.DefLimits 100 100 100 100 7)
      "TokenTooLong"
      "exports.def:2:3: name exceeds 7 bytes")
    ;; A large attacker ordinal costs only its digits.
    (match (read-bytes
      (bytes-of "EXPORTS\n  a @0xffffffff\n")
      (def.DefLimits 100 100 100 100 100))
      [(Ok file)
        (test.assert-i64-eq
          (array-ref file.entries.slots 0).ordinal
          4294967295
          "u32 maximum")]
      [(Err e) (test.assert-true false (string.copy (& e.message)))])))

(test pe-def-reader-valid (valid-tests))

(test pe-def-reader-rejections (rejection-tests))

(test pe-def-reader-budgets (budget-tests))