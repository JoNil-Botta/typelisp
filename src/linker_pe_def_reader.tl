;; Bounded Microsoft module-definition (`.def`) export files (#7223).
;;
;; Reads one source byte stream into typed syntax records with exact
;; provenance. Reading is pure: it never resolves symbols, assigns ordinals,
;; classifies a right-hand side as a local symbol or forwarder, merges export
;; declarations or picks the final DLL name; #7125 (linker_pe_exports) owns
;; what the records mean.
;;
;; Admitted grammar, one statement or entry per physical line:
;;
;;   file  := [BOM] {blank | comment} [library] {blank | comment}
;;            "EXPORTS" {entry | blank | comment}
;;   library := "LIBRARY" [name]
;;   entry := name ["=" name] ["@" ordinal ["NONAME"]] ["DATA" | "PRIVATE"]
;;   name  := bare | `"` (any byte except `"`, LF and CR)+ `"`
;;   bare  := (any byte except space, tab, `;`, `=`, `"`)+
;;   ordinal := decimal | "0x" hex
;;
;; The source is strict UTF-8 with LF or CRLF line ends. A comment is a whole
;; line whose first non-blank byte is `;`; a `;` after a token is rejected, as
;; is every byte after a complete statement or entry. Keywords are exact
;; uppercase. A bare name may not spell a keyword; quote it instead. Ordinals
;; are checked unsigned 32-bit values; their PE range is #7125's policy.
;;
;; Spans: `start`/`end` are byte offsets in the source (a BOM included);
;; `line` and `column` are 1-based, the column counting bytes after the BOM.
(import compiler_incremental_binary as binary)
(import stdlib.byte_buf_core as bytes)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)

(defstruct DefSpan
  (start i64)
  (end i64)
  (line i64)
  (column i64))

(defstruct DefToken
  (text String)
  (span DefSpan))

(stdlib.clone.gen-clone DefSpan)

(stdlib.clone.gen-clone DefToken)

;: One export entry as written. Absent parts keep an empty token and
;: `has-*`/flag false. `index` is the entry's position in the file.
(defstruct DefEntry
  (index i64)
  (name DefToken)
  (has-target bool)
  (target DefToken)
  (has-ordinal bool)
  (ordinal i64)
  (ordinal-token DefToken)
  (noname bool)
  (noname-span DefSpan)
  (data bool)
  (data-span DefSpan)
  (private bool)
  (private-span DefSpan))

(stdlib.clone.gen-clone DefEntry)

(import (vector.vector DefEntry core) as entry_vec)

;: `source` is the caller's identity for the file. `library` records a
;: LIBRARY statement, `has-library-name` its optional basename.
(defstruct DefFile
  (source String)
  (library bool)
  (library-span DefSpan)
  (has-library-name bool)
  (library-name DefToken)
  (exports-span DefSpan)
  (entries entry_vec.Vec))

;: A file with no statements, for callers without a `.def` source.
(define (empty [source : String]) : DefFile
  (DefFile source false (no-span) false (no-token) (no-span) (entry_vec.new)))

(defstruct DefLimits
  (max-bytes i64)
  (max-lines i64)
  (max-entries i64)
  (max-tokens i64)
  (max-token-bytes i64))

;: A DLL has at most 65535 exports; names past 4 KiB are not real exports.
(define (default-limits) : DefLimits
  (DefLimits 4194304 262144 65535 524288 4096))

(defenum DefErrorKind
  (InvalidLimits)
  (TooLarge)
  (TooManyLines)
  (TooManyEntries)
  (TooManyTokens)
  (TokenTooLong)
  (NulByte)
  (MalformedUtf8)
  (BareCarriageReturn)
  (UnterminatedQuote)
  (MisplacedQuote)
  (EmptyName)
  (TrailingComment)
  (TrailingToken)
  (MissingExports)
  (DuplicateStatement)
  (StatementOrder)
  (UnsupportedStatement)
  (UnsupportedOption)
  (UnsupportedAttribute)
  (ReservedName)
  (MissingName)
  (MissingTarget)
  (MalformedOrdinal)
  (OrdinalOverflow)
  (AttributeOrder)
  (DuplicateAttribute)
  (ConflictingAttribute)
  (NonameWithoutOrdinal))

(defstruct DefError
  (kind DefErrorKind)
  (source String)
  (span DefSpan)
  (message String))

(defenum ResultDef
  (:must-use)
  (Ok DefFile)
  (Err DefError))

(define (span-text [s : (& DefSpan)]) : String
  (cat.str-cat
    (string.int->string s.line)
    ":"
    (string.int->string s.column)
    " ["
    (string.int->string s.start)
    ".."
    (string.int->string s.end)
    "]"))

(define (copy-span [s : (& DefSpan)]) : DefSpan
  (DefSpan s.start s.end s.line s.column))

(define (no-span) : DefSpan
  (DefSpan -1 -1 0 0))

(define (no-token) : DefToken
  (DefToken "" (no-span)))

;; Scanning state shared by every line: the source, its limits, the current
;; line's start offset and number, and the token budget used so far.
(defstruct Scan
  (source String)
  (column-base i64)
  (line i64)
  (line-start i64)
  (tokens i64))

(define (fail
  [scan : (& Scan)]
  [kind : DefErrorKind]
  [span : DefSpan]
  [detail : String]) : DefError
  (let
    [message
      (cat.str-cat
        (string.copy (& scan.source))
        ":"
        (string.int->string span.line)
        ":"
        (string.int->string span.column)
        ": "
        detail)]
    (DefError kind (string.copy (& scan.source)) span message)))

(define (span-of [scan : (& Scan)] [start : i64] [end : i64]) : DefSpan
  (DefSpan start end scan.line (+ (- start scan.column-base) 1)))

(define (byte-at [data : (& d (__tl_dyn-array u8))] [index : i64]) : i64
  (cast (array-ref data index) : i64))

(define (blank? [byte : i64]) : bool
  (or (= byte 32) (= byte 9)))

(define (bare-byte? [byte : i64]) : bool
  (not
    (or
      (blank? byte)
      (= byte (cast ';' : i64))
      (= byte (cast '=' : i64))
      (= byte (cast '"' : i64)))))

;; Token kinds on one line.
(define bare-token : i64
  0)
(define quoted-token : i64
  1)
(define equals-token : i64
  2)

(defstruct Tok
  (kind i64)
  (text String)
  (span DefSpan))

(stdlib.clone.gen-clone Tok)

(import (vector.vector Tok core) as tok_vec)

(defenum ResultTokens
  (Ok tok_vec.Vec)
  (Err DefError))

(define (text-of [data : (& d (__tl_dyn-array u8))] [start : i64] [end : i64]) : String
  (let
    [out : bytes.ByteBufBuilder
      (bytes.byte-buf-builder-with-capacity (- end start))]
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      data
      start
      (- end start))
    (bytes.byte-buf-builder-to-string (& out))))

;; Split the line `[start, end)` into bare, quoted and `=` tokens.
(define (tokenize
  [scan : (&mut Scan)]
  [data : (& d (__tl_dyn-array u8))]
  [start : i64]
  [end : i64]
  [limits : (& DefLimits)]) : ResultTokens
  (let
    [out (tok_vec.new)]
    [pos start]
    (while (< pos end)
      (let
        [byte (byte-at data pos)]
        (cond
          [(blank? byte) (+= pos 1)]
          [(= byte (cast ';' : i64))
            (return
              (Err
                (fail
                  scan
                  (TrailingComment)
                  (span-of scan pos end)
                  "a comment must be a whole line; `;` after a statement or entry is not admitted")))]
          [else
            (+= scan.tokens 1)
            (when
              (> scan.tokens limits.max-tokens)
              (return
                (Err
                  (fail
                    scan
                    (TooManyTokens)
                    (span-of scan pos (+ pos 1))
                    (cat.str-cat
                      "more than "
                      (string.int->string limits.max-tokens)
                      " tokens")))))
            (cond
              [(= byte (cast '=' : i64))
                (tok_vec.push-ref!
                  (&mut out)
                  (Tok equals-token "=" (span-of scan pos (+ pos 1))))
                (+= pos 1)]
              [(= byte (cast '"' : i64))
                (let
                  [close (+ pos 1)]
                  (while (and
                    (< close end)
                    (!= (byte-at data close) (cast '"' : i64)))
                    (+= close 1))
                  (when
                    (>= close end)
                    (return
                      (Err
                        (fail
                          scan
                          (UnterminatedQuote)
                          (span-of scan pos end)
                          "unterminated quote; a quoted name ends on its own line"))))
                  (when
                    (= close (+ pos 1))
                    (return
                      (Err
                        (fail
                          scan
                          (EmptyName)
                          (span-of scan pos (+ close 1))
                          "empty quoted name"))))
                  (when
                    (and
                      (< (+ close 1) end)
                      (bare-byte? (byte-at data (+ close 1))))
                    (return
                      (Err
                        (fail
                          scan
                          (MisplacedQuote)
                          (span-of scan pos (+ close 2))
                          "a quoted name must be followed by a blank, `=` or the line end"))))
                  (when
                    (> (- close (+ pos 1)) limits.max-token-bytes)
                    (return
                      (Err
                        (fail
                          scan
                          (TokenTooLong)
                          (span-of scan pos (+ close 1))
                          (cat.str-cat
                            "name exceeds "
                            (string.int->string limits.max-token-bytes)
                            " bytes")))))
                  (tok_vec.push-ref!
                    (&mut out)
                    (Tok
                      quoted-token
                      (text-of data (+ pos 1) close)
                      (span-of scan pos (+ close 1))))
                  (set! pos (+ close 1)))]
              [else
                (let
                  [stop pos]
                  (while (and (< stop end) (bare-byte? (byte-at data stop)))
                    (+= stop 1))
                  (when
                    (and (< stop end) (= (byte-at data stop) (cast '"' : i64)))
                    (return
                      (Err
                        (fail
                          scan
                          (MisplacedQuote)
                          (span-of scan pos (+ stop 1))
                          "a quote may only start a name"))))
                  (when
                    (> (- stop pos) limits.max-token-bytes)
                    (return
                      (Err
                        (fail
                          scan
                          (TokenTooLong)
                          (span-of scan pos stop)
                          (cat.str-cat
                            "name exceeds "
                            (string.int->string limits.max-token-bytes)
                            " bytes")))))
                  (tok_vec.push-ref!
                    (&mut out)
                    (Tok
                      bare-token
                      (text-of data pos stop)
                      (span-of scan pos stop)))
                  (set! pos stop))])])))
    (Ok out)))

(define (statement-keyword? [text : (& str)]) : bool
  (or
    (string.eq text "LIBRARY")
    (string.eq text "EXPORTS")
    (string.eq text "NAME")
    (string.eq text "DESCRIPTION")
    (string.eq text "HEAPSIZE")
    (string.eq text "STACKSIZE")
    (string.eq text "SECTIONS")
    (string.eq text "SEGMENTS")
    (string.eq text "STUB")
    (string.eq text "VERSION")
    (string.eq text "IMPORTS")))

(define (attribute-keyword? [text : (& str)]) : bool
  (or
    (string.eq text "NONAME")
    (string.eq text "DATA")
    (string.eq text "PRIVATE")
    (string.eq text "CONST")
    (string.eq text "CONSTANT")
    (string.eq text "BASE")))

(define (reserved? [t : (& Tok)]) : bool
  (and
    (= t.kind bare-token)
    (or (statement-keyword? (& t.text)) (attribute-keyword? (& t.text)))))

(define (const-hint) : String
  "CONST and CONSTANT are not admitted export attributes; mark data exports DATA, and constness comes from the resolved target's typed symbol kind")

(define (statement-hint [text : (& str)]) : String
  (cat.str-cat
    (string.copy text)
    " is not admitted: the bounded .def subset has only LIBRARY and EXPORTS; image name, base, heap, stack, section, stub and version policy come from the typed native-link manifest"))

(define (hex-digit [byte : i64]) : i64
  (cond
    [(and (>= byte (cast '0' : i64)) (<= byte (cast '9' : i64)))
      (- byte (cast '0' : i64))]
    [(and (>= byte (cast 'a' : i64)) (<= byte (cast 'f' : i64)))
      (+ 10 (- byte (cast 'a' : i64)))]
    [(and (>= byte (cast 'A' : i64)) (<= byte (cast 'F' : i64)))
      (+ 10 (- byte (cast 'A' : i64)))]
    [else -1]))

(defenum ResultOrdinal
  (Ok i64)
  (Err DefErrorKind String))

;; `@` then decimal or `0x` hex digits, as a checked u32. The digit loop stops
;; at the first value past the bound, so the work is linear in the token.
(define (parse-ordinal [text : (& str)]) : ResultOrdinal
  (let
    [n (string.string-length text)]
    [hex
      (and
        (>= n 3)
        (= (string.string-ref text 1) '0')
        (or
          (= (string.string-ref text 2) 'x')
          (= (string.string-ref text 2) 'X')))]
    [first : i64
      (if hex
        3
        1)]
    [radix : i64
      (if hex
        16
        10)]
    [value : i64 0]
    (when
      (<= n first)
      (return
        (Err
          (MalformedOrdinal)
          "`@` must be directly followed by a decimal or 0x hexadecimal ordinal")))
    (for [i (iterator.range first n)]
      (let
        [d (hex-digit (cast (string.string-ref text i) : i64))]
        (when
          (or (< d 0) (>= d radix))
          (return (Err (MalformedOrdinal) "malformed ordinal digits")))
        (set! value (+ (* value radix) d))
        (when
          (> value 4294967295)
          (return
            (Err (OrdinalOverflow) "ordinal exceeds the unsigned 32-bit range")))))
    (Ok value)))

(define (token-of [t : (& Tok)]) : DefToken
  (DefToken (string.copy (& t.text)) (copy-span (& t.span))))

(defenum ResultEntry
  (Ok DefEntry)
  (Err DefError))

(define (entry [scan : (& Scan)] [toks : (& toks tok_vec.Vec)] [index : i64]) : ResultEntry
  (let
    [n toks.len]
    [first : (& toks Tok) (& (array-ref toks.slots 0))]
    [e
      (DefEntry
        index
        (token-of first)
        false
        (no-token)
        false
        -1
        (no-token)
        false
        (no-span)
        false
        (no-span)
        false
        (no-span))]
    [i : i64 1]
    (when
      (= first.kind equals-token)
      (return
        (Err
          (fail
            scan
            (MissingName)
            (copy-span (& first.span))
            "an export entry starts with its public name"))))
    (when
      (reserved? first)
      (return
        (Err
          (fail
            scan
            (ReservedName)
            (copy-span (& first.span))
            (cat.str-cat
              (string.copy (& first.text))
              " is a keyword; quote it to use it as an export name")))))
    (when
      (and (< i n) (= (array-ref toks.slots i).kind equals-token))
      (let
        [eq : (& toks Tok) (& (array-ref toks.slots i))]
        (when
          (or
            (>= (+ i 1) n)
            (= (array-ref toks.slots (+ i 1)).kind equals-token))
          (return
            (Err
              (fail
                scan
                (MissingTarget)
                (copy-span (& eq.span))
                "`=` must be followed by an internal name or forwarder"))))
        (let
          [target : (& toks Tok) (& (array-ref toks.slots (+ i 1)))]
          (when
            (reserved? target)
            (return
              (Err
                (fail
                  scan
                  (ReservedName)
                  (copy-span (& target.span))
                  (cat.str-cat
                    (string.copy (& target.text))
                    " is a keyword; quote it to use it as a target name")))))
          (set! e.has-target true)
          (set! e.target (token-of target))
          (+= i 2))))
    (while (< i n)
      (let
        [t : (& toks Tok) (& (array-ref toks.slots i))]
        [text : (& toks str) (& t.text)]
        (cond
          [(!= t.kind bare-token)
            (return
              (Err
                (fail
                  scan
                  (TrailingToken)
                  (copy-span (& t.span))
                  "unexpected token after the export name")))]
          [(= (string.string-ref text 0) '@')
            (when
              e.has-ordinal
              (return
                (Err
                  (fail
                    scan
                    (DuplicateAttribute)
                    (copy-span (& t.span))
                    "duplicate @ordinal"))))
            (when
              (or e.noname e.data e.private)
              (return
                (Err
                  (fail
                    scan
                    (AttributeOrder)
                    (copy-span (& t.span))
                    "@ordinal must precede NONAME, DATA and PRIVATE"))))
            (match (parse-ordinal text)
              [(Ok value)
                (set! e.has-ordinal true)
                (set! e.ordinal value)
                (set! e.ordinal-token (token-of t))]
              [(Err kind why)
                (return (Err (fail scan kind (copy-span (& t.span)) why)))])]
          [(string.eq text "NONAME")
            (when
              e.noname
              (return
                (Err
                  (fail
                    scan
                    (DuplicateAttribute)
                    (copy-span (& t.span))
                    "duplicate NONAME"))))
            (when
              (or e.data e.private)
              (return
                (Err
                  (fail
                    scan
                    (AttributeOrder)
                    (copy-span (& t.span))
                    "NONAME must directly follow @ordinal"))))
            (unless
              e.has-ordinal
              (return
                (Err
                  (fail
                    scan
                    (NonameWithoutOrdinal)
                    (copy-span (& t.span))
                    "NONAME requires a preceding @ordinal"))))
            (set! e.noname true)
            (set! e.noname-span (copy-span (& t.span)))]
          [(or (string.eq text "DATA") (string.eq text "PRIVATE"))
            (let
              [data? (string.eq text "DATA")]
              (when
                (if data?
                  e.data
                  e.private)
                (return
                  (Err
                    (fail
                      scan
                      (DuplicateAttribute)
                      (copy-span (& t.span))
                      (cat.str-cat "duplicate " (string.copy text))))))
              (when
                (or e.data e.private)
                (return
                  (Err
                    (fail
                      scan
                      (ConflictingAttribute)
                      (copy-span (& t.span))
                      "an entry takes at most one of DATA and PRIVATE"))))
              (if data?
                (begin
                  (set! e.data true)
                  (set! e.data-span (copy-span (& t.span))))
                (begin
                  (set! e.private true)
                  (set! e.private-span (copy-span (& t.span))))))]
          [(or (string.eq text "CONST") (string.eq text "CONSTANT"))
            (return
              (Err
                (fail
                  scan
                  (UnsupportedAttribute)
                  (copy-span (& t.span))
                  (const-hint))))]
          [else
            (return
              (Err
                (fail
                  scan
                  (TrailingToken)
                  (copy-span (& t.span))
                  (cat.str-cat
                    "unexpected "
                    (string.copy text)
                    " in an export entry"))))])
        (+= i 1)))
    (Ok e)))

;; Parse stages.
(define before-library : i64
  0)
(define before-exports : i64
  1)
(define in-exports : i64
  2)

(define (valid-limits? [limits : (& DefLimits)]) : bool
  (and
    (> limits.max-bytes 0)
    (> limits.max-lines 0)
    (>= limits.max-entries 0)
    (> limits.max-tokens 0)
    (> limits.max-token-bytes 0)))

;: Read `data` as the `.def` file `source`. Nothing partial is returned: any
;: violation fails the whole file.
(define (read
  [source : (& str)]
  [data : (& d (__tl_dyn-array u8))]
  [limits : (& DefLimits)]) : ResultDef
  (let
    [size (array-length data)]
    [bom
      (and
        (>= size 3)
        (= (byte-at data 0) 0xef)
        (= (byte-at data 1) 0xbb)
        (= (byte-at data 2) 0xbf))]
    [scan
      (Scan
        (string.copy source)
        (if bom
          3
          0)
        0
        0
        0)]
    [file
      (DefFile
        (string.copy source)
        false
        (no-span)
        false
        (no-token)
        (no-span)
        (entry_vec.new))]
    [stage before-library]
    [pos scan.column-base]
    (unless
      (valid-limits? limits)
      (return
        (Err (fail (& scan) (InvalidLimits) (no-span) "invalid .def limits"))))
    (when
      (> size limits.max-bytes)
      (return
        (Err
          (fail
            (& scan)
            (TooLarge)
            (no-span)
            (cat.str-cat
              "file exceeds "
              (string.int->string limits.max-bytes)
              " bytes")))))
    (while (< pos size)
      (let
        [stop pos]
        (while (and (< stop size) (!= (byte-at data stop) 10))
          (+= stop 1))
        (+= scan.line 1)
        (set! scan.line-start pos)
        (unless (= scan.line 1) (set! scan.column-base pos))
        (when
          (> scan.line limits.max-lines)
          (return
            (Err
              (fail
                (& scan)
                (TooManyLines)
                (span-of (& scan) pos pos)
                (cat.str-cat
                  "more than "
                  (string.int->string limits.max-lines)
                  " lines")))))
        (let
          [end
            (if (and (> stop pos) (= (byte-at data (- stop 1)) 13))
              (- stop 1)
              stop)]
          [first pos]
          (for [i (iterator.range pos end)]
            (let
              [byte (byte-at data i)]
              (when
                (= byte 0)
                (return
                  (Err
                    (fail
                      (& scan)
                      (NulByte)
                      (span-of (& scan) i (+ i 1))
                      "NUL byte"))))
              (when
                (= byte 13)
                (return
                  (Err
                    (fail
                      (& scan)
                      (BareCarriageReturn)
                      (span-of (& scan) i (+ i 1))
                      "carriage return outside a CRLF line end"))))))
          (unless
            (binary.compiler-incremental-binary-utf8-range-valid?
              data
              pos
              (- end pos))
            (return
              (Err
                (fail
                  (& scan)
                  (MalformedUtf8)
                  (span-of (& scan) pos end)
                  "malformed UTF-8"))))
          (while (and (< first end) (blank? (byte-at data first)))
            (+= first 1))
          (unless
            (or (= first end) (= (byte-at data first) (cast ';' : i64)))
            (let
              [toks
                (match (tokenize (&mut scan) data pos end limits)
                  [(Ok toks) toks]
                  [(Err e) (return (Err e))])]
              [head : (& toks Tok) (& (array-ref toks.slots 0))]
              [word : (& toks str) (& head.text)]
              (cond
                [(and
                    (= head.kind bare-token)
                    (or
                      (= (string.string-ref word 0) '/')
                      (= (string.string-ref word 0) '-')))
                  (return
                    (Err
                      (fail
                        (& scan)
                        (UnsupportedOption)
                        (copy-span (& head.span))
                        (cat.str-cat
                          "command option "
                          (string.copy word)
                          " is not admitted in a .def file; link options come from the typed native-link manifest"))))]
                [(and (= head.kind bare-token) (string.eq word "LIBRARY"))
                  (cond
                    [file.library
                      (return
                        (Err
                          (fail
                            (& scan)
                            (DuplicateStatement)
                            (copy-span (& head.span))
                            "duplicate LIBRARY statement")))]
                    [(= stage in-exports)
                      (return
                        (Err
                          (fail
                            (& scan)
                            (StatementOrder)
                            (copy-span (& head.span))
                            "LIBRARY must precede EXPORTS")))]
                    [else unit])
                  (set! file.library true)
                  (set! file.library-span (copy-span (& head.span)))
                  (set! stage before-exports)
                  (when
                    (> toks.len 1)
                    (let
                      [name : (& toks Tok) (& (array-ref toks.slots 1))]
                      (when
                        (or
                          (and
                            (= name.kind bare-token)
                            (string.eq (& name.text) "BASE"))
                          (and
                            (> toks.len 2)
                            (= (array-ref toks.slots 2).kind bare-token)
                            (string.eq (& (array-ref toks.slots 2).text) "BASE")))
                        (return
                          (Err
                            (fail
                              (& scan)
                              (UnsupportedStatement)
                              (copy-span (& name.span))
                              "LIBRARY BASE= is not admitted; the image base comes from the typed native-link manifest"))))
                      (when
                        (or (= name.kind equals-token) (reserved? name))
                        (return
                          (Err
                            (fail
                              (& scan)
                              (TrailingToken)
                              (copy-span (& name.span))
                              "expected a DLL basename after LIBRARY"))))
                      (when
                        (> toks.len 2)
                        (return
                          (Err
                            (fail
                              (& scan)
                              (TrailingToken)
                              (copy-span (& (array-ref toks.slots 2).span))
                              "unexpected token after the LIBRARY basename"))))
                      (set! file.has-library-name true)
                      (set! file.library-name (token-of name))))]
                [(and (= head.kind bare-token) (string.eq word "EXPORTS"))
                  (when
                    (= stage in-exports)
                    (return
                      (Err
                        (fail
                          (& scan)
                          (DuplicateStatement)
                          (copy-span (& head.span))
                          "duplicate EXPORTS statement; list every export under one EXPORTS"))))
                  (when
                    (> toks.len 1)
                    (return
                      (Err
                        (fail
                          (& scan)
                          (TrailingToken)
                          (copy-span (& (array-ref toks.slots 1).span))
                          "EXPORTS stands alone on its line"))))
                  (set! file.exports-span (copy-span (& head.span)))
                  (set! stage in-exports)]
                [(and (= head.kind bare-token) (statement-keyword? word))
                  (return
                    (Err
                      (fail
                        (& scan)
                        (UnsupportedStatement)
                        (copy-span (& head.span))
                        (statement-hint word))))]
                [(!= stage in-exports)
                  (return
                    (Err
                      (fail
                        (& scan)
                        (StatementOrder)
                        (copy-span (& head.span))
                        "expected LIBRARY or EXPORTS before export entries")))]
                [else
                  (when
                    (>= file.entries.len limits.max-entries)
                    (return
                      (Err
                        (fail
                          (& scan)
                          (TooManyEntries)
                          (copy-span (& head.span))
                          (cat.str-cat
                            "more than "
                            (string.int->string limits.max-entries)
                            " export entries")))))
                  (match (entry (& scan) (& toks) file.entries.len)
                    [(Ok e) (entry_vec.push-ref! (&mut file.entries) e)]
                    [(Err e) (return (Err e))])]))))
        (set! pos (+ stop 1))))
    (unless
      (= stage in-exports)
      (return
        (Err
          (fail
            (& scan)
            (MissingExports)
            (no-span)
            "a .def file needs one EXPORTS statement"))))
    (Ok file)))

(define (token-dump [label : (& str)] [t : (& DefToken)]) : String
  (cat.str-cat
    " "
    (string.copy label)
    " \""
    (string.copy (& t.text))
    "\" @"
    (span-text (& (copy-span (& t.span))))))

(define (flag-dump [label : (& str)] [on : bool] [s : (& DefSpan)]) : String
  (if on
    (cat.str-cat " " (string.copy label) " @" (span-text s))
    ""))

;: One canonical line per record, for tests and diagnostics.
(define (dump [file : (& file DefFile)]) : String
  (let
    [out
      (cat.str-cat
        "def "
        (string.copy (& file.source))
        "\n"
        (if file.library
          (cat.str-cat
            "library @"
            (span-text (& file.library-span))
            (if file.has-library-name
              (token-dump "name" (& file.library-name))
              "")
            "\n")
          "")
        "exports @"
        (span-text (& file.exports-span))
        "\n")]
    (for [e (& file.entries)]
      (set!
        out
        (cat.str-cat
          out
          "entry "
          (string.int->string e.index)
          (token-dump "name" (& e.name))
          (if e.has-target
            (token-dump "target" (& e.target))
            "")
          (if e.has-ordinal
            (cat.str-cat
              " ordinal "
              (string.int->string e.ordinal)
              (token-dump "as" (& e.ordinal-token)))
            "")
          (flag-dump "NONAME" e.noname (& e.noname-span))
          (flag-dump "DATA" e.data (& e.data-span))
          (flag-dump "PRIVATE" e.private (& e.private-span))
          "\n")))
    out))