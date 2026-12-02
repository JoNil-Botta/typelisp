;; Generate the audit from reviewed prose and the compiler's own inventories.
(import stdlib.byte_buf)
(import stdlib.comptime)
(import stdlib.io)
(import stdlib.string)
(import stdlib.text_buf)
(import source_text_core as source_text)
(import inventories)
(import doc_extract)
(import tlci_core as tlci)

(define (fail [message : String]) : never
  (io.print-error message)
  (io.print-error "\n")
  (io.platform-exit 1))

(define (read-input [path : (& str)]) : String
  (match (io.try-read-file path)
    [(OkIoBytes bytes) (byte_buf.to-string bytes)]
    [(ErrIoBytes _) (fail (string.concat "missing audit input: " path))]))

;; Keep name discovery in the expression collector used by the native producer.
(defmacro (callback-lines [rows : Expr ...]) : String
  (let
    [names : String ""]
    [index : i64 (expr-list-length rows)]
    (while (> index 0)
      (-= index 1)
      (match (expr-list-nth rows index)
        [(comptime.Expr.Var name)
          (set!
            names
            (comptime.string-append name (comptime.string-append "\n" names)))]
        [_
          (comptime-error
            "tlci-host-callback-table: expected a callback identifier")]))
    (comptime.expr-string names)))

(define (find-text [source : (& str)] [needle : (& str)] [start : i64]) : i64
  (let
    [pos : i64 start]
    [byte : u8 (cast (string.char-at needle 0) : u8)]
    (while (< pos (string.string-length source))
      (set! pos (string.index-of-byte source pos byte))
      (when (< pos 0) (return -1))
      (when (string.is-string-prefix-at source needle pos) (return pos))
      (+= pos 1))
    -1))

(define (definition-offset
  [source : (& str)]
  [prefix : (& str)]
  [name : (& str)]
  [path : (& str)]) : i64
  (let
    [needle : String (string.concat prefix name)]
    [pos : i64 0]
    (while (< pos (string.string-length source))
      (let
        [n (string.string-length source)]
        [c (string.char-at source pos)]
        (cond
          [(= c ';')
            (set! pos (source_text.source-text-skip-line source pos n))]
          [(= c '"')
            (set! pos (source_text.source-text-skip-string source pos n))]
          [(= c '\'')
            (set! pos (source_text.source-text-skip-char-literal source pos n))]
          [(and (= c '(') (string.is-string-prefix-at source (& needle) pos))
            (let
              [end (+ pos (string.string-length (& needle)))]
              (when
                (and
                  (< end n)
                  (or
                    (= (string.char-at source end) ')')
                    (string.is-char-whitespace (string.char-at source end))))
                (return pos)))
            (+= pos 1)]
          [else (+= pos 1)])))
    (fail (string.concat4-borrowed path ": missing declaration " prefix name))))

(define (callbacks) : String
  (let
    [rows : String (tlci.tlci-host-callback-table callback-lines)]
    [host : String "src/compiler_embedded_stdlib_tlci.tl"]
    [source : String (read-input (& host))]
    [prefix : String "compiler-comptime-host-callback-"]
    [out : text_buf.TextBuf (text_buf.empty)]
    [pos : i64 0]
    [count : i64 0]
    (text_buf.append!
      out
      "| Callback ABI name | Host implementation |\n|---|---|\n")
    (while (< pos (string.string-length (& rows)))
      (let
        [end : i64 (string.index-of-byte (& rows) pos 10)]
        [row : String (string.slice (& rows) pos (- end pos))]
        (unless
          (string.is-string-prefix-at (& row) (& prefix) 0)
          (fail
            (string.concat
              "tlci-host-callback-table: invalid implementation "
              (& row))))
        (definition-offset (& source) "(define (" (& row) (& host))
        (let
          [start : i64 (string.string-length (& prefix))]
          [name
            (string.slice
              (& row)
              start
              (- (string.string-length (& row)) start))]
          (unless
            (= count (tlci.tlci-host-callback-row-index (& name)))
            (fail
              (string.concat
                "tlci-host-callback-table: duplicate or mismatched "
                (& row))))
          (text_buf.append! out (string.concat5 "| `" name "` | `" row "` |\n")))
        (set! pos (+ end 1))
        (+= count 1)))
    (when
      (= count 0)
      (fail "tlci-host-callback-table: empty callback inventory"))
    (text_buf.append!
      out
      (string.concat3 "\nNamed callbacks: " (string.int->string count) ". "))
    (text_buf.append!
      out
      (string.concat3
        "The separate abort slot is at byte offset "
        (string.int->string tlci.tlci-host-callback-table-abort-offset)
        "."))
    (text_buf.render out)))

(define (link-to [path : (& str)] [name : (& str)]) : String
  (string.concat5 "[`" (string.copy name) "`](../" (string.copy path) ")"))

(define (expand-reference [tag : (& str)]) : String
  (when (string.eq tag "callbacks") (return (callbacks)))
  (let
    [first : i64 (string.index-of-byte tag 0 124)]
    [second : i64 (string.index-of-byte tag (+ first 1) 124)]
    (when
      (or
        (<= first 0)
        (<= second (+ first 1))
        (= (+ second 1) (string.string-length tag)))
      (fail (string.concat "invalid audit reference: " tag)))
    (let
      [kind : String (string.slice tag 0 first)]
      [path : String (string.slice tag (+ first 1) (- second (+ first 1)))]
      [name : String
        (string.slice
          tag
          (+ second 1)
          (- (string.string-length tag) (+ second 1)))]
      [source : String (read-input (& path))]
      [link : String (link-to (& path) (& name))]
      (cond
        [(string.eq (& kind) "case")
          (let
            [binding : String
              (string.concat5
                "\n"
                (string.copy (& name))
                "|check-fail|tests/safety/"
                (string.copy (& name))
                ".tl|")]
            (unless
              (string.contains (& source) (& binding))
              (fail
                (string.concat3 path ": missing check-fail registration " name)))
            (let
              [fixture : String
                (string.concat3 "tests/safety/" (string.copy (& name)) ".tl")]
              (read-input (& fixture))
              (link-to (& fixture) (& name))))]
        [(string.eq (& kind) "claim")
          (unless
            (string.contains
              (& source)
              (& (string.concat3 "\n| " (string.copy (& name)) " |")))
            (fail (string.concat3 path ": stale SPEC classification " name)))
          name]
        [else
          (let
            [prefix : String
              (if (string.eq (& kind) "test")
                "(test\n  "
                "(define (")]
            [start : i64
              (definition-offset (& source) (& prefix) (& name) (& path))]
            (cond
              [(string.eq (& kind) "contract")
                (let
                  [end : i64
                    (doc_extract.doc-scan-form-end
                      (& source)
                      start
                      (string.string-length (& source)))]
                  (string.concat4
                    link
                    "\n\n```lisp\n"
                    (string.slice (& source) start (- end start))
                    "\n```"))]
              [(or (string.eq (& kind) "fn") (string.eq (& kind) "test")) link]
              [else (fail (string.concat "unknown audit reference: " tag))]))]))))

(define (render [template : (& str)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [pos : i64 0]
    [tables : i64 0]
    [inventory (inventories.render)]
    [inventory-sections : i64 0]
    (while (< pos (string.string-length template))
      (let
        [start : i64 (find-text template "{{" pos)]
        [stop : i64
          (if (< start 0)
            (string.string-length template)
            start)]
        (text_buf.append! out (string.slice template pos (- stop pos)))
        (when (< start 0) (break))
        (let
          [end : i64 (find-text template "}}" (+ start 2))]
          (when (< end 0) (fail "unterminated audit reference"))
          (let
            [tag : String
              (string.slice template (+ start 2) (- end (+ start 2)))]
            (when (string.eq (& tag) "inventories") (+= inventory-sections 1))
            (when (string.eq (& tag) "callbacks") (+= tables 1))
            (text_buf.append!
              out
              (cond
                [(string.eq (& tag) "inventories")
                  (string.copy (& inventory.body))]
                [(string.eq (& tag) "audit-status")
                  (string.copy (& inventory.status))]
                [else (expand-reference (& tag))])))
          (set! pos (+ end 2)))))
    (unless
      (= inventory-sections 1)
      (fail "expected exactly one producer inventory section"))
    (unless
      (= tables 1)
      (fail "expected exactly one tlci-host-callback-table in audit"))
    (text_buf.render out)))

(define (main) : i64
  (unless (= (io.arg-count) 3) (fail "usage: report TEMPLATE OUTPUT"))
  (let
    [template : String (read-input (io.arg 1))]
    [result : String (render (& template))]
    (io.write-file (io.arg 2) (byte_buf.str-as-bytes (& result)))
    0))