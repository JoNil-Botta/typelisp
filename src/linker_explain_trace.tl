;; Machine trace of a static link's decision ledger: `link-trace-v1` NDJSON,
;; one JSON object per line, each with a dense `seq`. The same committed
;; records the human rendering reads, in the same order: a header, the inputs,
;; the archive and symbol decisions in commit order, every section's GC
;; outcome in input order, then a footer of counters and the link status.
;; Subjects are dense input and section indexes, archive basenames and member
;; ordinals; no paths, addresses, or map order, so repeated links write the
;; same bytes. A byte that is not part of valid UTF-8 is written as `\u00XX`,
;; so every line is valid JSON. Body records stop at the event or byte limit; the footer then
;; says how many were omitted and is always written.
(import linker_explain as explain)
(import linker_gc_core as gc)
(import linker_static_graph as graph)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.json)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.text_buf as text)
(import stdlib.str_cat_runtime as cat)

(define schema : String
  "link-trace-v1")

(defstruct Limits
  (events i64)
  (bytes i64))

(define (default-limits) : Limits
  (Limits 1048576 268435456))

;; A finished trace and how many body records the limits left out.
(defstruct Trace
  (text String)
  (omitted i64))

(defstruct Budget
  (limits Limits)
  (seq i64)
  (bytes i64)
  (omitted i64))

(define hex-digits : String
  "0123456789abcdef")

;; `\u00XX` for one byte outside valid UTF-8.
(define (escaped-byte [value : (& str)] [at : i64]) : String
  (let
    [byte : i64 (bit-and (cast (string.char-at value at) : i64) 255)]
    (cat.str-cat
      "\\u00"
      (string.substring (& hex-digits) (shr byte 4) 1)
      (string.substring (& hex-digits) (bit-and byte 15) 1))))

;; JSON string content: valid UTF-8 runs are escaped as JSON text and each
;; byte outside them as `\u00XX`.
(define (json-content [value : (& str)]) : String
  (match (utf8.validate value)
    [(Valid) (json.escape-string value)]
    [(Invalid _)
      (let
        [out : text.TextBuf (text.empty)]
        [length : i64 (string.string-length value)]
        [start : i64 0]
        [index : i64 0]
        (while (< index length)
          (match (utf8.decode-at value index)
            [(Scalar _ next) (set! index next)]
            [(Error _)
              (text.append!
                out
                (json.escape-string
                  (& (string.substring value start (- index start)))))
              (text.append! out (escaped-byte value index))
              (+= index 1)
              (set! start index)]
            [(End) (set! index length)]))
        (text.append!
          out
          (json.escape-string
            (& (string.substring value start (- length start)))))
        (text.render out))]))

(define (quoted [value : (& str)]) : String
  (cat.str-cat "\"" (json-content value) "\""))

(define (text-field [key : (& str)] [value : (& str)]) : String
  (cat.str-cat ",\"" (string.copy key) "\":" (quoted value)))

(define (int-field [key : (& str)] [value : i64]) : String
  (cat.str-cat ",\"" (string.copy key) "\":" (string.int->string value)))

;; Append one record. A body record is written only while every earlier one
;; was and both limits hold; a footer record always is.
(define (put!
  [b : (&mut Budget)]
  [out : text.TextBuf]
  [fields : String]
  [footer? : bool]) : text.TextBuf
  (let
    [line : String
      (cat.str-cat "{\"seq\":" (string.int->string b.seq) fields "}\n")]
    [size : i64 (string.string-length (& line))]
    (if (or
      footer?
      (and
        (= b.omitted 0)
        (< b.seq b.limits.events)
        (<= (+ b.bytes size) b.limits.bytes)))
      (begin
        (set! (deref b).seq (+ b.seq 1))
        (set! (deref b).bytes (+ b.bytes size))
        (text.append out line))
      (begin
        (set! (deref b).omitted (+ b.omitted 1))
        out))))

(define (gc-reason [id : i64]) : String
  (cond
    [(= id (gc.root-id (gc.Entry))) "gc/root/entry"]
    [(= id (gc.root-id (gc.Forced))) "gc/root/forced"]
    [(= id (gc.root-id (gc.Exported))) "gc/root/exported"]
    [(= id (gc.root-id (gc.InitArray))) "gc/root/init-array"]
    [(= id (gc.root-id (gc.Tls))) "gc/root/tls"]
    [(= id (gc.root-id (gc.TlsCallback))) "gc/root/tls-callback"]
    [(= id (gc.root-id (gc.TargetRuntime))) "gc/root/target-runtime"]
    [(= id (gc.root-id (gc.RetainAll))) "gc/root/gc-disabled"]
    [(= id (gc.root-id (gc.Retain))) "gc/root/retain"]
    [(= id (gc.edge-id (gc.Relocation))) "gc/edge/relocation"]
    [(= id (gc.edge-id (gc.GroupMember))) "gc/edge/group-member"]
    [(= id (gc.edge-id (gc.Associative))) "gc/edge/associative"]
    [(= id (gc.edge-id (gc.UnwindFde))) "gc/edge/unwind-fde"]
    [(= id (gc.edge-id (gc.UnwindCie))) "gc/edge/unwind-cie"]
    [(= id (gc.edge-id (gc.DebugDependency))) "gc/edge/debug-owner"]
    [(= id (gc.discard-id (gc.GroupLoser))) "gc/discard/group-loser"]
    [(= id (gc.discard-id (gc.ComdatLoser))) "gc/discard/comdat-loser"]
    [(= id (gc.discard-id (gc.NotAllocated))) "gc/discard/not-allocated"]
    [(= id gc.folded-id) "gc/folded"]
    [(= id gc.merged-id) "gc/merged"]
    [else "gc/none"]))

(define (outcome-name [outcome : i64]) : String
  (cond
    [(= outcome gc.live) "live"]
    [(= outcome gc.retained) "retained"]
    [(= outcome gc.discarded) "discarded"]
    [(= outcome gc.folded) "folded"]
    [else "unreached"]))

;; `Invariant` is the graph's default kind: no decision site classified the
;; failure.
(define (failure-name [kind : (& graph.FailureKind)]) : String
  (match kind
    [(Invariant) "unclassified"]
    [(Capacity) "limit"]
    [(UndefinedSymbol) "undefined-symbol"]
    [(DuplicateSymbol) "duplicate-symbol"]
    [(OutputWrite) "output-write"]))

(define (section-field [key : (& str)] [section : i64]) : String
  (if (< section 0)
    ""
    (int-field key section)))

(define (input-fields [l : (& explain.Ledger)] [input : i64]) : String
  (let
    [i : explain.Input (array-ref l.inputs.slots input)]
    (cat.str-cat
      ",\"kind\":\"input\""
      (int-field "input" input)
      (text-field "label" (& (explain.input-label l input)))
      (int-field "first_section" i.first)
      ;; An input a failure interrupted has no end.
      (section-field "past_section" i.past))))

(define (decision-fields [l : (& explain.Ledger)] [r : (& explain.Record)]) : String
  (let
    [name : String (string.copy (& (array-ref l.names.slots r.name)))]
    [code : i64 r.code]
    (cat.str-cat
      ",\"kind\":\"decision\""
      (text-field "reason" (& (explain.code-name code)))
      (cond
        [(explain.member-code? code)
          (let
            [input : i64 (explain.member-input l r.a r.b)]
            (cat.str-cat
              (text-field "symbol" (& name))
              (text-field
                "archive"
                (& (fs.basename (& (array-ref l.files.slots r.a)))))
              (int-field "member" r.b)
              (section-field "input" input)))]
        [(= code explain.link-limit)
          (cat.str-cat
            (text-field "message" (& name))
            (if (< r.a 0)
              ""
              (text-field
                "archive"
                (& (fs.basename (& (array-ref l.files.slots r.a))))))
            (section-field "member" r.b))]
        [(= code explain.symbol-duplicate)
          (cat.str-cat
            (text-field "symbol" (& name))
            (section-field "first" r.a)
            (section-field "again" r.b))]
        [(or (= code explain.symbol-builtin) (= code explain.symbol-unresolved))
          (cat.str-cat
            (text-field "symbol" (& name))
            (section-field "referenced_from" r.a))]
        [else
          (cat.str-cat
            (text-field "symbol" (& name))
            (section-field "winner" r.a)
            (section-field "loser" r.b))]))))

(define (section-fields [g : (& graph.Graph)] [section : i64]) : String
  (let
    [node : i64 (graph.node g section)]
    [outcome : i64 (gc.outcome (& g.gc) node)]
    [from : i64 (gc.witness (& g.gc) node)]
    (cat.str-cat
      ",\"kind\":\"section\""
      (int-field "section" section)
      (text-field "name" (& (array-ref g.sections.slots section).name))
      (section-field "input" (explain.input-of (& g.explain) section))
      (text-field "outcome" (& (outcome-name outcome)))
      (text-field "reason" (& (gc-reason (gc.reason (& g.gc) node))))
      (cond
        [(or (< from 0) (= outcome gc.unreached) (= outcome gc.discarded)) ""]
        [(= (gc.kind (& g.gc) from) gc.record) ",\"witness\":\"unwind-record\""]
        [else (int-field "witness_section" (gc.subject (& g.gc) from))]))))

(define (counter-fields [g : (& graph.Graph)] [b : (& Budget)]) : String
  (let
    [out : text.TextBuf (text.empty)]
    [counts : (Array i64 6) (make-array i64 6)]
    (text.append! out ",\"kind\":\"counters\"")
    (for [code (iterator.range 0 explain.code-count)]
      (text.append!
        out
        (int-field
          (& (explain.code-name code))
          (explain.count (& g.explain) code))))
    (text.append! out (int-field "inputs" g.explain.inputs.len))
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [node : i64 (graph.node g i)]
        [slot : i64
          (if (= (gc.reason (& g.gc) node) (gc.discard-id (gc.NotAllocated)))
            5
            (gc.outcome (& g.gc) node))]
        (set! (array-ref counts slot) (+ (array-ref counts slot) 1))))
    (text.append! out (int-field "sections/live" (array-ref counts gc.live)))
    (text.append!
      out
      (int-field "sections/retained" (array-ref counts gc.retained)))
    (text.append!
      out
      (int-field "sections/unreached" (array-ref counts gc.unreached)))
    (text.append!
      out
      (int-field "sections/discarded" (array-ref counts gc.discarded)))
    (text.append!
      out
      (int-field "sections/folded" (array-ref counts gc.folded)))
    (text.append! out (int-field "sections/not-allocated" (array-ref counts 5)))
    (text.append! out (int-field "trace/records" b.seq))
    (text.append! out (int-field "trace/bytes" b.bytes))
    (text.append! out (int-field "trace/omitted" b.omitted))
    (text.render out)))

;; The trace of the link `g` recorded while explaining; `ok?` is whether the
;; link succeeded. `target` names the linker, such as "elf-x86_64".
(define (encode
  [g : (& graph.Graph)]
  [target : (& str)]
  [ok? : bool]
  [limits : Limits]) : Trace
  (let
    [b : Budget (Budget limits 0 0 0)]
    [out : text.TextBuf (text.empty)]
    (set!
      out
      (put!
        (&mut b)
        out
        (cat.str-cat
          ",\"kind\":\"header\""
          (text-field "schema" (& schema))
          (text-field "target" target)
          (int-field "max_events" limits.events)
          (int-field "max_bytes" limits.bytes))
        true))
    (for [i (iterator.range 0 g.explain.inputs.len)]
      (set! out (put! (&mut b) out (input-fields (& g.explain) i) false)))
    (for [i (iterator.range 0 g.explain.records.len)]
      (set!
        out
        (put!
          (&mut b)
          out
          (decision-fields
            (& g.explain)
            (& (array-ref g.explain.records.slots i)))
          false)))
    (for [i (iterator.range 0 g.sections.len)]
      (set! out (put! (&mut b) out (section-fields g i) false)))
    (when
      (> b.omitted 0)
      (set!
        out
        (put!
          (&mut b)
          out
          (cat.str-cat
            ",\"kind\":\"truncated\""
            (int-field "observed" (+ (- b.seq 1) b.omitted))
            (int-field "omitted" b.omitted))
          true)))
    (set! out (put! (&mut b) out (counter-fields g (& b)) true))
    (set!
      out
      (put!
        (&mut b)
        out
        (if ok?
          ",\"kind\":\"status\",\"status\":\"success\""
          (cat.str-cat
            ",\"kind\":\"status\",\"status\":\"failed\""
            (text-field "failure" (& (failure-name (& g.failure))))))
        true))
    (Trace (text.render out) b.omitted)))

;; A traced link's trace and, when the trace limits failed an otherwise
;; successful link, why; "" otherwise.
(defstruct Finished
  (trace Trace)
  (failure String))

;; Trace the link `g`, whose own status is `ok?`. A link whose trace omits
;; records fails: the limit is counted and the trace re-encoded as failed.
;; Counting adds no record, so the message and the trace's `truncated` and
;; `trace/omitted` report the same number.
(define (finish!
  [g : (&mut graph.Graph)]
  [target : (& str)]
  [ok? : bool]
  [limits : Limits]) : Finished
  (let
    [first : Trace (encode g target ok? limits)]
    (if (or (not ok?) (= first.omitted 0))
      (Finished first "")
      (let
        [message : String
          (cat.str-cat
            "link trace limit: "
            (string.int->string first.omitted)
            " records omitted")]
        (explain.count! (&mut g.explain) explain.link-limit)
        (graph.fail! g (graph.FailureKind.Capacity) (string.copy (& message)))
        (Finished (encode g target false limits) message)))))

;; The sibling `path` is staged in by process `pid`. The pid keeps links that
;; share an output path from sharing a staging file; one process writes each
;; of its outputs whole before the next.
(define (staging-path [path : (& str)] [pid : i64]) : String
  (cat.str-cat (string.copy path) "." (string.int->string pid) ".partial"))

;; A failed write or move removes what it staged, as far as it can, and
;; reports the original error.
(define (abandon [staged : (& str)] [error : io.IoError]) : graph.Status
  (match (fs.try-remove-file staged)
    [(OkIoUnit) unit]
    [(ErrIoUnit _) unit])
  (Err (io.error-message error)))

;; Write `contents` to this process's staging sibling and move it over `path`,
;; so `path` only ever holds a whole file. A failure leaves no staging file.
(define (write-whole [path : (& str)] [contents : (& str)]) : graph.Status
  (let
    [staged : String (staging-path path (fs.process-id))]
    (match (io.try-write-file (& staged) (byte_buf.str-as-bytes contents))
      [(ErrIoUnit error) (return (abandon (& staged) error))]
      [(OkIoUnit) unit])
    (match (fs.try-atomic-replace (& staged) path)
      [(ErrIoUnit error) (abandon (& staged) error)]
      [(OkIoUnit) (Ok)])))