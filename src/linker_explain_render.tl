;; Human rendering of a static link's decision ledger. The text is a pure view
;; of committed records and the GC outcomes in input order: no map order,
;; addresses, or host state, so repeated links render identical bytes. Each
;; part is capped at `max-rows` rows and reports how many it omitted.
;; Unallocated sections (symbol tables, relocations) are counted, not listed.
(import linker_explain as explain)
(import linker_gc_core as gc)
(import linker_static_graph as graph)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.text_buf as text)
(import stdlib.str_cat_runtime as cat)

(define default-max-rows : i64
  1024)

;; Witness chains stop after this many steps.
(define max-chain : i64
  8)

(define (reason-label [id : i64]) : String
  (cond
    [(= id (gc.root-id (gc.Entry))) "root: entry point"]
    [(= id (gc.root-id (gc.Forced))) "root: forced"]
    [(= id (gc.root-id (gc.Exported))) "root: exported symbol"]
    [(= id (gc.root-id (gc.InitArray))) "root: initializer"]
    [(= id (gc.root-id (gc.Tls))) "root: thread-local storage"]
    [(= id (gc.root-id (gc.TlsCallback))) "root: TLS callback"]
    [(= id (gc.root-id (gc.TargetRuntime))) "root: target runtime"]
    [(= id (gc.root-id (gc.RetainAll))) "root: section GC disabled"]
    [(= id (gc.root-id (gc.Retain))) "root: retained section"]
    [(= id (gc.edge-id (gc.Relocation))) "relocation"]
    [(= id (gc.edge-id (gc.GroupMember))) "group member"]
    [(= id (gc.edge-id (gc.Associative))) "associated section"]
    [(= id (gc.edge-id (gc.UnwindFde))) "unwind frame"]
    [(= id (gc.edge-id (gc.UnwindCie))) "unwind CIE"]
    [(= id (gc.edge-id (gc.DebugDependency))) "debug owner"]
    [(= id (gc.discard-id (gc.GroupLoser))) "section group loser"]
    [(= id (gc.discard-id (gc.ComdatLoser))) "COMDAT selection loser"]
    [(= id (gc.discard-id (gc.NotAllocated))) "not allocated"]
    [(= id gc.folded-id) "identical code"]
    [(= id gc.merged-id) "merged contents"]
    [else "no reason recorded"]))

(define (section-label [g : (& graph.Graph)] [section : i64]) : String
  (if (< section 0)
    "an absolute definition"
    (cat.str-cat
      (if (string.eq (& (array-ref g.sections.slots section).name) "")
        "(unnamed)"
        (string.copy (& (array-ref g.sections.slots section).name)))
      " in "
      (explain.section-input-label (& g.explain) section))))

(define (node-label [g : (& graph.Graph)] [node : i64]) : String
  (if (= (gc.kind (& g.gc) node) gc.record)
    "an unwind record"
    (section-label g (gc.subject (& g.gc) node))))

;; Why a live node is live: its witness chain back to a root, bounded.
(define (chain [g : (& graph.Graph)] [start : i64]) : String
  (let
    [out : text.TextBuf (text.empty)]
    [node : i64 start]
    [steps : i64 0]
    (while (>= node 0)
      (let
        [why : i64 (gc.reason (& g.gc) node)]
        [from : i64 (gc.witness (& g.gc) node)]
        (when (> steps 0) (text.append! out " <- "))
        (when (>= steps max-chain) (text.append! out "...") (break))
        (text.append! out (reason-label why))
        (when
          (>= from 0)
          (text.append! out " from ")
          (text.append! out (node-label g from)))
        (+= steps 1)
        (set! node from)))
    (text.render out)))

(define (unallocated? [g : (& graph.Graph)] [section : i64]) : bool
  (=
    (gc.reason (& g.gc) (graph.node g section))
    (gc.discard-id (gc.NotAllocated))))

(define (outcome-label [outcome : i64]) : String
  (cond
    [(= outcome gc.live) "live"]
    [(= outcome gc.retained) "retained"]
    [(= outcome gc.discarded) "discarded"]
    [(= outcome gc.folded) "folded"]
    [else "unreached"]))

(define (section-row [g : (& graph.Graph)] [section : i64]) : String
  (let
    [node : i64 (graph.node g section)]
    [outcome : i64 (gc.outcome (& g.gc) node)]
    (cat.str-cat
      "  "
      (outcome-label outcome)
      " "
      (section-label g section)
      (cond
        [(= outcome gc.unreached) ""]
        [(= outcome gc.discarded)
          (cat.str-cat ": " (reason-label (gc.reason (& g.gc) node)))]
        [(= outcome gc.folded)
          (cat.str-cat
            (if (= (gc.reason (& g.gc) node) gc.merged-id)
              ": merged into "
              ": identical to ")
            (node-label g (gc.witness (& g.gc) node)))]
        [else (cat.str-cat ": " (chain g node))]))))

(define (symbol-row
  [g : (& graph.Graph)]
  [l : (& explain.Ledger)]
  [r : (& explain.Record)]) : String
  (let
    [code : i64 r.code]
    (cat.str-cat
      "  `"
      (string.copy (& (array-ref l.names.slots r.name)))
      "`: "
      (cond
        [(= code explain.symbol-overrides)
          (cat.str-cat
            "definition in "
            (explain.section-input-label l r.a)
            " overrides a weak or common definition in "
            (explain.section-input-label l r.b))]
        [(= code explain.symbol-kept)
          (cat.str-cat
            "definition in "
            (explain.section-input-label l r.a)
            " kept over a later weak or common definition in "
            (explain.section-input-label l r.b))]
        [(= code explain.symbol-common-merged)
          (cat.str-cat
            "common definition in "
            (explain.section-input-label l r.b)
            " merged into "
            (explain.section-input-label l r.a))]
        [(= code explain.symbol-duplicate)
          (cat.str-cat
            "duplicate strong definition in "
            (explain.section-input-label l r.b)
            "; first defined in "
            (explain.section-input-label l r.a))]
        [(= code explain.symbol-comdat-loser)
          (cat.str-cat
            "COMDAT selection keeps "
            (section-label g r.a)
            " and discards "
            (section-label g r.b))]
        [(= code explain.symbol-group-loser)
          (cat.str-cat
            "section group keeps the first definition and discards the copy in "
            (explain.section-input-label l r.b))]
        [(= code explain.symbol-builtin)
          (cat.str-cat
            "resolved by a built-in import for "
            (section-label g r.a))]
        [else
          (cat.str-cat "unresolved, referenced from " (section-label g r.a))]))))

(define (member-row [l : (& explain.Ledger)] [r : (& explain.Record)]) : String
  (cat.str-cat
    "  "
    (let
      [input : i64 (explain.member-input l r.a r.b)]
      (if (< input 0)
        (explain.member-label l r.a r.b -1)
        (explain.input-label l input)))
    " for `"
    (string.copy (& (array-ref l.names.slots r.name)))
    "`: "
    (explain.member-reason r.code)))

(define (omitted [count : i64] [shown : i64]) : String
  (if (> count shown)
    (cat.str-cat
      "  ... "
      (string.int->string (- count shown))
      " more omitted\n")
    ""))

(define (render [g : (& graph.Graph)] [max-rows : i64]) : String
  (render-ledger g (& g.explain) max-rows))

(define (render-ledger
  [g : (& graph.Graph)]
  [l : (& explain.Ledger)]
  [max-rows : i64]) : String
  (let
    [out : text.TextBuf (text.empty)]
    ;; Totals come from the counters, so they match a plain link's.
    [loaded : i64 (explain.count l explain.member-loaded)]
    [members : i64 (explain.count-range l 0 explain.symbol-overrides)]
    [symbols : i64
      (explain.count-range l explain.symbol-overrides explain.link-limit)]
    [limits : i64 (explain.count l explain.link-limit)]
    [shown : i64 0]
    (text.append! out "link explanation v1\n")
    (text.append! out "archive members: considered ")
    (text.append! out (string.int->string members))
    (text.append! out ", loaded ")
    (text.append! out (string.int->string loaded))
    (text.append! out ", skipped ")
    (text.append! out (string.int->string (- members loaded)))
    (text.append! out "\n")
    (for [i (iterator.range 0 l.records.len)]
      (let
        [r : explain.Record (array-ref l.records.slots i)]
        (when
          (and (explain.member-code? r.code) (< shown max-rows))
          (text.append! out (member-row l (& r)))
          (text.append! out "\n")
          (+= shown 1))))
    (text.append! out (omitted members shown))
    (set! shown 0)
    (text.append! out "symbol decisions: ")
    (text.append! out (string.int->string symbols))
    (text.append! out "\n")
    (for [i (iterator.range 0 l.records.len)]
      (let
        [r : explain.Record (array-ref l.records.slots i)]
        (when
          (and (explain.symbol-code? r.code) (< shown max-rows))
          (text.append! out (symbol-row g l (& r)))
          (text.append! out "\n")
          (+= shown 1))))
    (text.append! out (omitted symbols shown))
    (set! shown 0)
    ;; Only a link a limit stopped has this part.
    (when
      (> limits 0)
      (text.append! out "limits reached: ")
      (text.append! out (string.int->string limits))
      (text.append! out "\n")
      (for [i (iterator.range 0 l.records.len)]
        (let
          [r : explain.Record (array-ref l.records.slots i)]
          (when
            (and (= r.code explain.link-limit) (< shown max-rows))
            (text.append! out "  ")
            (unless
              (< r.a 0)
              (text.append! out (explain.limit-subject l (& r)))
              (text.append! out ": "))
            (text.append!
              out
              (string.copy (& (array-ref l.names.slots r.name))))
            (text.append! out "\n")
            (+= shown 1))))
      (text.append! out (omitted limits shown))
      (set! shown 0))
    (let
      [counts : (Array i64 5) (make-array i64 5)]
      [unallocated : i64 0]
      (for [i (iterator.range 0 g.sections.len)]
        (let
          [outcome : i64 (gc.outcome (& g.gc) (graph.node g i))]
          (if (unallocated? g i)
            (+= unallocated 1)
            (set! (array-ref counts outcome) (+ (array-ref counts outcome) 1)))))
      (text.append! out "sections: live ")
      (text.append! out (string.int->string (array-ref counts gc.live)))
      (text.append! out ", retained ")
      (text.append! out (string.int->string (array-ref counts gc.retained)))
      (text.append! out ", unreached ")
      (text.append! out (string.int->string (array-ref counts gc.unreached)))
      (text.append! out ", discarded ")
      (text.append! out (string.int->string (array-ref counts gc.discarded)))
      (text.append! out ", folded ")
      (text.append! out (string.int->string (array-ref counts gc.folded)))
      (text.append! out ", not allocated ")
      (text.append! out (string.int->string unallocated))
      (text.append! out "\n")
      (for [i (iterator.range 0 g.sections.len)]
        (when
          (and (< shown max-rows) (not (unallocated? g i)))
          (text.append! out (section-row g i))
          (text.append! out "\n")
          (+= shown 1)))
      (text.append! out (omitted (- g.sections.len unallocated) shown)))
    (text.render out)))