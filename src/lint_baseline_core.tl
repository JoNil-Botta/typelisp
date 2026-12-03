;; The sort key contains six NUL-free UTF-8 fields separated by NUL. The
;; private suffix orders identical rows by physical source order and carries their level. Only the six fields and the
;; multiplicity within an identical group cross the artifact boundary.
(import stdlib.iterator)
(import stdlib.byte_buf)
(import stdlib.vector)
(import stdlib.sort)
(import (vector.vector String) as strings)
(import (sort.vec String) as ordered)
(import stdlib.text_buf)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.fs)
(import stdlib.json)
(import stdlib.str_cat_runtime as cat)
(import lint_core)
(import compiler_module_name as modules)
(import lint_policy_core as policy)

(define max-bytes : i64
  16777216)
(define max-rows : i64
  65536)
(define max-field : i64
  8192)
(define max-line : i64
  131072)
(define separator : String
  (byte_buf.to-string (byte_buf.from-array (__tl_make-array (cast 0 : u8)))))
(define fields : (Array String 6)
  (array "path" "owner" "rule" "kind" "anchor" "provenance"))

(defstruct Census
  (rows strings.Vec)
  (bytes i64)
  (ambiguous i64)
  (failed bool)
  (overflow bool))

(define (new) : Census
  (Census (strings.new) 0 0 false false))

(define (valid-text? [field : (& str)]) : bool
  (and
    (> (string-length field) 0)
    (<= (string-length field) max-field)
    (< (string.index-of-byte field 0 (cast 0 : u8)) 0)
    (match (utf8.validate field)
      [(Valid) true]
      [_ false])))

(define (valid-package? [package : (& str)]) : bool
  (and
    (valid-text? package)
    (modules.compiler-module-name-valid? package)
    (all? [i (iterator.range 0 (string-length package))]
      (>= (cast (string-ref package i) : i64) 32))))

(define (valid-path? [path : (& str)]) : bool
  (and
    (valid-text? path)
    (fs.path-safe-relative? path)
    (not (string.eq path "."))
    (string.eq path (fs.path-normalize path))
    (all? [i (iterator.range 0 (string-length path))]
      (let
        [c (string-ref path i)]
        (and (>= (cast c : i64) 32) (!= c ':'))))))

(define (valid-kind? [kind : (& str)]) : bool
  (or (string.eq kind "tokens-v1") (string.eq kind "binding-v1")))

(define (valid-provenance? [value : (& str)]) : bool
  (or
    (string.eq value "editable-source")
    (string.eq value "macro-argument")
    (string.eq value "checked-generated")))

(define (frame-start [text : (& str)] [offset : i64]) : i64
  (let
    [colon (string.index-of-byte text offset (cast ':' : u8))]
    (if (or (<= colon offset) (> (- colon offset) 4))
      -1
      (+ colon 1))))

(define (frame-end [text : (& str)] [offset : i64] [start : i64]) : i64
  (when (or (< start 0) (= (string-ref text offset) '0')) (return -1))
  (let
    [n : i64 0]
    (for [i (iterator.range offset (- start 1))]
      (let
        [d (- (cast (string-ref text i) : i64) 48)]
        (when (or (< d 0) (> d 9)) (return -1))
        (set! n (+ (* n 10) d))))
    (if (<= (+ start n) (string-length text))
      (+ start n)
      -1)))

(define (owner-pair? [text : (& str)] [offset : i64] [semantic : bool]) : bool
  (let
    [start (frame-start text offset)]
    [end (frame-end text offset start)]
    (when (< end 0) (return false))
    (let
      [next (frame-start text end)]
      (unless (= (frame-end text end next) (string-length text)) (return false))
      (let
        [first (string.substring text start (- end start))]
        [name (string.substring text next (- (string-length text) next))]
        (and
          (not (fs.path-absolute? (& name)))
          (not (fs.path-drive-qualified? (& name)))
          (if semantic
            (valid-source-owner? (& first))
            (or
              (string.eq (& first) "define")
              (string.eq (& first) "defmacro")
              (string.eq (& first) "extern")
              (string.eq (& first) "test")
              (string.eq (& first) "defstruct")
              (string.eq (& first) "defenum"))))))))

(define (valid-source-owner? [owner : (& str)]) : bool
  (or
    (string.eq owner "file-v1")
    (and
      (json.string-prefix-at? owner "decl-v1/" 0)
      (owner-pair? owner 8 false))))

(define (valid-owner? [owner : (& str)]) : bool
  (and
    (valid-text? owner)
    (or
      (valid-source-owner? owner)
      (and
        (json.string-prefix-at? owner "semantic-v1/" 0)
        (owner-pair? owner 12 true)))))

(define (key
  [path : (& str)]
  [owner : (& str)]
  [rule : (& str)]
  [kind : (& str)]
  [anchor : (& str)]
  [provenance : (& str)]) : String
  (if (and
    (valid-path? path)
    (valid-owner? owner)
    (valid-text? rule)
    (valid-kind? kind)
    (valid-text? anchor)
    (valid-provenance? provenance))
    (cat.str-cat
      (string.copy path)
      (string.copy (& separator))
      (string.copy owner)
      (string.copy (& separator))
      (string.copy rule)
      (string.copy (& separator))
      (string.copy kind)
      (string.copy (& separator))
      (string.copy anchor)
      (string.copy (& separator))
      (string.copy provenance))
    ""))

(define (record!
  [current : (&mut Census)]
  [identity : String]
  [level : lint_core.LintLevel]
  [position : i64]) : unit
  (let
    [rank (lint_core.lint-level-rank level)]
    (unless
      (= rank 0)
      (cond
        [(or
            current.overflow
            (< position 0)
            (>= (+ current.rows.len current.ambiguous) max-rows)
            (> (+ current.bytes (string-length identity) 20) max-bytes))
          (set! current.overflow true)]
        [(string.eq (& identity) "")
          (+= current.ambiguous 1)
          (when (>= rank 2) (set! current.failed true))]
        [else
          (+= current.bytes (+ (string-length identity) 20))
          (strings.push-ref!
            (&mut current.rows)
            (let
              [digits (string.int->string position)]
              (cat.str-cat
                identity
                (string.substring
                  "0000000000000000000"
                  0
                  (- 19 (string-length digits)))
                digits
                (string.int->string rank))))]))))

(define (header [package : (& str)]) : String
  (cat.str-cat
    "{\"version\":1,\"package\":\""
    (json.escape-string package)
    "\"}\n"))

(define (row [identity : (& str)] [occurrence : i64]) : String
  (let
    [out (text_buf.append (text_buf.empty) "{")]
    [start : i64 0]
    (for [i (iterator.range 0 6)]
      (let
        [end
          (if (= i 5)
            (string-length identity)
            (string.index-of-byte identity start (cast 0 : u8)))]
        (set!
          out
          (text_buf.append
            out
            (cat.str-cat
              "\""
              (string.copy (& (array-ref fields i)))
              "\":\""
              (json.escape-string
                (& (string.substring identity start (- end start))))
              "\",")))
        (set! start (+ end 1))))
    (text_buf.render
      (text_buf.append
        out
        (cat.str-cat "\"occurrence\":" (string.int->string occurrence) "}\n")))))

(defenum Decode
  (Invalid String)
  (Valid strings.Vec))

(define (decode [bytes : (& str)] [package : (& str)]) : Decode
  (let
    [expected (header package)]
    [pos (string-length expected)]
    [rows (strings.new)]
    [previous : String ""]
    [occurrence : i64 0]
    [registry (lint_core.lint-rule-registry)]
    (unless
      (and
        (valid-package? package)
        (<= (string-length bytes) max-bytes)
        (json.string-prefix-at? bytes (& expected) 0))
      (return (Invalid "header")))
    (while (< pos (string-length bytes))
      (let
        [end (string.index-of-byte bytes pos (cast 10 : u8))]
        (when
          (or (< end pos) (> (- end pos) max-line) (>= rows.len max-rows))
          (return (Invalid "record-limit-or-terminator")))
        (let
          [line (string.substring bytes pos (+ (- end pos) 1))]
          [offset : i64 1]
          [values : (Array String 6) (make-array String 6)]
          (for [i (iterator.range 0 6)]
            (let
              [prefix
                (cat.str-cat "\"" (string.copy (& (array-ref fields i))) "\":")]
              (unless
                (json.string-prefix-at? (& line) (& prefix) offset)
                (return (Invalid "record-field")))
              (match (json.parse-string
                (& line)
                (+ offset (string-length prefix)))
                [(OkJsonParseString value next)
                  (set! (array-ref values i) value)
                  (set! offset (+ next 1))]
                [_ (return (Invalid "record-string"))])))
          (let
            [identity
              (key
                (& (array-ref values 0))
                (& (array-ref values 1))
                (& (array-ref values 2))
                (& (array-ref values 3))
                (& (array-ref values 4))
                (& (array-ref values 5)))]
            (when
              (or
                (string.eq (& identity) "")
                (<
                  (policy.lint-policy-rule-index
                    (& registry)
                    (& (array-ref values 2)))
                  0))
              (return (Invalid "invalid-identity")))
            (when
              (sort.string-less-borrowed? (& identity) (& previous))
              (return (Invalid "record-order")))
            (set!
              occurrence
              (if (string.eq (& previous) (& identity))
                (+ occurrence 1)
                0))
            (unless
              (string.eq (& line) (row (& identity) occurrence))
              (return (Invalid "noncanonical-or-duplicate-record")))
            (set! previous (string.copy (& identity)))
            (strings.push-ref! (&mut rows) identity)))
        (set! pos (+ end 1))))
    (Valid rows)))

(defstruct Outcome
  (artifact String)
  (reports strings.Vec)
  (fresh i64)
  (matched i64)
  (stale i64)
  (ambiguous i64)
  (failed bool))

(defenum Result
  (Ok Outcome)
  (Err String))

;; Both inputs are ordered after the single current-set sort. Each old row
;; is consumed once, including at the tail when the last finding was fixed.
(define (next-group-start [old : (& strings.Vec)] [index : i64] [start : i64]) : i64
  (if (or
    (= index old.len)
    (not
      (string.eq
        (& (array-ref old.slots (- index 1)))
        (& (array-ref old.slots index)))))
    index
    start))

(define (known-key? [key : (& str)] [rules : (& lint_core.LintRuleList)]) : bool
  (let
    [start : i64 0]
    (for [i (iterator.range 0 6)]
      (let
        [next (string.index-of-byte key start (cast 0 : u8))]
        [end
          (if (< next 0)
            (string-length key)
            next)]
        (when
          (or
            (not (= (= i 5) (< next 0)))
            (<= end start)
            (> (- end start) max-field))
          (return false))
        (let
          [field (string.substring key start (- end start))]
          (unless
            (cond
              [(= i 0) (valid-path? (& field))]
              [(= i 1) (valid-owner? (& field))]
              [(= i 2) (>= (policy.lint-policy-rule-index rules (& field)) 0)]
              [(= i 3) (valid-kind? (& field))]
              [(= i 4) (valid-text? (& field))]
              [else (valid-provenance? (& field))])
            (return false)))
        (set! start (+ end 1))))
    true))

(define (evaluate
  [current : (&mut Census)]
  [old : (& strings.Vec)]
  [package : (& str)]
  [generate : bool]
  [strict : bool]) : Result
  (when
    (or current.overflow (not (valid-package? package)))
    (return (Err "baseline-limit-or-package")))
  (ordered.sort! (&mut current.rows) sort.string-less?)
  (let
    [out (text_buf.append (text_buf.empty) (header package))]
    [bytes (string-length (header package))]
    [rules (lint_core.lint-rule-registry)]
    [reports (strings.new)]
    [stale : i64 0]
    [matched : i64 0]
    [fresh : i64 0]
    [index : i64 0]
    [old-start : i64 0]
    [failed (or current.failed (and generate (> current.ambiguous 0)))]
    [previous : String ""]
    [occurrence : i64 0]
    (for [i (iterator.range 0 current.rows.len)]
      (let
        [packed (string.copy (& (array-ref current.rows.slots i)))]
        [last (- (string-length packed) 1)]
        [identity (string.substring packed 0 (- last 19))]
        [rank (- (cast (string-ref packed last) : i64) 48)]
        (set!
          occurrence
          (if (string.eq (& previous) (& identity))
            (+ occurrence 1)
            0))
        (let
          [_valid
            (when
              (and (= occurrence 0) (not (known-key? (& identity) (& rules))))
              (return (Err "invalid-current-identity")))]
          [line (row (& identity) occurrence)]
          (when
            (> (string-length line) max-line)
            (return (Err "baseline-line-limit")))
          (cond
            [generate
              (+= bytes (string-length line))
              (when (> bytes max-bytes) (return (Err "baseline-output-limit")))
              (set! out (text_buf.append out line))]
            [else
              (while (and
                (< index old.len)
                (sort.string-less-borrowed?
                  (& (array-ref old.slots index))
                  (& identity)))
                (strings.push-ref!
                  (&mut reports)
                  (cat.str-cat
                    "stale "
                    (row (& (array-ref old.slots index)) (- index old-start))))
                (+= index 1)
                (set! old-start (next-group-start old index old-start))
                (+= stale 1))
              (if (and
                (< index old.len)
                (string.eq (& (array-ref old.slots index)) (& identity)))
                (begin
                  (+= matched 1)
                  (+= index 1)
                  (set! old-start (next-group-start old index old-start))
                  (strings.push-ref!
                    (&mut reports)
                    (cat.str-cat "matched-debt " line)))
                (begin
                  (+= fresh 1)
                  (when (= rank 2) (set! failed true))
                  (strings.push-ref! (&mut reports) (cat.str-cat "new " line))))]))
        (when
          (= rank 3)
          (set! failed true)
          (when
            generate
            (strings.push-ref!
              (&mut reports)
              (cat.str-cat "forbid " (row (& identity) occurrence)))))
        (set! previous identity)))
    (while (< index old.len)
      (strings.push-ref!
        (&mut reports)
        (cat.str-cat
          "stale "
          (row (& (array-ref old.slots index)) (- index old-start))))
      (+= index 1)
      (set! old-start (next-group-start old index old-start))
      (+= stale 1))
    (Ok
      (Outcome
        (text_buf.render out)
        reports
        fresh
        matched
        stale
        current.ambiguous
        (or failed (and strict (> stale 0)))))))