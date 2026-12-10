;; Windows DLL exports: the normalized export table (#7125) and the PE32+
;; export data directory (#7126).
;;
;; linker_pe_export_policy builds the table from package, `.def` and
;; `/EXPORT` sources. An export's `row` is the #7127 import-library record
;; (linker_coff_export_row `CoffExport`); its `target` is a local symbol or a
;; validated forwarder. `bind!` resolves local targets against the linked
;; graph.
;;
;; The directory is a synthetic `.rdata` contribution (as lld-link lays it
;; out): header, export address table, sorted name-pointer and parallel
;; ordinal tables, then the DLL name, public names and forwarder strings, so a
;; forwarder's address lies inside the data directory and a local one outside.
;; Every RVA in it is an ADDR32NB relocation, so the ordinary GC walk roots
;; and extracts export targets and relocation writes their final RVAs.
;; `image-exports` records what linker_pe_verify.export-table checks against
;; the finished image.
(import linker_coff_export_row as export_row)
(import linker_gc_core as gc)
(import linker_pe_input as input)
(import linker_static_graph as graph)
(import stdlib.clone)
(import stdlib.eq)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String core) as strings)
(import (vector.vector i64 core) as ints)

;; Unspecified tri-state and kind constraint.
(define unset : i64
  -1)
(define code-kind : i64
  0)
(define data-kind : i64
  1)
(define const-kind : i64
  2)

;; Origin kinds, in canonical origin order.
(define package-origin : i64
  0)
(define def-origin : i64
  1)
(define directive-origin : i64
  2)

;: Where a declaration came from. `section` is the `.drectve` section number
;: for a directive and 0 otherwise; `start`/`end` are byte offsets for `.def`
;: and directive origins, -1 for a package record.
(defstruct ExportOrigin
  (kind i64)
  (source String)
  (section i64)
  (start i64)
  (end i64)
  (line i64)
  (column i64))

(define (copy-origin [o : (& ExportOrigin)]) : ExportOrigin
  (ExportOrigin
    o.kind
    (string.copy (& o.source))
    o.section
    o.start
    o.end
    o.line
    o.column))

(import (vector.vector ExportOrigin core) as origin_vec)

;: A local symbol, or a forwarder to `dll` by `name` or by `ordinal` (the
;: other is "" or -1).
(defenum ExportTarget
  (Local String)
  (Forward String String i64))

;: `row.kind` is -1 for a local export until `bind!` resolves it.
(defstruct Export
  (row export_row.CoffExport)
  (target ExportTarget)
  (kind-constraint i64)
  (origins origin_vec.Vec))

(import (vector.vector Export core) as export_vec)

;: Exports ascending by ordinal. `section` and `symbol` are the graph section
;: holding the export directory and a local symbol at its start once
;: `attach!` has run, else -1.
(defstruct ExportTable
  (dll String)
  (exports export_vec.Vec)
  (section i64)
  (symbol i64))

(defenum ExportErrorKind
  (InvalidLimits)
  (TooManySources)
  (TooManyExports)
  (TooManyOrigins)
  (TooManyStrings)
  (InvalidName)
  (InvalidDirective)
  (Conflict)
  (DuplicateOrdinal)
  (OrdinalRange)
  (NonameWithoutOrdinal)
  (InvalidForwarder)
  (InvalidDll)
  (DllMismatch)
  (MissingDll)
  (MissingTarget)
  (AbsoluteTarget)
  (WrongKind)
  (OrdinalSpace))

(defstruct ExportDiagnostic
  (kind ExportErrorKind)
  (public String)
  (message String))

(import (vector.vector ExportDiagnostic core) as diag_vec)

;: An empty request: an executable, or no DLL at all.
(define (empty) : ExportTable
  (ExportTable "" (export_vec.new) -1 -1))

(define (kind-text [kind : i64]) : String
  (cond
    [(= kind code-kind) "code"]
    [(= kind data-kind) "data"]
    [(= kind const-kind) "const"]
    [else "unspecified"]))

(define (origin-text [o : (& ExportOrigin)]) : String
  (cond
    [(= o.kind directive-origin)
      (cat.str-cat
        (string.copy (& o.source))
        ": section "
        (string.int->string o.section)
        " .drectve bytes "
        (string.int->string o.start)
        ".."
        (string.int->string o.end))]
    [else
      (cat.str-cat
        (string.copy (& o.source))
        ":"
        (string.int->string o.line)
        ":"
        (string.int->string o.column)
        (if (= o.kind package-origin)
          " (package C ABI)"
          ""))]))

;; A sort key and the position it came from.
(defstruct Keyed
  (key String)
  (index i64))

(stdlib.clone.gen-clone Keyed)

(stdlib.eq.gen Keyed)

(import (vector.vector Keyed) as keyed_vec)
(import (sort.vec Keyed) as keyed_sort)

(define (keyed-less? [a : Keyed] [b : Keyed]) : bool
  (sort.string-less-borrowed? (& a.key) (& b.key)))

;; `[0, keys.len)` in stable order of unsigned key bytes.
(define (sorted-order [keys : (& k strings.Vec)]) : (__tl_dyn-array i64)
  (let
    [n keys.len]
    [v (keyed_vec.with-capacity n)]
    [order (__tl_make-array i64 n)]
    (for [i (iterator.range 0 n)]
      (keyed_vec.push-ref!
        (&mut v)
        (Keyed (string.copy (& (array-ref keys.slots i))) i)))
    (keyed_sort.sort! (&mut v) keyed-less?)
    (for [i (iterator.range 0 n)]
      (set! (array-ref order i) (array-ref v.slots i).index))
    order))

(define (diag [kind : ExportErrorKind] [public : (& str)] [message : String]) : ExportDiagnostic
  (ExportDiagnostic kind (string.copy public) message))

(define (forward-text [dll : (& str)] [name : (& str)] [ordinal : i64]) : String
  (if (< ordinal 0)
    (cat.str-cat (string.copy dll) "." (string.copy name))
    (cat.str-cat (string.copy dll) ".#" (string.int->string ordinal))))

(define (first-origin [e : (& Export)]) : String
  (origin-text (& (array-ref e.origins.slots 0))))

;: The import-library rows (#7127) of a bound table.
(define (rows [table : (& t ExportTable)]) : (__tl_dyn-array
    export_row.CoffExport)
  (let
    [out (__tl_make-array export_row.CoffExport table.exports.len)]
    (for [i (iterator.range 0 table.exports.len)]
      (let
        [r : (& t export_row.CoffExport)
          (& (array-ref table.exports.slots i).row)]
        (set!
          (array-ref out i)
          (export_row.CoffExport
            (string.copy (& r.public-name))
            (string.copy (& r.emitted-name))
            r.ordinal
            r.kind
            r.private))))
    out))

;; ---------------------------------------------------------------------------
;; Binding against the linked graph.
(define (local-message [e : (& Export)] [what : String]) : String
  (cat.str-cat
    "export `"
    (string.copy (& e.row.public-name))
    "` ("
    (first-origin e)
    "): "
    what))

(define (local-diag [e : (& Export)] [kind : ExportErrorKind] [what : String]) : ExportDiagnostic
  (diag kind (& e.row.public-name) (local-message e what)))

;: The first export whose local target has no definition, for a link that
;: failed while extracting it; "" when every target is defined.
(define (missing [g : (& graph.Graph)] [table : (& t ExportTable)]) : String
  (for [e (& table.exports)]
    (match (& e.target)
      [(Local name)
        (let
          [id (graph.global g name)]
          (when
            (or
              (< id 0)
              (= (array-ref g.symbols.slots id).section graph.undefined))
            (return
              (local-message
                e
                (cat.str-cat "target `" (string.copy name) "` is not defined")))))]
      [_ unit]))
  "")

(define (target-diag
  [e : (& Export)]
  [kind : ExportErrorKind]
  [what : (& str)]
  [name : (& str)]
  [problem : (& str)]) : ExportDiagnostic
  (local-diag
    e
    kind
    (cat.str-cat
      (string.copy what)
      "target `"
      (string.copy name)
      "` "
      (string.copy problem))))

(defenum ResultKind
  (Ok i64)
  (Err ExportDiagnostic))

(define (resolve-kind [g : (& graph.Graph)] [e : (& Export)]) : ResultKind
  (match (& e.target)
    [(Local name)
      (let
        [id (graph.global g name)]
        [section : i64
          (if (< id 0)
            graph.undefined
            (array-ref g.symbols.slots id).section)]
        [class : i64
          (if (< section 0)
            -1
            (array-ref g.sections.slots section).class)]
        [actual
          (if (= class input.code)
            code-kind
            data-kind)]
        (cond
          [(= section graph.absolute)
            (Err
              (target-diag e (AbsoluteTarget) "" name "is an absolute symbol"))]
          [(or (< section 0) (not (graph.live? g section)))
            (Err
              (target-diag
                e
                (MissingTarget)
                ""
                name
                "is not defined in a selected section"))]
          [(and (= e.kind-constraint code-kind) (!= actual code-kind))
            (Err (target-diag e (WrongKind) "code export " name "is data"))]
          [(and (> e.kind-constraint code-kind) (= actual code-kind))
            (Err (target-diag e (WrongKind) "data export " name "is code"))]
          [(and (= e.kind-constraint const-kind) (!= class input.rodata))
            (Err
              (target-diag
                e
                (WrongKind)
                "const export "
                name
                "is not read-only data"))]
          [(= e.kind-constraint const-kind) (Ok const-kind)]
          [else (Ok actual)]))]
    [_ (Ok e.row.kind)]))

;: Every diagnostic message, one per line.
(define (messages [diags : (& d diag_vec.Vec)]) : String
  (let
    [out ""]
    (for [i (iterator.range 0 diags.len)]
      (set!
        out
        (cat.str-cat
          out
          (if (> i 0)
            "\n"
            "")
          (string.copy (& (array-ref diags.slots i).message)))))
    out))

;: Resolve every local target through the graph's globals after selection and
;: GC, and fix its code/data/const kind. A target must be a live, defined,
;: non-absolute symbol; code goes in `.text`, data elsewhere, const data in a
;: read-only section. A missing target is an undefined-symbol link failure.
(define (bind! [g : (&mut graph.Graph)] [table : (&mut ExportTable)]) : graph.Status
  (let
    [diags (diag_vec.new)]
    [undefined false]
    (for [i (iterator.range 0 table.exports.len)]
      (match (resolve-kind g (& (array-ref table.exports.slots i)))
        [(Ok kind) (set! (array-ref table.exports.slots i).row.kind kind)]
        [(Err d)
          (match (& d.kind)
            [(MissingTarget) (set! undefined true)]
            [_ unit])
          (diag_vec.push-ref! (&mut diags) d)]))
    (cond
      [(= diags.len 0) (Ok)]
      [undefined
        (Err
          (graph.fail!
            g
            (graph.FailureKind.UndefinedSymbol)
            (messages (& diags))))]
      [else (Err (messages (& diags)))])))

;; ---------------------------------------------------------------------------
;; The export directory.
(defstruct Fixup
  (offset i64)
  (symbol String))

(import (vector.vector Fixup core) as fixup_vec)

;: The unrelocated directory: every RVA field holds its offset in the
;: directory (for a `self` fixup, `symbol` "") or 0 (for a local target).
;: Counts and byte totals feed the #7047 ledger.
(defstruct Directory
  (bytes (__tl_dyn-array u8))
  (fixups fixup_vec.Vec)
  (base i64)
  (slots i64)
  (names i64)
  (forwarders i64)
  (string-bytes i64))

(defenum ResultDirectory
  (:must-use)
  (Ok Directory)
  (Err String))

(define (no-directory) : Directory
  (Directory (__tl_make-array u8 0) (fixup_vec.new) 0 0 0 0 0))

(define max-directory-bytes : i64
  16777216)

(define (put-text!
  [out : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [text : (& str)]) : i64
  (for [i (iterator.range 0 (string.string-length text))]
    (set!
      (array-ref (deref out) (+ at i))
      (cast (string.string-ref text i) : u8)))
  (+ at (string.string-length text) 1))

;: Lay out the directory for a normalized table. Ordinals are unique and in
;: 1..65535 here; a table that breaks that is rejected, not repaired.
(define (serialize [table : (& t ExportTable)]) : ResultDirectory
  (let
    [n table.exports.len]
    [base : i64 65536]
    [last : i64 0]
    [names (strings.new)]
    [named (ints.new)]
    [string-bytes : i64 (+ (string.string-length (& table.dll)) 1)]
    [forwarders : i64 0]
    (when (= n 0) (return (Ok (no-directory))))
    (for [i (iterator.range 0 n)]
      (let
        [e : (& t Export) (& (array-ref table.exports.slots i))]
        [o e.row.ordinal]
        (when
          (or (< o 1) (> o 65535) (<= o last))
          (return
            (Err "export directory: ordinals must ascend within 1..65535")))
        (when (< o base) (set! base o))
        (set! last o)
        (when
          (> (string.string-length (& e.row.emitted-name)) 0)
          (strings.push-ref! (&mut names) (string.copy (& e.row.emitted-name)))
          (ints.push-ref! (&mut named) i)
          (+= string-bytes (+ (string.string-length (& e.row.emitted-name)) 1)))
        (match (& e.target)
          [(Forward dll name ordinal)
            (+= forwarders 1)
            (+=
              string-bytes
              (+ (string.string-length (& (forward-text dll name ordinal))) 1))]
          [_ unit])))
    (let
      [slots (+ (- last base) 1)]
      [eat : i64 40]
      [npt (+ eat (* 4 slots))]
      [ordinals (+ npt (* 4 names.len))]
      [strings-at (+ ordinals (* 2 names.len))]
      [size (* (/ (+ strings-at string-bytes 3) 4) 4)]
      (when
        (> size max-directory-bytes)
        (return (Err "export directory exceeds its size limit")))
      (let
        [out (__tl_make-array u8 size)]
        [fixups (fixup_vec.new)]
        [order (sorted-order (& names))]
        [at strings-at]
        (for [k (iterator.range 1 names.len)]
          (when
            (string.eq
              (& (array-ref names.slots (array-ref order k)))
              (& (array-ref names.slots (array-ref order (- k 1)))))
            (return (Err "export directory: duplicate public name"))))
        (le.set-u32! (&mut out) 12 at)
        (fixup_vec.push-ref! (&mut fixups) (Fixup 12 ""))
        (set! at (put-text! (&mut out) at (& table.dll)))
        (le.set-u32! (&mut out) 16 base)
        (le.set-u32! (&mut out) 20 slots)
        (le.set-u32! (&mut out) 24 names.len)
        (le.set-u32! (&mut out) 28 eat)
        (fixup_vec.push-ref! (&mut fixups) (Fixup 28 ""))
        (when
          (> names.len 0)
          (le.set-u32! (&mut out) 32 npt)
          (fixup_vec.push-ref! (&mut fixups) (Fixup 32 ""))
          (le.set-u32! (&mut out) 36 ordinals)
          (fixup_vec.push-ref! (&mut fixups) (Fixup 36 "")))
        (for [k (iterator.range 0 names.len)]
          (let
            [i (array-ref named.slots (array-ref order k))]
            [e : (& t Export) (& (array-ref table.exports.slots i))]
            (le.set-u32! (&mut out) (+ npt (* 4 k)) at)
            (fixup_vec.push-ref! (&mut fixups) (Fixup (+ npt (* 4 k)) ""))
            (le.set-u16! (&mut out) (+ ordinals (* 2 k)) (- e.row.ordinal base))
            (set! at (put-text! (&mut out) at (& e.row.emitted-name)))))
        (for [e (& table.exports)]
          (let
            [slot (+ eat (* 4 (- e.row.ordinal base)))]
            (match (& e.target)
              [(Local name)
                (fixup_vec.push-ref!
                  (&mut fixups)
                  (Fixup slot (string.copy name)))]
              [(Forward dll name ordinal)
                (le.set-u32! (&mut out) slot at)
                (fixup_vec.push-ref! (&mut fixups) (Fixup slot ""))
                (set!
                  at
                  (put-text! (&mut out) at (& (forward-text dll name ordinal))))])))
        (Ok (Directory out fixups base slots names.len forwarders string-bytes))))))

(define addr32nb : i64
  3)

;: Add the directory to the graph as an `Exported` root before selection.
;: Its ADDR32NB edges reach each local target by name, so marking extracts
;: archive members for them and relocation writes their final RVAs.
(define (attach! [g : (&mut graph.Graph)] [table : (&mut ExportTable)]) : graph.Status
  (when (= table.exports.len 0) (return (Ok)))
  (let
    [d
      (match (serialize table)
        [(Ok d) d]
        [(Err why) (return (Err why))])]
    [id g.sections.len]
    [self g.symbols.len]
    (graph.add-section!
      g
      (graph.LinkSection
        ".edata"
        input.rodata
        4
        (array-length d.bytes)
        d.bytes
        -1
        -1
        0))
    (graph.root! g id (gc.Exported))
    (try
      (graph.add-symbol!
        g
        (graph.LinkSymbol "" id 0 false false false false 0 0 0)))
    (for [f (& d.fixups)]
      (let
        [symbol
          (if (= (string.string-length (& f.symbol)) 0)
            self
            g.symbols.len)]
        (when
          (> (string.string-length (& f.symbol)) 0)
          (try
            (graph.add-symbol!
              g
              (graph.LinkSymbol
                (string.copy (& f.symbol))
                graph.undefined
                0
                true
                false
                false
                false
                0
                0
                0))))
        (graph.add-edge! g id (graph.LinkEdge symbol f.offset addr32nb 0 -1))))
    (set! table.section id)
    (set! table.symbol self)
    (Ok)))

;; ---------------------------------------------------------------------------
;; The finished image.
(define (symbol-rva
  [g : (& g graph.Graph)]
  [class-rva : (& r (__tl_dyn-array i64))]
  [id : i64]) : i64
  (let
    [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots id))]
    [s : (& g graph.LinkSection) (& (array-ref g.sections.slots sym.section))]
    (+ (array-ref class-rva s.class) s.offset sym.value)))

(defstruct Expected
  (ordinal i64)
  (name String)
  (forward String)
  (rva i64)
  (kind i64))

;: What the image header and verifier need: the DLL flag and name, data
;: directory 0, each export's final RVA or forwarder text in ordinal order,
;: and the named rows' indices in name-table order.
(defstruct ImageExports
  (dll bool)
  (name String)
  (rva i64)
  (size i64)
  (expected (__tl_dyn-array Expected))
  (named (__tl_dyn-array i64)))

(define (none) : ImageExports
  (ImageExports
    false
    ""
    0
    0
    (__tl_make-array Expected 0)
    (__tl_make-array i64 0)))

;: `rows` in ordinal order with their name-table order filled in.
(define (expected-image
  [dll : bool]
  [name : String]
  [rva : i64]
  [size : i64]
  [rows : (__tl_dyn-array Expected)]) : ImageExports
  (let
    [names (strings.new)]
    [named (ints.new)]
    (for [i (iterator.range 0 (array-length rows))]
      (when
        (> (string.string-length (& (array-ref rows i).name)) 0)
        (strings.push-ref!
          (&mut names)
          (string.copy (& (array-ref rows i).name)))
        (ints.push-ref! (&mut named) i)))
    (let
      [order (sorted-order (& names))]
      [sorted (__tl_make-array i64 names.len)]
      (for [k (iterator.range 0 names.len)]
        (set! (array-ref sorted k) (array-ref named.slots (array-ref order k))))
      (ImageExports dll name rva size rows sorted))))

;: `class-rva` holds each section class's output section RVA after layout.
(define (image-exports
  [g : (& graph.Graph)]
  [table : (& t ExportTable)]
  [class-rva : (& r (__tl_dyn-array i64))]) : ImageExports
  (let
    [out (__tl_make-array Expected table.exports.len)]
    (for [i (iterator.range 0 table.exports.len)]
      (let
        [e : (& t Export) (& (array-ref table.exports.slots i))]
        (set!
          (array-ref out i)
          (match (& e.target)
            [(Local name)
              (Expected
                e.row.ordinal
                (string.copy (& e.row.emitted-name))
                ""
                (symbol-rva g class-rva (graph.global g name))
                e.row.kind)]
            [(Forward dll name ordinal)
              (Expected
                e.row.ordinal
                (string.copy (& e.row.emitted-name))
                (forward-text dll name ordinal)
                0
                e.row.kind)]))))
    (expected-image
      (> (string.string-length (& table.dll)) 0)
      (string.copy (& table.dll))
      (if (< table.section 0)
        0
        (symbol-rva g class-rva table.symbol))
      (if (< table.section 0)
        0
        (array-ref g.sections.slots table.section).size)
      out)))