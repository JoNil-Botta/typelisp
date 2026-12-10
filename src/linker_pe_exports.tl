;; Windows DLL exports: the normalized export table (#7125) and the PE32+
;; export data directory (#7126).
;;
;; `normalize` merges three typed sources into one table: package C-ABI
;; exports (#6971, as `PackageExport`), bounded `.def` records
;; (linker_pe_def_reader) and `/EXPORT` directive records
;; (linker_coff_directive_reader). Every declaration is a partial constraint
;; on one public name: equal constraints coalesce and keep every origin; two
;; supplied unequal values fail with one diagnostic naming all origins. An
;; export's `row` is the #7127 import-library record (linker_coff_export_row
;; `CoffExport`); its `target` is a local symbol or a validated forwarder.
;;
;; Name policy: public, emitted, forwarder and DLL names are nonempty printable
;; ASCII (0x21..0x7e) and compare by unsigned bytes, never host locale.
;; A right-hand side `DLL.symbol` or `DLL.#ordinal` (split at the first `.`)
;; from a `.def` or `/EXPORT` is a forwarder; a package target, and a public
;; name with no right-hand side, is always a local symbol, dotted or not.
;; Explicit ordinals (1..65535) are reserved first; the rest take the lowest
;; unused ordinals in public-name order. A DLL basename without an extension
;; gets `.dll`; LIBRARY and manifest names must agree ignoring ASCII case.
;;
;; The directory is a synthetic `.rdata` contribution (as lld-link lays it
;; out): header, export address table, sorted name-pointer and parallel
;; ordinal tables, then the DLL name, public names and forwarder strings, so a
;; forwarder's address lies inside the data directory and a local one outside.
;; Every RVA in it is an ADDR32NB relocation, so the ordinary GC walk roots
;; and extracts export targets and relocation writes their final RVAs.
;; `verify-image` reparses the finished image independently.
(import linker_coff_export_row as export_row)
(import linker_coff_directive_reader as drectve)
(import linker_gc_core as gc)
(import linker_pe_def_reader as def)
(import linker_pe_input as input)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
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
(import (vector.vector drectve.CoffDirectiveRecord core) as record_vec)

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

;: One #6971 package C-ABI export: the public C name, the internal linker
;: identity, its code/data/const kind and source position.
(defstruct PackageExport
  (name String)
  (link String)
  (kind i64)
  (path String)
  (line i64)
  (column i64))

(import (vector.vector PackageExport core) as package_vec)

;: One partial constraint. `target` is "" and `ordinal` -1 when unspecified;
;: `noname`/`private` are -1/0/1 and `kind` -1 or a kind (a DATA flag is
;: `data-kind`, satisfied by data or const).
(defstruct ExportDecl
  (public String)
  (target String)
  (ordinal i64)
  (noname i64)
  (private i64)
  (kind i64)
  (origin ExportOrigin))

(import (vector.vector ExportDecl core) as decl_vec)

;: A local symbol, or a forwarder to `dll` by `name` or by `ordinal` (the
;: other is "" or -1).
(defenum ExportTarget
  (Local String)
  (Forward String String i64))

(define (copy-target [t : (& ExportTarget)]) : ExportTarget
  (match t
    [(Local name) (Local (string.copy name))]
    [(Forward dll name ordinal)
      (Forward (string.copy dll) (string.copy name) ordinal)]))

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

(defstruct ExportSources
  (dll String)
  (package package_vec.Vec)
  (has-def bool)
  (def def.DefFile)
  (directives record_vec.Vec))

(defstruct ExportLimits
  (max-sources i64)
  (max-exports i64)
  (max-origins i64)
  (max-name-bytes i64)
  (max-string-bytes i64)
  (max-diagnostics i64))

(define (default-limits) : ExportLimits
  (ExportLimits 262144 65535 64 4096 16777216 64))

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

(defenum ResultTable
  (:must-use)
  (Ok ExportTable)
  (Err diag_vec.Vec))

(defenum ResultExports
  (:must-use)
  (Ok)
  (Err diag_vec.Vec))

;: An empty request: an executable, or no DLL at all.
(define (empty) : ExportTable
  (ExportTable "" (export_vec.new) -1 -1))

(define (sources [dll : String]) : ExportSources
  (ExportSources dll (package_vec.new) false (def.empty "") (record_vec.new)))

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

(define (padded [n : i64]) : String
  (let
    [digits (string.int->string n)]
    [out ""]
    (for [_ (iterator.range (string.string-length (& digits)) 20)]
      (set! out (cat.str-cat out "0")))
    (cat.str-cat out digits)))

;; Canonical origin order: kind, source, section, then start offset.
(define (origin-key [o : (& ExportOrigin)]) : String
  (cat.str-cat
    (string.int->string o.kind)
    (string.copy (& o.source))
    "\n"
    (padded o.section)
    (padded (+ o.start 1))
    (padded o.line)
    (padded o.column)))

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

(define (printable? [text : (& str)]) : bool
  (let
    [n (string.string-length text)]
    (and
      (> n 0)
      (all? [i (iterator.range 0 n)]
        (let
          [c (cast (string.string-ref text i) : i64)]
          (and (>= c 0x21) (<= c 0x7e)))))))

(define (diag [kind : ExportErrorKind] [public : (& str)] [message : String]) : ExportDiagnostic
  (ExportDiagnostic kind (string.copy public) message))

(define (push-diag!
  [out : (&mut diag_vec.Vec)]
  [limits : (& ExportLimits)]
  [d : ExportDiagnostic]) : unit
  (when (< out.len limits.max-diagnostics) (diag_vec.push-ref! out d)))

;; ---------------------------------------------------------------------------
;; Source records to declarations.
(define (def-decl [source : (& str)] [e : (& def.DefEntry)]) : ExportDecl
  (ExportDecl
    (string.copy (& e.name.text))
    (if e.has-target
      (string.copy (& e.target.text))
      "")
    (if e.has-ordinal
      e.ordinal
      unset)
    (if e.noname
      1
      unset)
    (if e.private
      1
      unset)
    (if e.data
      data-kind
      unset)
    (ExportOrigin
      def-origin
      (string.copy source)
      0
      e.name.span.start
      e.name.span.end
      e.name.span.line
      e.name.span.column)))

(define (package-decl [p : (& PackageExport)]) : ExportDecl
  (ExportDecl
    (string.copy (& p.name))
    (string.copy (& p.link))
    unset
    unset
    unset
    p.kind
    (ExportOrigin
      package-origin
      (string.copy (& p.path))
      0
      -1
      -1
      p.line
      p.column)))

(defenum ResultDecl
  (Ok ExportDecl)
  (Err String))

(define (field-of [text : (& str)] [from : i64] [to : i64]) : String
  (string.substring text from (- to from)))

;: Parse one typed `/EXPORT` payload, documented by Microsoft as
;: `entry[=internal][,@ordinal[,NONAME]][,DATA]`. Keywords are uppercase.
(define (directive-decl [payload : (& str)] [origin : ExportOrigin]) : ResultDecl
  (let
    [n (string.string-length payload)]
    [fields (strings.new)]
    [from : i64 0]
    [decl (ExportDecl "" "" unset unset unset unset origin)]
    (for [i (iterator.range 0 (+ n 1))]
      (when
        (or (= i n) (= (string.string-ref payload i) ','))
        (strings.push-ref! (&mut fields) (field-of payload from i))
        (set! from (+ i 1))))
    (let
      [head : (& fields str) (& (array-ref fields.slots 0))]
      [eq : i64 -1]
      (for [i (iterator.range 0 (string.string-length head))]
        (when (and (< eq 0) (= (string.string-ref head i) '=')) (set! eq i)))
      (if (< eq 0)
        (set! decl.public (string.copy head))
        (begin
          (set! decl.public (field-of head 0 eq))
          (set!
            decl.target
            (field-of head (+ eq 1) (string.string-length head)))
          (when
            (= (string.string-length (& decl.target)) 0)
            (return
              (Err "`=` must be followed by an internal name or forwarder")))))
      (when
        (= (string.string-length (& decl.public)) 0)
        (return (Err "missing export name"))))
    (for [i (iterator.range 1 fields.len)]
      (let
        [f : (& fields str) (& (array-ref fields.slots i))]
        (cond
          [(and (> (string.string-length f) 0) (= (string.string-ref f 0) '@'))
            (when
              (or (!= i 1) (!= decl.kind unset))
              (return (Err "@ordinal must directly follow the export name")))
            (match (def.parse-ordinal f)
              [(Ok value) (set! decl.ordinal value)]
              [(Err _ why) (return (Err (string.copy why)))])]
          [(string.eq f "NONAME")
            (when
              (or (= decl.ordinal unset) (!= i 2))
              (return (Err "NONAME must directly follow @ordinal")))
            (set! decl.noname 1)]
          [(string.eq f "DATA")
            (when
              (!= i (- fields.len 1))
              (return (Err "DATA must be the last field")))
            (set! decl.kind data-kind)]
          [else
            (return
              (Err
                (cat.str-cat
                  "unsupported /EXPORT field `"
                  (string.copy f)
                  "`; admitted are @ordinal, NONAME and DATA")))])))
    (Ok decl)))

;; ---------------------------------------------------------------------------
;; Merging.
;; Render every specified value of one field across a group, in origin order.
(define (conflict
  [decls : (& d decl_vec.Vec)]
  [order : (& o (__tl_dyn-array i64))]
  [from : i64]
  [to : i64]
  [field : (& str)]
  [value : (-> (& ExportDecl) String)]) : ExportDiagnostic
  (let
    [public : (& d str)
      (& (array-ref decls.slots (array-ref order from)).public)]
    [text
      (cat.str-cat
        "export `"
        (string.copy public)
        "`: conflicting "
        (string.copy field)
        ":")]
    (for [k (iterator.range from to)]
      (let
        [d : (& d ExportDecl) (& (array-ref decls.slots (array-ref order k)))]
        [v (value d)]
        (when
          (> (string.string-length (& v)) 0)
          (set!
            text
            (cat.str-cat text " " v " (" (origin-text (& d.origin)) ")")))))
    (diag (Conflict) public text)))

(define (target-value [d : (& ExportDecl)]) : String
  (if (= (string.string-length (& d.target)) 0)
    ""
    (cat.str-cat "`" (string.copy (& d.target)) "`")))

(define (ordinal-value [d : (& ExportDecl)]) : String
  (if (= d.ordinal unset)
    ""
    (cat.str-cat "@" (string.int->string d.ordinal))))

(define (noname-value [d : (& ExportDecl)]) : String
  (cond [(= d.noname 1) "NONAME"] [(= d.noname 0) "named"] [else ""]))

(define (private-value [d : (& ExportDecl)]) : String
  (cond [(= d.private 1) "PRIVATE"] [(= d.private 0) "public"] [else ""]))

(define (kind-value [d : (& ExportDecl)]) : String
  (if (= d.kind unset)
    ""
    (kind-text d.kind)))

;; Merge two kind constraints, or -2 when they conflict. DATA accepts const.
(define (merge-kind [a : i64] [b : i64]) : i64
  (cond
    [(= a unset) b]
    [(or (= b unset) (= a b)) a]
    [(and (= a data-kind) (= b const-kind)) const-kind]
    [(and (= a const-kind) (= b data-kind)) const-kind]
    [else -2]))

(defenum ResultForward
  (Ok ExportTarget)
  (Err String))

(define (forward-ordinal [text : (& str)]) : i64
  (let
    [n (string.string-length text)]
    [value : i64 0]
    (when (or (< n 2) (> n 6) (= (string.string-ref text 1) '0')) (return -1))
    (for [i (iterator.range 1 n)]
      (let
        [c (cast (string.string-ref text i) : i64)]
        (unless (and (>= c 48) (<= c 57)) (return -1))
        (set! value (+ (* value 10) (- c 48)))))
    (if (and (>= value 1) (<= value 65535))
      value
      -1)))

;: Classify `DLL.symbol` or `DLL.#ordinal`. The module part is a basename:
;: no drive, slash, backslash or traversal can be spelled in it.
(define (forwarder [text : (& str)]) : ResultForward
  (let
    [n (string.string-length text)]
    [dot : i64 -1]
    (for [i (iterator.range 0 n)]
      (when (and (< dot 0) (= (string.string-ref text i) '.')) (set! dot i)))
    (unless (printable? text) (return (Err "a forwarder is printable ASCII")))
    (when
      (or (<= dot 0) (= dot (- n 1)))
      (return
        (Err
          "a forwarder needs a nonempty DLL and export name around its first `.`")))
    (let
      [dll (string.substring text 0 dot)]
      [rest (string.substring text (+ dot 1) (- n (+ dot 1)))]
      (for [i (iterator.range 0 dot)]
        (let
          [c (string.string-ref text i)]
          (when
            (or
              (= c '/')
              (= c '\\')
              (= c ':')
              (= c '"')
              (= c '*')
              (= c '?')
              (= c '<')
              (= c '>')
              (= c '|'))
            (return (Err "a forwarder names a DLL basename, not a path")))))
      (if (= (string.string-ref (& rest) 0) '#')
        (let
          [ordinal (forward-ordinal (& rest))]
          (if (< ordinal 0)
            (Err
              "a forwarder `#ordinal` is a decimal 1..65535 without leading zeros")
            (Ok (Forward dll "" ordinal))))
        (Ok (Forward dll rest -1))))))

(define (forward-text [dll : (& str)] [name : (& str)] [ordinal : i64]) : String
  (if (< ordinal 0)
    (cat.str-cat (string.copy dll) "." (string.copy name))
    (cat.str-cat (string.copy dll) ".#" (string.int->string ordinal))))

(define (ascii-lower [c : char]) : char
  (if (and (>= c 'A') (<= c 'Z'))
    (cast (+ (cast c : i64) 32) : char)
    c))

(define (same-ignoring-case? [a : (& str)] [b : (& str)]) : bool
  (and
    (= (string.string-length a) (string.string-length b))
    (all? [i (iterator.range 0 (string.string-length a))]
      (=
        (ascii-lower (string.string-ref a i))
        (ascii-lower (string.string-ref b i))))))

(defenum ResultDll
  (Ok String)
  (Err ExportDiagnostic))

;; A basename gets `.dll` when it has no extension.
(define (dll-name [name : (& str)]) : ResultDll
  (let
    [n (string.string-length name)]
    [dot : i64 -1]
    (unless
      (printable? name)
      (return
        (Err
          (diag
            (InvalidDll)
            name
            (cat.str-cat
              "DLL name `"
              (string.copy name)
              "` is not printable ASCII")))))
    (for [i (iterator.range 0 n)]
      (let
        [c (string.string-ref name i)]
        (when (= c '.') (set! dot i))
        (when
          (or
            (= c '/')
            (= c '\\')
            (= c ':')
            (= c '"')
            (= c '*')
            (= c '?')
            (= c '<')
            (= c '>')
            (= c '|'))
          (return
            (Err
              (diag
                (InvalidDll)
                name
                (cat.str-cat
                  "DLL name `"
                  (string.copy name)
                  "` must be a basename, not a path")))))))
    (when
      (or (= dot 0) (= dot (- n 1)))
      (return
        (Err
          (diag
            (InvalidDll)
            name
            (cat.str-cat
              "DLL name `"
              (string.copy name)
              "` needs a stem and extension")))))
    (Ok
      (if (< dot 0)
        (cat.str-cat (string.copy name) ".dll")
        (string.copy name)))))

(define (reconcile-dll
  [sources : (& s ExportSources)]
  [diags : (&mut diag_vec.Vec)]
  [limits : (& ExportLimits)]) : String
  (let
    [manifest ""]
    [library ""]
    (when
      (> (string.string-length (& sources.dll)) 0)
      (match (dll-name (& sources.dll))
        [(Ok name) (set! manifest name)]
        [(Err d) (push-diag! diags limits d)]))
    (when
      (and sources.has-def sources.def.has-library-name)
      (match (dll-name (& sources.def.library-name.text))
        [(Ok name) (set! library name)]
        [(Err d) (push-diag! diags limits d)]))
    (cond
      [(and
        (> (string.string-length (& manifest)) 0)
        (> (string.string-length (& library)) 0)
        (not (same-ignoring-case? (& manifest) (& library))))
        (push-diag!
          diags
          limits
          (diag
            (DllMismatch)
            (& manifest)
            (cat.str-cat
              "DLL name `"
              (string.copy (& manifest))
              "` (manifest) differs from LIBRARY `"
              (string.copy (& sources.def.library-name.text))
              "` ("
              (string.copy (& sources.def.source))
              ":"
              (string.int->string sources.def.library-name.span.line)
              ":"
              (string.int->string sources.def.library-name.span.column)
              ")")))
        ""]
      [(> (string.string-length (& manifest)) 0) manifest]
      [(> (string.string-length (& library)) 0) library]
      [else
        (when
          (= diags.len 0)
          (push-diag!
            diags
            limits
            (diag
              (MissingDll)
              ""
              "a DLL link needs a basename from the manifest or a LIBRARY statement")))
        ""])))

(define (valid-limits? [limits : (& ExportLimits)]) : bool
  (and
    (> limits.max-sources 0)
    (> limits.max-exports 0)
    (<= limits.max-exports 65535)
    (> limits.max-origins 0)
    (> limits.max-name-bytes 0)
    (> limits.max-string-bytes 0)
    (> limits.max-diagnostics 0)))

(define (fail-one [kind : ExportErrorKind] [message : String]) : ResultTable
  (let
    [out (diag_vec.new)]
    (diag_vec.push-ref! (&mut out) (diag kind "" message))
    (Err out)))

;: Merge every source into the normalized table, or every diagnostic in
;: canonical order (capped at `max-diagnostics`). Nothing is resolved yet:
;: `bind!` checks local targets against the linked graph.
(define (normalize [sources : (& s ExportSources)] [limits : (& ExportLimits)]) : ResultTable
  (unless
    (valid-limits? limits)
    (return (fail-one (InvalidLimits) "invalid export limits")))
  (let
    [decls (decl_vec.new)]
    [diags (diag_vec.new)]
    [total
      (+
        sources.package.len
        sources.directives.len
        (if sources.has-def
          sources.def.entries.len
          0))]
    (when
      (> total limits.max-sources)
      (return
        (fail-one
          (TooManySources)
          (cat.str-cat
            "more than "
            (string.int->string limits.max-sources)
            " export declarations"))))
    (for [p (& sources.package)]
      (decl_vec.push-ref! (&mut decls) (package-decl p)))
    (when
      sources.has-def
      (for [e (& sources.def.entries)]
        (decl_vec.push-ref! (&mut decls) (def-decl (& sources.def.source) e))))
    (for [r (& sources.directives)]
      (match (& r.directive)
        [(Export payload)
          (let
            [origin
              (ExportOrigin
                directive-origin
                (string.copy (& r.object))
                r.section
                r.start
                r.end
                0
                0)]
            (match (directive-decl payload origin)
              [(Ok d) (decl_vec.push-ref! (&mut decls) d)]
              [(Err why)
                (push-diag!
                  (&mut diags)
                  limits
                  (diag
                    (InvalidDirective)
                    payload
                    (cat.str-cat
                      (string.copy (& r.object))
                      ": section "
                      (string.int->string r.section)
                      " .drectve bytes "
                      (string.int->string r.start)
                      ".."
                      (string.int->string r.end)
                      ": /EXPORT:"
                      (string.copy payload)
                      ": "
                      why)))]))]
        [_ unit]))
    (let
      [keys (strings.with-capacity decls.len)]
      [string-bytes : i64 0]
      (for [d (& decls)]
        (+=
          string-bytes
          (+
            (string.string-length (& d.public))
            (string.string-length (& d.target))))
        (strings.push-ref!
          (&mut keys)
          (cat.str-cat
            (string.copy (& d.public))
            "\n"
            (origin-key (& d.origin)))))
      (when
        (> string-bytes limits.max-string-bytes)
        (return
          (fail-one
            (TooManyStrings)
            (cat.str-cat
              "export names exceed "
              (string.int->string limits.max-string-bytes)
              " bytes"))))
      (let
        [order (sorted-order (& keys))]
        [exports (export_vec.new)]
        [from : i64 0]
        (while (< from decls.len)
          (let
            [first : (& decls ExportDecl)
              (& (array-ref decls.slots (array-ref order from)))]
            [to (+ from 1)]
            (while (and
              (< to decls.len)
              (string.eq
                (& (array-ref decls.slots (array-ref order to)).public)
                (& first.public)))
              (+= to 1))
            (match (merge-group (& decls) (& order) from to limits)
              [(Ok e) (export_vec.push-ref! (&mut exports) e)]
              [(Err d) (push-diag! (&mut diags) limits d)])
            (set! from to)))
        (when
          (> exports.len limits.max-exports)
          (push-diag!
            (&mut diags)
            limits
            (diag
              (TooManyExports)
              ""
              (cat.str-cat
                "more than "
                (string.int->string limits.max-exports)
                " exports"))))
        (let
          [dll (reconcile-dll sources (&mut diags) limits)]
          (check-ordinals (& exports) (&mut diags) limits)
          (when (> diags.len 0) (return (Err diags)))
          (assign-ordinals! (&mut exports) (&mut diags) limits)
          (when (> diags.len 0) (return (Err diags)))
          (Ok (ExportTable dll (by-ordinal exports) -1 -1)))))))

(defenum ResultExport
  (Ok Export)
  (Err ExportDiagnostic))

;; Coalesce the declarations `order[from..to)` of one public name.
(define (merge-group
  [decls : (& d decl_vec.Vec)]
  [order : (& o (__tl_dyn-array i64))]
  [from : i64]
  [to : i64]
  [limits : (& ExportLimits)]) : ResultExport
  (let
    [first : (& d ExportDecl)
      (& (array-ref decls.slots (array-ref order from)))]
    [public : (& d str) (& first.public)]
    [target ""]
    [package-target false]
    [ordinal unset]
    [noname unset]
    [private unset]
    [kind unset]
    [origins (origin_vec.new)]
    (unless
      (printable? public)
      (return
        (Err
          (diag
            (InvalidName)
            public
            (cat.str-cat
              "export name `"
              (string.copy public)
              "` ("
              (origin-text (& first.origin))
              ") is not printable ASCII")))))
    (when
      (> (string.string-length public) limits.max-name-bytes)
      (return
        (Err
          (diag
            (InvalidName)
            public
            (cat.str-cat
              "export name ("
              (origin-text (& first.origin))
              ") exceeds "
              (string.int->string limits.max-name-bytes)
              " bytes")))))
    (when
      (> (- to from) limits.max-origins)
      (return
        (Err
          (diag
            (TooManyOrigins)
            public
            (cat.str-cat
              "export `"
              (string.copy public)
              "` has more than "
              (string.int->string limits.max-origins)
              " declarations")))))
    (for [k (iterator.range from to)]
      (let
        [d : (& d ExportDecl) (& (array-ref decls.slots (array-ref order k)))]
        (origin_vec.push-ref! (&mut origins) (copy-origin (& d.origin)))
        (when
          (> (string.string-length (& d.target)) 0)
          (cond
            [(= (string.string-length (& target)) 0)
              (set! target (string.copy (& d.target)))]
            [(not (string.eq (& target) (& d.target)))
              (return
                (Err (conflict decls order from to "target" target-value)))]
            [else unit])
          (when (= d.origin.kind package-origin) (set! package-target true)))
        (when
          (!= d.ordinal unset)
          (cond
            [(= ordinal unset) (set! ordinal d.ordinal)]
            [(!= ordinal d.ordinal)
              (return
                (Err (conflict decls order from to "ordinal" ordinal-value)))]
            [else unit]))
        (when
          (!= d.noname unset)
          (cond
            [(= noname unset) (set! noname d.noname)]
            [(!= noname d.noname)
              (return
                (Err (conflict decls order from to "NONAME" noname-value)))]
            [else unit]))
        (when
          (!= d.private unset)
          (cond
            [(= private unset) (set! private d.private)]
            [(!= private d.private)
              (return
                (Err (conflict decls order from to "PRIVATE" private-value)))]
            [else unit]))
        (let
          [merged (merge-kind kind d.kind)]
          (when
            (= merged -2)
            (return (Err (conflict decls order from to "kind" kind-value))))
          (set! kind merged))))
    (when
      (and (!= ordinal unset) (or (< ordinal 1) (> ordinal 65535)))
      (return
        (Err
          (diag
            (OrdinalRange)
            public
            (cat.str-cat
              "export `"
              (string.copy public)
              "`: ordinal "
              (string.int->string ordinal)
              " is outside 1..65535")))))
    (when
      (and (= noname 1) (= ordinal unset))
      (return
        (Err
          (diag
            (NonameWithoutOrdinal)
            public
            (cat.str-cat
              "export `"
              (string.copy public)
              "`: NONAME requires an explicit ordinal")))))
    (let
      [local-target
        (if (= (string.string-length (& target)) 0)
          (string.copy public)
          (string.copy (& target)))]
      [written-target (> (string.string-length (& target)) 0)]
      [has-dot
        (any? [i (iterator.range 0 (string.string-length (& local-target)))]
          (= (string.string-ref (& local-target) i) '.'))]
      [resolved : ExportTarget (Local "")]
      (if (and has-dot written-target (not package-target))
        (match (forwarder (& local-target))
          [(Ok t) (set! resolved t)]
          [(Err why)
            (return
              (Err
                (diag
                  (InvalidForwarder)
                  public
                  (cat.str-cat
                    "export `"
                    (string.copy public)
                    "`: forwarder `"
                    local-target
                    "`: "
                    why))))])
        (set! resolved (Local local-target)))
      (Ok
        (Export
          (export_row.CoffExport
            (string.copy public)
            (if (= noname 1)
              ""
              (string.copy public))
            ordinal
            (match (& resolved)
              [(Local _) unset]
              [(Forward _ _ _)
                (if (= kind unset)
                  code-kind
                  kind)])
            (= private 1))
          resolved
          kind
          origins)))))

(define (first-origin [e : (& Export)]) : String
  (origin-text (& (array-ref e.origins.slots 0))))

;; Explicit ordinals are unique: report each reused one with both owners.
(define (check-ordinals
  [exports : (& x export_vec.Vec)]
  [diags : (&mut diag_vec.Vec)]
  [limits : (& ExportLimits)]) : unit
  (let
    [owner (__tl_make-array i64 65536)]
    (for [i (iterator.range 0 exports.len)]
      (let
        [e : (& x Export) (& (array-ref exports.slots i))]
        [o e.row.ordinal]
        (when
          (> o 0)
          (if (> (array-ref owner o) 0)
            (let
              [prior : (& x Export)
                (& (array-ref exports.slots (- (array-ref owner o) 1)))]
              (push-diag!
                diags
                limits
                (diag
                  (DuplicateOrdinal)
                  (& e.row.public-name)
                  (cat.str-cat
                    "ordinal "
                    (string.int->string o)
                    " is declared by `"
                    (string.copy (& prior.row.public-name))
                    "` ("
                    (first-origin prior)
                    ") and `"
                    (string.copy (& e.row.public-name))
                    "` ("
                    (first-origin e)
                    ")"))))
            (set! (array-ref owner o) (+ i 1))))))))

;; `exports` is in public-name order: unordered ones take the lowest free
;; ordinals in that order.
(define (assign-ordinals!
  [exports : (&mut x export_vec.Vec)]
  [diags : (&mut diag_vec.Vec)]
  [limits : (& ExportLimits)]) : unit
  (let
    [taken (__tl_make-array bool 65537)]
    [next : i64 1]
    (for [e (& exports)]
      (when (> e.row.ordinal 0) (set! (array-ref taken e.row.ordinal) true)))
    (for [i (iterator.range 0 exports.len)]
      (when
        (= (array-ref exports.slots i).row.ordinal unset)
        (while (and (<= next 65535) (array-ref taken next))
          (+= next 1))
        (when
          (> next 65535)
          (push-diag!
            diags
            limits
            (diag (OrdinalSpace) "" "no free ordinal is left in 1..65535"))
          (return unit))
        (set! (array-ref exports.slots i).row.ordinal next)
        (set! (array-ref taken next) true)))))

(define (by-ordinal [exports : export_vec.Vec]) : export_vec.Vec
  (let
    [slot (__tl_make-array i64 65536)]
    [out (export_vec.with-capacity exports.len)]
    (for [i (iterator.range 0 exports.len)]
      (set! (array-ref slot (array-ref exports.slots i).row.ordinal) (+ i 1)))
    (for [o (iterator.range 1 65536)]
      (when
        (> (array-ref slot o) 0)
        (export_vec.push-ref!
          (&mut out)
          (replace!
            (array-ref exports.slots (- (array-ref slot o) 1))
            (Export
              (export_row.CoffExport "" "" 0 0 false)
              (Local "")
              unset
              (origin_vec.new))))))
    out))

;: The import-library rows (#7127) of a bound table.
(define (rows [table : (& t ExportTable)]) : (__tl_dyn-array export_row.CoffExport)
  (let
    [out (__tl_make-array export_row.CoffExport table.exports.len)]
    (for [i (iterator.range 0 table.exports.len)]
      (let
        [r : (& t export_row.CoffExport) (& (array-ref table.exports.slots i).row)]
        (set!
          (array-ref out i)
          (export_row.CoffExport
            (string.copy (& r.public-name))
            (string.copy (& r.emitted-name))
            r.ordinal
            r.kind
            r.private))))
    out))

(define (target-text [t : (& ExportTarget)]) : String
  (match t
    [(Local name) (cat.str-cat "local `" (string.copy name) "`")]
    [(Forward dll name ordinal)
      (cat.str-cat "forward `" (forward-text dll name ordinal) "`")]))

;: One canonical line per export, origins optional: the fingerprint shared by
;: the directory, import-library, header and cache consumers.
(define (dump [table : (& t ExportTable)] [origins? : bool]) : String
  (let
    [out (cat.str-cat "dll " (string.copy (& table.dll)) "\n")]
    (for [e (& table.exports)]
      (set!
        out
        (cat.str-cat
          out
          "@"
          (string.int->string e.row.ordinal)
          " "
          (string.copy (& e.row.public-name))
          (if (= (string.string-length (& e.row.emitted-name)) 0)
            " NONAME"
            "")
          (if e.row.private
            " PRIVATE"
            "")
          " "
          (kind-text
            (if (= e.row.kind unset)
              e.kind-constraint
              e.row.kind))
          " "
          (target-text (& e.target))
          "\n"))
      (when
        origins?
        (for [o (& e.origins)]
          (set! out (cat.str-cat out "  from " (origin-text o) "\n")))))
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

(define (resolve-kind
  [g : (& graph.Graph)]
  [e : (& Export)]
  [diags : (&mut diag_vec.Vec)]) : i64
  (match (& e.target)
    [(Local name)
      (let
        [id (graph.global g name)]
        [section : i64
          (if (< id 0)
            graph.undefined
            (array-ref g.symbols.slots id).section)]
        (cond
          [(= section graph.absolute)
            (diag_vec.push-ref!
              diags
              (local-diag
                e
                (AbsoluteTarget)
                (cat.str-cat
                  "target `"
                  (string.copy name)
                  "` is an absolute symbol")))
            e.row.kind]
          [(or (< section 0) (not (graph.live? g section)))
            (diag_vec.push-ref!
              diags
              (local-diag
                e
                (MissingTarget)
                (cat.str-cat
                  "target `"
                  (string.copy name)
                  "` is not defined in a selected section")))
            e.row.kind]
          [else
            (let
              [class (array-ref g.sections.slots section).class]
              [actual
                (if (= class input.code)
                  code-kind
                  data-kind)]
              (cond
                [(and (= e.kind-constraint code-kind) (!= actual code-kind))
                  (diag_vec.push-ref!
                    diags
                    (local-diag
                      e
                      (WrongKind)
                      (cat.str-cat
                        "code export target `"
                        (string.copy name)
                        "` is data")))
                  e.row.kind]
                [(and (> e.kind-constraint code-kind) (= actual code-kind))
                  (diag_vec.push-ref!
                    diags
                    (local-diag
                      e
                      (WrongKind)
                      (cat.str-cat
                        "data export target `"
                        (string.copy name)
                        "` is code")))
                  e.row.kind]
                [(and (= e.kind-constraint const-kind) (!= class input.rodata))
                  (diag_vec.push-ref!
                    diags
                    (local-diag
                      e
                      (WrongKind)
                      (cat.str-cat
                        "const export target `"
                        (string.copy name)
                        "` is not read-only data")))
                  e.row.kind]
                [(= e.kind-constraint const-kind) const-kind]
                [else actual]))]))]
    [_ e.row.kind]))

;: Resolve every local target through the graph's globals after selection and
;: GC, and fix its code/data/const kind. A target must be a live, defined,
;: non-absolute symbol; code goes in `.text`, data elsewhere, const data in a
;: read-only section.
(define (bind! [g : (& graph.Graph)] [table : (&mut ExportTable)]) : ResultExports
  (let
    [diags (diag_vec.new)]
    (for [i (iterator.range 0 table.exports.len)]
      (let
        [kind
          (resolve-kind g (& (array-ref table.exports.slots i)) (&mut diags))]
        (set! (array-ref table.exports.slots i).row.kind kind)))
    (if (> diags.len 0)
      (Err diags)
      (Ok))))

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

(define (status [result : (& ResultExports)]) : graph.Status
  (match result
    [(Ok) (Ok)]
    [(Err diags) (Err (messages diags))]))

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

(import (vector.vector Expected core) as expected_vec)

;: What the image header and verifier need: the DLL flag and name, data
;: directory 0 and each export's final RVA or forwarder text.
(defstruct ImageExports
  (dll bool)
  (name String)
  (rva i64)
  (size i64)
  (expected expected_vec.Vec))

(define (none) : ImageExports
  (ImageExports false "" 0 0 (expected_vec.new)))

;: `class-rva` holds each section class's output section RVA after layout.
(define (image-exports
  [g : (& graph.Graph)]
  [table : (& t ExportTable)]
  [class-rva : (& r (__tl_dyn-array i64))]) : ImageExports
  (let
    [out (expected_vec.with-capacity table.exports.len)]
    (for [e (& table.exports)]
      (expected_vec.push-ref!
        (&mut out)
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
              e.row.kind)])))
    (ImageExports
      (> (string.string-length (& table.dll)) 0)
      (string.copy (& table.dll))
      (if (< table.section 0)
        0
        (symbol-rva g class-rva table.symbol))
      (if (< table.section 0)
        0
        (array-ref g.sections.slots table.section).size)
      out)))

(defstruct Section
  (rva i64)
  (size i64)
  (file i64)
  (raw i64)
  (flags i64))

(import (vector.vector Section core) as section_vec)

(defstruct Slot
  (rva i64)
  (forward String)
  (name String))

(import (vector.vector Slot core) as slot_vec)

;: The export directory as read back from an image.
(defstruct ExportView
  (present bool)
  (dll String)
  (base i64)
  (slots slot_vec.Vec)
  (sections section_vec.Vec))

(defenum ResultView
  (:must-use)
  (Ok ExportView)
  (Err String))

(define (u32-at [out : (& o (__tl_dyn-array u8))] [at : i64]) : i64
  (le.read-u32 out at))

(define (section-of
  [sections : (& s section_vec.Vec)]
  [rva : i64]
  [width : i64]) : i64
  (for [i (iterator.range 0 sections.len)]
    (let
      [s : (& s Section) (& (array-ref sections.slots i))]
      (when (and (>= rva s.rva) (<= (+ rva width) (+ s.rva s.size))) (return i))))
  -1)

;; The file offset of `[rva, rva + width)` inside raw section data, or -1.
(define (file-of [sections : (& s section_vec.Vec)] [rva : i64] [width : i64]) : i64
  (let
    [i (section-of sections rva width)]
    (if (< i 0)
      -1
      (let
        [s : (& s Section) (& (array-ref sections.slots i))]
        (if (<= (+ (- rva s.rva) width) s.raw)
          (+ s.file (- rva s.rva))
          -1)))))

(defenum ResultText
  (Ok String)
  (Err String))

;; A NUL-terminated string starting at `rva` that ends before `limit`.
(define (text-at
  [out : (& o (__tl_dyn-array u8))]
  [sections : (& s section_vec.Vec)]
  [rva : i64]
  [limit : i64]) : ResultText
  (let
    [at (file-of sections rva 1)]
    [n : i64 0]
    (when (< at 0) (return (Err "string outside the image")))
    (while (and
      (< (+ rva n) limit)
      (< (+ at n) (array-length out))
      (!= (array-ref out (+ at n)) (cast 0 : u8)))
      (+= n 1))
    (when
      (or (>= (+ rva n) limit) (>= (+ at n) (array-length out)))
      (return (Err "unterminated string")))
    (let
      [chars (__tl_make-array u8 n)]
      (for [i (iterator.range 0 n)]
        (set! (array-ref chars i) (array-ref out (+ at i))))
      (Ok (buf.to-string (buf.from-array chars))))))

(define (max-of [a : i64] [b : i64]) : i64
  (if (> a b)
    a
    b))

(define (within? [from : i64] [limit : i64] [at : i64] [width : i64]) : bool
  (and (>= at from) (<= (+ at width) limit)))

(define (verify-failure [why : String]) : ResultExports
  (let
    [d (diag_vec.new)]
    (diag_vec.push-ref!
      (&mut d)
      (diag (WrongKind) "" (cat.str-cat "invalid PE export directory: " why)))
    (Err d)))

(define (overlaps? [a : i64] [a-size : i64] [b : i64] [b-size : i64]) : bool
  (and (> a-size 0) (> b-size 0) (< a (+ b b-size)) (< b (+ a a-size))))

;: Reparse data directory 0 of a PE32+ image without the linker's layout:
;: header fields, table and string spans, the sorted name table, unbiased
;: ordinals and forwarder containment.
(define (read-view [out : (& o (__tl_dyn-array u8))]) : ResultView
  (let
    [size (array-length out)]
    [sections (section_vec.new)]
    (when (< size 64) (return (Err "truncated DOS header")))
    (let
      [pe (u32-at out 60)]
      (when (> (+ pe 24) size) (return (Err "truncated PE header")))
      (unless (= (u32-at out pe) 0x4550) (return (Err "missing PE signature")))
      (let
        [count (le.read-u16 out (+ pe 6))]
        [optional-size (le.read-u16 out (+ pe 20))]
        [optional (+ pe 24)]
        [table (+ optional optional-size)]
        (when
          (or (< optional-size 120) (> (+ table (* 40 count)) size))
          (return (Err "truncated optional header or section table")))
        (unless
          (= (le.read-u16 out optional) 0x20b)
          (return (Err "not a PE32+ image")))
        (when
          (< (u32-at out (+ optional 108)) 1)
          (return (Err "no export data directory slot")))
        (for [i (iterator.range 0 count)]
          (let
            [at (+ table (* 40 i))]
            [file (u32-at out (+ at 20))]
            [raw (u32-at out (+ at 16))]
            (when
              (> (+ file raw) size)
              (return (Err "section raw data outside the file")))
            (section_vec.push-ref!
              (&mut sections)
              (Section
                (u32-at out (+ at 12))
                (u32-at out (+ at 8))
                file
                raw
                (u32-at out (+ at 36))))))
        (let
          [dir (u32-at out (+ optional 112))]
          [dir-size (u32-at out (+ optional 116))]
          [empty (ExportView false "" 0 (slot_vec.new) sections)]
          (when (and (= dir 0) (= dir-size 0)) (return (Ok empty)))
          (when
            (< dir-size 40)
            (return (Err "export directory smaller than its header")))
          (let
            [owner (section-of (& empty.sections) dir dir-size)]
            [header (file-of (& empty.sections) dir dir-size)]
            [limit (+ dir dir-size)]
            (when
              (< header 0)
              (return (Err "export directory outside initialized section data")))
            (let
              [flags (array-ref empty.sections.slots owner).flags]
              (unless
                (= (bit-and flags 0xe0000040) 0x40000040)
                (return
                  (Err
                    "export directory section is not read-only initialized data"))))
            (unless
              (and
                (= (u32-at out header) 0)
                (= (u32-at out (+ header 4)) 0)
                (= (u32-at out (+ header 8)) 0))
              (return
                (Err
                  "export directory reserved, timestamp or version field is nonzero")))
            (let
              [base (u32-at out (+ header 16))]
              [slots (u32-at out (+ header 20))]
              [names (u32-at out (+ header 24))]
              [eat (u32-at out (+ header 28))]
              [npt (u32-at out (+ header 32))]
              [ords (u32-at out (+ header 36))]
              [view
                (ExportView
                  true
                  (match (text-at
                    out
                    (& empty.sections)
                    (u32-at out (+ header 12))
                    limit)
                    [(Ok name) name]
                    [(Err why) (return (Err (cat.str-cat "DLL name: " why)))])
                  base
                  (slot_vec.new)
                  (section_vec.new))]
              (when
                (or (< base 1) (> slots 65535) (> slots (- 65536 base)))
                (return
                  (Err "ordinal base and address table count leave 1..65535")))
              (when
                (> names slots)
                (return (Err "more names than address table entries")))
              (let
                [tables (+ dir 40)]
                (unless
                  (within? tables limit eat (* 4 slots))
                  (return (Err "address table outside the export directory")))
                (when
                  (> names 0)
                  (unless
                    (and
                      (within? tables limit npt (* 4 names))
                      (within? tables limit ords (* 2 names))
                      (not (overlaps? npt (* 4 names) ords (* 2 names)))
                      (not (overlaps? npt (* 4 names) eat (* 4 slots)))
                      (not (overlaps? ords (* 2 names) eat (* 4 slots))))
                    (return
                      (Err
                        "name tables outside the export directory or overlapping"))))
                (when
                  (and (= names 0) (or (!= npt 0) (!= ords 0)))
                  (return (Err "name table RVA without names")))
                (let
                  [tables-end
                    (max-of
                      (+ eat (* 4 slots))
                      (if (> names 0)
                        (max-of (+ npt (* 4 names)) (+ ords (* 2 names)))
                        0))]
                  [eat-file (file-of (& empty.sections) eat (* 4 slots))]
                  (for [i (iterator.range 0 slots)]
                    (let
                      [rva (u32-at out (+ eat-file (* 4 i)))]
                      [forward ""]
                      (when
                        (and (>= rva dir) (< rva limit))
                        (when
                          (< rva tables-end)
                          (return
                            (Err "forwarder string overlaps the export tables")))
                        (match (text-at out (& empty.sections) rva limit)
                          [(Ok text)
                            (match (forwarder (& text))
                              [(Ok _) unit]
                              [(Err why)
                                (return
                                  (Err
                                    (cat.str-cat "forwarder `" text "`: " why)))])
                            (set! forward text)]
                          [(Err why)
                            (return (Err (cat.str-cat "forwarder: " why)))]))
                      (when
                        (and (> rva 0) (= (string.string-length (& forward)) 0))
                        (when
                          (< (section-of (& empty.sections) rva 1) 0)
                          (return (Err "export address outside every section"))))
                      (slot_vec.push-ref!
                        (&mut view.slots)
                        (Slot rva forward ""))))
                  (when
                    (> names 0)
                    (let
                      [npt-file (file-of (& empty.sections) npt (* 4 names))]
                      [ord-file (file-of (& empty.sections) ords (* 2 names))]
                      [prior ""]
                      (for [k (iterator.range 0 names)]
                        (let
                          [name-rva (u32-at out (+ npt-file (* 4 k)))]
                          [index (le.read-u16 out (+ ord-file (* 2 k)))]
                          (when
                            (< name-rva tables-end)
                            (return
                              (Err "export name overlaps the export tables")))
                          (let
                            [name
                              (match (text-at
                                out
                                (& empty.sections)
                                name-rva
                                limit)
                                [(Ok text) text]
                                [(Err why)
                                  (return
                                    (Err (cat.str-cat "export name: " why)))])]
                            (when
                              (and
                                (> k 0)
                                (not
                                  (sort.string-less-borrowed?
                                    (& prior)
                                    (& name))))
                              (return
                                (Err
                                  "export names are not in strictly ascending byte order")))
                            (when
                              (>= index slots)
                              (return
                                (Err "name ordinal outside the address table")))
                            (when
                              (= (array-ref view.slots.slots index).rva 0)
                              (return
                                (Err "a name points at an empty address slot")))
                            (when
                              (>
                                (string.string-length
                                  (& (array-ref view.slots.slots index).name))
                                0)
                              (return (Err "two names share one ordinal")))
                            (set!
                              (array-ref view.slots.slots index).name
                              (string.copy (& name)))
                            (set! prior name)))))))
                (set! view.sections empty.sections)
                (Ok view)))))))))

;: Verify an image's export directory against what the link intended: every
;: export at its ordinal with its name, forwarder text or exact local RVA in a
;: section of the right kind, and nothing else.
(define (verify-image
  [out : (& o (__tl_dyn-array u8))]
  [expected : (& x ImageExports)]) : ResultExports
  (let
    [view
      (match (read-view out)
        [(Ok v) v]
        [(Err why) (return (verify-failure why))])]
    (when
      (!= view.present (> expected.expected.len 0))
      (return
        (verify-failure "directory presence differs from the export table")))
    (unless (> expected.expected.len 0) (return (Ok)))
    (unless
      (string.eq (& view.dll) (& expected.name))
      (return (verify-failure "DLL name differs from the export table")))
    (let
      [used : i64 0]
      (for [x (& expected.expected)]
        (let
          [index (- x.ordinal view.base)]
          (when
            (or (< index 0) (>= index view.slots.len))
            (return
              (verify-failure
                (cat.str-cat
                  "ordinal "
                  (string.int->string x.ordinal)
                  " outside the address table"))))
          (let
            [s : (& view Slot) (& (array-ref view.slots.slots index))]
            (unless
              (string.eq (& s.name) (& x.name))
              (return
                (verify-failure
                  (cat.str-cat
                    "ordinal "
                    (string.int->string x.ordinal)
                    " has the wrong name"))))
            (if (> (string.string-length (& x.forward)) 0)
              (unless
                (string.eq (& s.forward) (& x.forward))
                (return
                  (verify-failure
                    (cat.str-cat
                      "ordinal "
                      (string.int->string x.ordinal)
                      " has the wrong forwarder"))))
              (let
                [i (section-of (& view.sections) s.rva 1)]
                (unless
                  (and
                    (= s.rva x.rva)
                    (= (string.string-length (& s.forward)) 0)
                    (>= i 0))
                  (return
                    (verify-failure
                      (cat.str-cat
                        "ordinal "
                        (string.int->string x.ordinal)
                        " has the wrong RVA"))))
                (let
                  [flags (array-ref view.sections.slots i).flags]
                  [executable (!= (bit-and flags 0x20000000) 0)]
                  [writable (!= (bit-and flags 0x80000000) 0)]
                  (unless
                    (and
                      (= executable (= x.kind code-kind))
                      (or (!= x.kind const-kind) (not writable)))
                    (return
                      (verify-failure
                        (cat.str-cat
                          "ordinal "
                          (string.int->string x.ordinal)
                          " points into a section of the wrong kind")))))))
            (+= used 1))))
      (for [s (& view.slots)]
        (when (= s.rva 0) (+= used 1)))
      (when
        (!= used view.slots.len)
        (return
          (verify-failure "address table holds exports outside the table")))
      (Ok))))

(define (hex [value : i64]) : String
  (let
    [digits "0123456789ABCDEF"]
    [out ""]
    [v value]
    (when (= v 0) (return "0x0"))
    (while (> v 0)
      (set! out (cat.str-cat (string.substring (& digits) (% v 16) 1) out))
      (set! v (/ v 16)))
    (cat.str-cat "0x" out)))

;: The `llvm-readobj --coff-exports` view of an AMD64 image, without its
;: `File:` line: the in-process oracle comparison for checked-in goldens.
(define (readobj-dump [view : (& view ExportView)]) : String
  (let
    [out "Format: COFF-x86-64\nArch: x86_64\nAddressSize: 64bit\n"]
    (for [i (iterator.range 0 view.slots.len)]
      (let
        [s : (& view Slot) (& (array-ref view.slots.slots i))]
        (set!
          out
          (cat.str-cat
            out
            "Export {\n  Ordinal: "
            (string.int->string (+ view.base i))
            "\n  Name: "
            (string.copy (& s.name))
            "\n"
            (if (> (string.string-length (& s.forward)) 0)
              (cat.str-cat "  ForwardedTo: " (string.copy (& s.forward)) "\n")
              (cat.str-cat "  RVA: " (hex s.rva) "\n"))
            "}\n"))))
    out))