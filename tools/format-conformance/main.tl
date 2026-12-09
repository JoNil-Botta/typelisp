(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as strings)

(define manifest-header : String
  "case-id\tfeature-id\tkind\towner-issue\tsource-fixture\texpected-fixture\tdestination\troute\tplatform\tallocation-class\tstatus\tnon-equivalence")
(define matrix-header : String
  "| Feature ID | Rust 1.98.0 | TypeLisp behavior | Owner | Case ID | Destination | Route | Platform | Allocation class | Status | Non-equivalence |")
(define matrix-divider : String
  "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
(define coverage-header : String
  "| Area | Rust 1.98.0 production | Status | Evidence |")
(define coverage-divider : String
  "| --- | --- | --- | --- |")

(define (reject [message : String] [detail : (& str)]) : unit
  (io.eprintln "format-conformance inventory: {}:" message)
  (io.print-error detail)
  (io.print-error "\n")
  (io.platform-exit 1))

(define (read-text [path : (& str)]) : String
  (match (io.try-read-file path)
    [(io.OkIoBytes bytes) (byte_buf.to-string bytes)]
    [(io.ErrIoBytes _)
      (reject "cannot read" path)
      ""]))

(define (prefix? [text : (& str)] [start : (& str)]) : bool
  (let
    [len (string.string-length start)]
    (and
      (>= (string.string-length text) len)
      (string.eq (string.slice-view text 0 len) start))))

(define (parts [text : (& str)] [separator : u8]) : strings.Vec
  (let
    [out (strings.new)]
    [len (string.string-length text)]
    [start : i64 0]
    (for [i (iterator.range 0 len)]
      (when
        (= (cast (string.char-at text i) : u8) separator)
        (strings.push-ref! (&mut out) (string.slice text start (- i start)))
        (set! start (+ i 1))))
    (strings.push-ref! (&mut out) (string.slice text start (- len start)))
    out))

(define (field [fields : (& strings.Vec)] [index : i64]) : String
  (strings.get fields index ""))

(define (digit? [ch : char]) : bool
  (and (>= ch '0') (<= ch '9')))

(define (feature-id? [text : (& str)]) : bool
  (let
    [len (string.string-length text)]
    (and
      (> len 0)
      (not (= (string.char-at text 0) '-'))
      (not (= (string.char-at text (- len 1)) '-'))
      (not (string.contains text "--"))
      (all? [i (iterator.range 0 len)]
        (let
          [ch (string.char-at text i)]
          (or (and (>= ch 'a') (<= ch 'z')) (digit? ch) (= ch '-')))))))

(define (issue-id? [text : (& str)]) : bool
  (let
    [len (string.string-length text)]
    (and
      (> len 1)
      (= (string.char-at text 0) '#')
      (not (= (string.char-at text 1) '0'))
      (all? [i (iterator.range 1 len)]
        (digit? (string.char-at text i))))))

(define (manifest-row! [fields : (& strings.Vec)] [line : (& str)]) : unit
  (unless
    (= (strings.len fields) 12)
    (reject "manifest row needs 12 fields" line))
  (let
    [case-id (field fields 0)]
    [feature (field fields 1)]
    [kind (field fields 2)]
    [owner (field fields 3)]
    [source (field fields 4)]
    [expected (field fields 5)]
    [destination (field fields 6)]
    [allocation (field fields 9)]
    [status (field fields 10)]
    [rationale (field fields 11)]
    [package? (string.eq (field fields 7) "source-check+installed-release")]
    [failure? (string.eq kind "compile-fail")]
    [property? (string.eq kind "property")]
    [dir
      (cond
        [failure? "tests/diagnostics/format/"]
        [property? "tests/format_conformance/property/"]
        [else "tests/format_conformance/runtime/"])]
    [canonical-id (str_cat.str-cat "format-conformance-" feature)]
    [source-extension
      (if property?
        ".in"
        ".tl")]
    [canonical-source (str_cat.str-cat dir feature source-extension)]
    [canonical-expected (str_cat.str-cat dir feature ".expected")]
    (unless
      (and
        (feature-id? feature)
        (string.eq case-id canonical-id)
        (issue-id? owner))
      (reject "invalid case, feature or owner ID" line))
    (unless
      (or failure? property? (string.eq kind "runtime-success"))
      (reject "unsupported kind" line))
    (unless
      (and
        (string.eq source canonical-source)
        (string.eq expected canonical-expected))
      (reject "noncanonical fixture path" line))
    (unless
      (and
        (or
          (string.eq (field fields 7) "source+embedded")
          (and package? (string.eq kind "runtime-success")))
        (string.eq (field fields 8) "portable"))
      (reject "unsupported route or platform" line))
    (unless
      (cond
        [package?
          (and
            (string.eq destination "String+Arguments+writer+stdout+stderr")
            (string.eq allocation "plan-and-string-and-writer"))]
        [failure?
          (and (string.eq destination "none") (string.eq allocation "none"))]
        [else
          (or
            (and
              (string.eq destination "String")
              (string.eq allocation "string-materialization"))
            (and
              (not property?)
              (string.eq destination "Arguments-replay")
              (string.eq allocation "plan-and-string"))
            (and
              (not property?)
              (or
                (string.eq destination "caller-writer")
                (string.eq destination "stdout")
                (string.eq destination "stderr"))
              (or
                (string.eq allocation "direct-sink")
                (string.eq allocation "plan-and-direct-sink"))))])
      (reject "unsupported destination or allocation class for this kind" line))
    (unless
      (or
        (and (string.eq status "green") (string.eq rationale "-"))
        (and
          (string.eq status "approved-difference")
          (not (string.eq rationale "-"))
          (> (string.string-length (string.trim rationale)) 0)))
      (reject "invalid status or missing non-equivalence rationale" line))))

(define (matrix-field [fields : (& strings.Vec)] [index : i64]) : String
  (string.trim (field fields index)))

(define (pinned-rust? [reference : (& str)]) : bool
  (let
    [prefix : String "[Rust](https://doc.rust-lang.org/1.98.0/std/"]
    [path-start (string.string-length (& prefix))]
    [end (- (string.string-length reference) 1)]
    (and
      (prefix? reference (& prefix))
      (> end path-start)
      (= (string.char-at reference end) ')')
      (let
        [hash (string.index-of-byte reference path-start 35)]
        (and
          (> hash path-start)
          (< (+ hash 1) end)
          (= (string.index-of-byte reference (+ hash 1) 35) -1)))
      (all? [i (iterator.range path-start end)]
        (let
          [ch (string.char-at reference i)]
          (or
            (and (>= ch 'a') (<= ch 'z'))
            (and (>= ch 'A') (<= ch 'Z'))
            (digit? ch)
            (string.contains-char "/-_.#%'" ch)))))))

(define (matrix-row!
  [matrix : (& strings.Vec)]
  [manifest : (& strings.Vec)]
  [line : (& str)]) : unit
  (unless
    (and
      (= (strings.len matrix) 13)
      (string.eq (field matrix 0) "")
      (string.eq (field matrix 12) ""))
    (reject "malformed matrix row" line))
  (unless
    (and
      (string.eq (matrix-field matrix 1) (field manifest 1))
      (pinned-rust? (matrix-field matrix 2))
      (> (string.string-length (matrix-field matrix 3)) 0)
      (string.eq (matrix-field matrix 4) (field manifest 3))
      (string.eq (matrix-field matrix 5) (field manifest 0))
      (string.eq (matrix-field matrix 6) (field manifest 6))
      (string.eq (matrix-field matrix 7) (field manifest 7))
      (string.eq (matrix-field matrix 8) (field manifest 8))
      (string.eq (matrix-field matrix 9) (field manifest 9))
      (string.eq (matrix-field matrix 10) (field manifest 10))
      (string.eq (matrix-field matrix 11) (field manifest 11)))
    (reject "matrix and manifest disagree or reference is incomplete" line)))

(define (feature-char? [ch : char]) : bool
  (or (and (>= ch 'a') (<= ch 'z')) (digit? ch) (= ch '-')))

(define (path-char? [ch : char]) : bool
  (or
    (feature-char? ch)
    (and (>= ch 'A') (<= ch 'Z'))
    (string.contains-char "_./" ch)))

;; Maximal runs of feature-ID bytes, or of path bytes when `path?` is set.
(define (words [text : (& str)] [path? : bool]) : strings.Vec
  (let
    [out (strings.new)]
    [len (string.string-length text)]
    [start : i64 -1]
    (for [i (iterator.range 0 (+ len 1))]
      (let
        [inside
          (cond
            [(>= i len) false]
            [path? (path-char? (string.char-at text i))]
            [else (feature-char? (string.char-at text i))])]
        (when (and inside (< start 0)) (set! start i))
        (when
          (and (not inside) (>= start 0))
          (strings.push-ref! (&mut out) (string.slice text start (- i start)))
          (set! start -1))))
    out))

(define (listed? [list : (& strings.Vec)] [text : (& str)]) : bool
  (any? [i (iterator.range 0 (strings.len list))]
    (string.eq (field list i) text)))

;; Whether `path` can be read from the working directory.
(define (readable? [path : (& str)]) : bool
  (match (io.try-read-file path)
    [(io.OkIoBytes _) true]
    [(io.ErrIoBytes _) false]))

;; Counts the `tests/...` and `stdlib/...` paths in the evidence; when `check?`
;; is set each one must exist.
(define (cited-files [evidence : (& str)] [line : (& str)] [check? : bool]) : i64
  (let
    [count : i64 0]
    [paths (words evidence true)]
    (for [i (iterator.range 0 (strings.len (& paths)))]
      (let
        [word (field (& paths) i)]
        [len (string.string-length (& word))]
        [path
          (if (= (string.char-at (& word) (- len 1)) '.')
            (string.slice (& word) 0 (- len 1))
            word)]
        (when
          (or (prefix? (& path) "tests/") (prefix? (& path) "stdlib/"))
          (unless
            (or (not check?) (readable? (& path)))
            (reject "coverage row cites a missing file" line))
          (set! count (+ count 1)))))
    count))

;; A gap or divergence starts with exactly one owner issue, which is never
;; this matrix's own tracker #6651.
(define (owner-first? [evidence : (& str)]) : bool
  (let
    [len (string.string-length evidence)]
    [end : i64 1]
    (while (and (< end len) (digit? (string.char-at evidence end)))
      (set! end (+ end 1)))
    (and
      (issue-id? (string.slice-view evidence 0 end))
      (not (string.eq (string.slice-view evidence 0 end) "#6651"))
      (or
        (= end len)
        (= (string.char-at evidence end) ';')
        (= (string.char-at evidence end) ':')))))

;; The coverage map is terminal: each row is checked by named feature IDs,
;; an adaptation or behavior evidenced by existing fixtures outside the
;; runner, or a gap/divergence owned by one issue. Every checked feature ID is
;; cited by some row.
(define (coverage! [lines : (& strings.Vec)] [features : (& strings.Vec)]) : unit
  (let
    [first : i64 -1]
    [cited (strings.new)]
    ;; Cited files must exist in a full checkout. The verifier's inventory
    ;; self-test copies only the conformance directories, so there cited paths
    ;; count by shape alone; the gate's run on the repository root checks them.
    [check? (readable? "stdlib/format.tl")]
    (for [i (iterator.range 0 (strings.len lines))]
      (when
        (string.eq (field lines i) coverage-header)
        (when
          (>= first 0)
          (reject "duplicate coverage map header" coverage-header))
        (set! first i)))
    (unless
      (and
        (>= first 0)
        (string.eq (field lines (+ first 1)) coverage-divider)
        (not (string.eq (field lines (+ first 2)) "")))
      (reject "missing coverage map header, divider or rows" coverage-header))
    (let
      [i : i64 (+ first 2)]
      (while (not (string.eq (field lines i) ""))
        (let
          [line (field lines i)]
          [cells (parts (& line) 124)]
          [status (matrix-field (& cells) 3)]
          [evidence (matrix-field (& cells) 4)]
          [checked?
            (or
              (string.eq (& status) "Checked")
              (string.eq (& status) "Checked, adaptation"))]
          [owned?
            (or
              (string.eq (& status) "Gap")
              (string.eq (& status) "Gap, adaptation")
              (string.eq (& status) "Divergence"))]
          [outside?
            (or
              (string.eq (& status) "Outside the runner")
              (string.eq (& status) "Adaptation, outside the runner"))]
          [files (cited-files (& evidence) (& line) check?)]
          (unless
            (and
              (= (strings.len (& cells)) 6)
              (string.eq (field (& cells) 0) "")
              (string.eq (field (& cells) 5) "")
              (> (string.string-length (& (matrix-field (& cells) 1))) 0)
              (> (string.string-length (& (matrix-field (& cells) 2))) 0)
              (> (string.string-length (& evidence)) 0))
            (reject "malformed coverage row" (& line)))
          (unless
            (or checked? owned? outside?)
            (reject "unknown coverage status" (& line)))
          (when
            checked?
            (let
              [semi (string.index-of-byte (& evidence) 0 59)]
              [head
                (if (< semi 0)
                  (string.copy (& evidence))
                  (string.slice (& evidence) 0 semi))]
              [ids (parts (& head) 44)]
              (for [j (iterator.range 0 (strings.len (& ids)))]
                (unless
                  (listed? features (& (string.trim (& (field (& ids) j)))))
                  (reject
                    "checked coverage row names an unknown feature ID"
                    (& line))))))
          (unless
            (or (not owned?) (owner-first? (& evidence)))
            (reject
              "gap or divergence row must name its one owner issue first"
              (& line)))
          (unless
            (or (not outside?) (> files 0))
            (reject
              "outside-the-runner row must cite an existing fixture"
              (& line)))
          (let
            [ids (words (& evidence) false)]
            (for [j (iterator.range 0 (strings.len (& ids)))]
              (strings.push-ref! (&mut cited) (field (& ids) j))))
          (set! i (+ i 1)))))
    (for [i (iterator.range 0 (strings.len features))]
      (unless
        (listed? (& cited) (& (field features i)))
        (reject
          "checked feature is missing from the coverage map"
          (& (field features i)))))))

(define (find-matrix [lines : (& strings.Vec)]) : i64
  (let
    [found : i64 -1]
    (for [i (iterator.range 0 (strings.len lines))]
      (when
        (string.eq (field lines i) matrix-header)
        (when (>= found 0) (reject "duplicate matrix header" matrix-header))
        (set! found i)))
    (unless
      (and
        (>= found 0)
        (< (+ found 2) (strings.len lines))
        (string.eq (field lines (+ found 1)) matrix-divider))
      (reject "missing matrix header or divider" matrix-header))
    (+ found 2)))

(define (id-before? [left : (& str)] [right : (& str)]) : bool
  (let
    [left-len (string.string-length left)]
    [right-len (string.string-length right)]
    [common
      (if (< left-len right-len)
        left-len
        right-len)]
    (for [i (iterator.range 0 common)]
      (let
        [a (string.char-at left i)]
        [b (string.char-at right i)]
        (when (!= a b) (return (< a b)))))
    (< left-len right-len)))

(define (verify [manifest-path : (& str)] [matrix-path : (& str)]) : i64
  (let
    [manifest (parts (read-text manifest-path) 10)]
    [matrix (parts (read-text matrix-path) 10)]
    [matrix-first (find-matrix (& matrix))]
    [count (- (strings.len (& manifest)) 3)]
    [count-line (str_cat.str-cat "# cases: " (string.int->string count))]
    (unless
      (and
        (> count 0)
        (string.eq (field (& manifest) 0) manifest-header)
        (string.eq (field (& manifest) 1) (& count-line))
        (string.eq (field (& manifest) (+ count 2)) "")
        (string.eq (field (& matrix) (- (strings.len (& matrix)) 1)) "")
        (= count (- (strings.len (& matrix)) (+ matrix-first 1))))
      (reject "invalid manifest header or stale case count" manifest-path))
    (let
      [previous : String ""]
      [features (strings.new)]
      (for [i (iterator.range 0 count)]
        (let
          [line (field (& manifest) (+ i 2))]
          [row (parts line 9)]
          [matrix-line (field (& matrix) (+ matrix-first i))]
          [matrix-row (parts matrix-line 124)]
          (manifest-row! (& row) line)
          (matrix-row! (& matrix-row) (& row) matrix-line)
          (unless
            (id-before? (& previous) (field (& row) 1))
            (reject "duplicate or out-of-order feature ID" line))
          (set! previous (string.copy (field (& row) 1)))
          (strings.push-ref! (&mut features) (field (& row) 1))))
      (coverage! (& matrix) (& features)))
    0))

(define (main) : i64
  (unless
    (= (io.arg-count) 3)
    (reject "expected a manifest and matrix path" ""))
  (verify (& (io.arg 1)) (& (io.arg 2))))