(import cli_schema as schema)

;; explain_cli_core.tl - Long-form diagnostic code explanations.
;; Published codes and meanings are append-only.
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_diagnostic as cdiag)
(import compiler_lzss as lzss)
(import stdlib.byte_buf)
(import cli_event_core as events)
(import cli_option_core as cli_option)
(import stdlib.text_buf)

(defenum DiagnosticExplainLookup
  (DiagnosticExplainUnknown)
  (DiagnosticExplainDetailed String))

(define (diagnostic-explain-ascii-fold-char [c : char])
  (:cold) : char
  (if (and (>= c 'A') (<= c 'Z'))
    (cast (+ (cast c : i64) 32) : char)
    c))

(define (diagnostic-explain-ascii-case-eq
  [left : (& left str)]
  [right : (& right str)])
  (:cold) : bool
  (let
    [left-n : i64 (string.string-length left)]
    [right-n : i64 (string.string-length right)]
    [index : i64 0]
    [same : bool (= left-n right-n)]
    (while (and same (< index left-n))
      (if (=
        (diagnostic-explain-ascii-fold-char (string.string-ref left index))
        (diagnostic-explain-ascii-fold-char (string.string-ref right index)))
        unit
        (set! same false))
      (+= index 1))
    same))

(define (diagnostic-explain-ascii-case-contains
  [haystack : (& haystack str)]
  [needle : (& needle str)])
  (:cold) : bool
  (let
    [haystack-n : i64 (string.string-length haystack)]
    [needle-n : i64 (string.string-length needle)]
    [start : i64 0]
    [found : bool (= needle-n 0)]
    (while (and (not found) (<= (+ start needle-n) haystack-n))
      (let
        [offset : i64 0]
        [same : bool true]
        (while (and same (< offset needle-n))
          (if (=
            (diagnostic-explain-ascii-fold-char
              (string.string-ref haystack (+ start offset)))
            (diagnostic-explain-ascii-fold-char
              (string.string-ref needle offset)))
            unit
            (set! same false))
          (+= offset 1))
        (if same
          (set! found true)
          unit))
      (+= start 1))
    found))

;; Every long-form explanation, in registry order. Each entry starts at a line
;; `EXXXX: title` and runs to the next one. The catalog is decoded only when an
;; explanation is requested.
(include-str-lzss diagnostic-explain-catalog "diagnostic_explain_catalog.txt")

;; Whether the catalog line at `at` opens an entry: `E`, four digits and `:`.
(define (diagnostic-explain-entry-at? [text : (& text str)] [at : i64])
  (:cold) : bool
  (and
    (<= (+ at 6) (string.string-length text))
    (= (string.string-ref text at) 'E')
    (all? [k (iterator.range 1 5)]
      (let
        [c : char (string.string-ref text (+ at k))]
        (and (>= c '0') (<= c '9'))))
    (= (string.string-ref text (+ at 5)) ':')))

;; The whole catalog, decoded. Callers that look up many codes decode it once.
(define (diagnostic-explain-catalog-text)
  (:cold) : String
  (let
    [none : (__tl_dyn-array u8) (__tl_make-array u8 0)]
    (match (lzss.compiler-lzss-decode
      (& diagnostic-explain-catalog)
      (& none)
      1048576)
      [(Ok bytes) (byte_buf.to-string (byte_buf.from-array bytes))]
      [(Err message) (io.panic (str_cat.str-cat "explain: " message))])))

;; The entry for `code` in the decoded catalog `text`.
(define (diagnostic-explain-find [text : (& text str)] [code : (& code str)])
  (:cold) : DiagnosticExplainLookup
  (when
    (or
      (!= (string.string-length code) 5)
      (!= (diagnostic-explain-ascii-fold-char (string.string-ref code 0)) 'e'))
    (return DiagnosticExplainUnknown))
  (let
    [key : String (str_cat.str-cat "E" (string.substring code 1 4) ":")]
    [n : i64 (string.string-length text)]
    [at : i64 0]
    [start : i64 -1]
    (unless
      (diagnostic-explain-entry-at? (& key) 0)
      (return DiagnosticExplainUnknown))
    (while (< at n)
      (when
        (diagnostic-explain-entry-at? text at)
        (when
          (>= start 0)
          (return
            (DiagnosticExplainDetailed
              (string.substring text start (- at start)))))
        (when (string.is-string-prefix-at text (& key) at) (set! start at)))
      (let
        [newline : i64 (string.index-of-byte text at (cast '\n' : u8))]
        (set!
          at
          (if (< newline 0)
            n
            (+ newline 1)))))
    (if (< start 0)
      DiagnosticExplainUnknown
      (DiagnosticExplainDetailed (string.substring text start (- n start))))))

(define (diagnostic-explain-lookup [code : String])
  (:cold) : DiagnosticExplainLookup
  (let
    [text : String (diagnostic-explain-catalog-text)]
    (diagnostic-explain-find (& text) (& code))))

;; The body under `heading` (a whole line, such as "Fix:") in a rendered
;; explanation: the indented lines that follow it, dedented, with blank lines
;; between them kept. Empty when the entry has no such section.
(define (diagnostic-explain-section
  [text : (& text str)]
  [heading : (& heading str)])
  (:cold) : String
  (let
    [length : i64 (string.string-length text)]
    [start : i64 0]
    [active : bool false]
    [lines : i64 0]
    [blanks : i64 0]
    [out : text_buf.TextBuf (text_buf.empty)]
    (while (< start length)
      (let
        [newline : i64 (string.index-of-byte text start (cast '\n' : u8))]
        [end : i64
          (if (< newline 0)
            length
            newline)]
        [line : String (string.substring text start (- end start))]
        (cond
          [(not active) (set! active (string.eq (& line) heading))]
          [(= (string.string-length (& line)) 0) (+= blanks 1)]
          [(string.is-string-prefix-at (& line) "    " 0)
            (when
              (> lines 0)
              (text_buf.append! out "\n")
              (for [_ (iterator.range 0 blanks)]
                (text_buf.append! out "\n")))
            (text_buf.append!
              out
              (string.substring
                (& line)
                4
                (- (string.string-length (& line)) 4)))
            (+= lines 1)
            (set! blanks 0)]
          [else (return (text_buf.render out))])
        (set! start (+ end 1))))
    (text_buf.render out)))

;; Append the "See also:" references of an explanation as a JSON array, one
;; string per `;`-separated item, with line breaks folded to spaces and the
;; closing period dropped. Returns the number of references.
(define (diagnostic-explain-append-links!
  [out : (&mut events.EventRecord)]
  [text : (& str)])
  (:cold) : i64
  (let
    [see-also : String
      (string.replace (diagnostic-explain-section text "See also:") "\n" " ")]
    [length : i64 (string.string-length (& see-also))]
    [end : i64
      (if (and
        (> length 0)
        (= (string.string-ref (& see-also) (- length 1)) '.'))
        (- length 1)
        length)]
    [links : i64 0]
    [start : i64 0]
    (events.append out "[")
    (while (< start end)
      (let
        [semicolon : i64
          (string.index-of-byte (& see-also) start (cast ';' : u8))]
        [stop : i64
          (if (or (< semicolon 0) (> semicolon end))
            end
            semicolon)]
        [item : String
          (string.trim (& (string.substring (& see-also) start (- stop start))))]
        (when
          (> (string.string-length (& item)) 0)
          (when (> links 0) (events.append out ","))
          (events.json-quote out (& item))
          (+= links 1))
        (set! start (+ stop 1))))
    (events.append out "]")
    links))

(define (diagnostic-explain-json-example
  [out : (&mut events.EventRecord)]
  [kind : (& str)]
  [source : (& str)]) : unit
  (events.append out "{\"kind\":")
  (events.json-quote out kind)
  (events.append out ",\"source\":")
  (events.json-quote out source)
  (events.append out "}"))

;; One schema-1 `diagnostic-explanation` record, built from the same rendered
;; entry the human form prints.
(define (diagnostic-explain-json-record [text : (& str)])
  (:cold) : String
  (let
    [title-end : i64 (string.index-of-byte text 0 (cast '\n' : u8))]
    [colon : i64 (string.index-of-byte text 0 (cast ':' : u8))]
    [code : String (string.substring text 0 colon)]
    [summary : String
      (string.substring text (+ colon 2) (- title-end (+ colon 2)))]
    [out : events.EventRecord (events.begin-record "diagnostic-explanation")]
    (events.string-field (&mut out) "code" (& code))
    (events.string-field
      (&mut out)
      "category"
      (& (cdiag.compiler-diagnostic-code-category (& code))))
    (events.string-field (&mut out) "summary" (& summary))
    (events.string-field
      (&mut out)
      "description"
      (& (diagnostic-explain-section text "Description:")))
    (events.nullable-string-field
      (&mut out)
      "setup"
      (&
        (diagnostic-explain-section text "Setup in an empty directory (shell):")))
    (events.field (&mut out) "examples")
    (events.append (&mut out) "[")
    (diagnostic-explain-json-example
      (&mut out)
      "failing"
      (& (diagnostic-explain-section text "Minimal failing example:")))
    (events.append (&mut out) ",")
    (diagnostic-explain-json-example
      (&mut out)
      "corrected"
      (& (diagnostic-explain-section text "Corrected example:")))
    (events.append (&mut out) "]")
    (events.string-field
      (&mut out)
      "fix"
      (& (diagnostic-explain-section text "Fix:")))
    (events.field (&mut out) "links")
    (diagnostic-explain-append-links! (&mut out) text)
    (events.record-text out)))

(define (diagnostic-explain-print-registry-row [index : i64])
  (:cold) : unit
  (let
    [code : String (cdiag.compiler-diagnostic-code-registry-code index)]
    [title : String (cdiag.compiler-diagnostic-code-registry-title index)]
    (if (events.machine?)
      (let
        [out : events.EventRecord (events.begin-record "diagnostic-code")]
        (events.string-field (&mut out) "code" (& code))
        (events.string-field
          (&mut out)
          "category"
          (& (cdiag.compiler-diagnostic-code-category (& code))))
        (events.string-field (&mut out) "summary" (& title))
        (events.finish-record! out))
      (io.print-format "{}: {}\n" code title))))

(define (diagnostic-explain-list)
  (:cold) : i64
  (let
    [count : i64 (cdiag.compiler-diagnostic-code-registry-count)]
    (for [index (iterator.range 0 count)]
      (diagnostic-explain-print-registry-row index))
    0))

(define (diagnostic-explain-search [term : String])
  (:cold) : i64
  (let
    [count : i64 (cdiag.compiler-diagnostic-code-registry-count)]
    [matches : i64 0]
    [catalog : String (diagnostic-explain-catalog-text)]
    (for [index (iterator.range 0 count)]
      (let
        [code : String (cdiag.compiler-diagnostic-code-registry-code index)]
        [title : String (cdiag.compiler-diagnostic-code-registry-title index)]
        (match (diagnostic-explain-find (& catalog) (& code))
          [(DiagnosticExplainDetailed text)
            (when
              (or
                (diagnostic-explain-ascii-case-contains code term)
                (diagnostic-explain-ascii-case-contains title term)
                (diagnostic-explain-ascii-case-contains text term))
              (diagnostic-explain-print-registry-row index)
              (+= matches 1))]
          [DiagnosticExplainUnknown unit])))
    (if (> matches 0)
      0
      (begin
        (events.report-error
          (str_cat.str-cat "explain: no diagnostic codes match `" term "`\n"))
        1))))

(define (diagnostic-explain-one [code : String])
  (:cold) : i64
  (match (diagnostic-explain-lookup (string.copy (& code)))
    [(DiagnosticExplainDetailed text)
      (if (events.machine?)
        (events.relay! (& (diagnostic-explain-json-record (& text))))
        (io.print-format "{}" text))
      0]
    [DiagnosticExplainUnknown
      (events.report-error
        (str_cat.str-cat "explain: unknown diagnostic code `" code "`\n"))
      1]))

;; The options `--message-format` parsing walks past.
(define (diagnostic-explain-cli-options)
  (:cold) : String
  "--list --search <term>")

(define (diagnostic-explain-run-from [idx : i64] [count : i64])
  (:cold) : i64
  (cond
    [(= count (+ idx 1))
      (let
        [arg : String (cli_option.cli-argv idx)]
        (if (diagnostic-explain-ascii-case-eq arg "--list")
          (diagnostic-explain-list)
          (diagnostic-explain-one arg)))]
    [(= count (+ idx 2))
      (let
        [arg : String (cli_option.cli-argv idx)]
        [term : String (cli_option.cli-argv (+ idx 1))]
        (if (diagnostic-explain-ascii-case-eq arg "--search")
          (diagnostic-explain-search term)
          (begin
            (io.print-error (schema.command-help "explain"))
            1)))]
    [else
      (io.print-error (schema.command-help "explain"))
      1]))