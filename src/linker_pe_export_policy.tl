;; DLL export policy (#7125): merge package C-ABI exports, bounded `.def`
;; records (linker_pe_def_reader) and typed `/EXPORT` directive records
;; (linker_coff_directive_reader) into the normalized linker_pe_exports table.
;; Every declaration is a partial constraint on one public name: equal
;; constraints coalesce and keep every origin; two supplied unequal values fail
;; with one diagnostic naming all origins and values.
;;
;; Name policy: public, emitted, forwarder and DLL names are nonempty printable
;; ASCII (0x21..0x7e) and compare by unsigned bytes, never host locale. A
;; right-hand side `DLL.symbol` or `DLL.#ordinal` (split at the first `.`)
;; from a `.def` or `/EXPORT` is a forwarder; a package target, and a public
;; name with no right-hand side, is always a local symbol, dotted or not.
;; Explicit ordinals (1..65535) are reserved first; the rest take the lowest
;; unused ordinals in public-name order. A DLL basename without an extension
;; gets `.dll`; LIBRARY and manifest names must agree ignoring ASCII case.
;;
;; linker_pe_static.link-with-exports normalizes the caller's sources with the
;; `/EXPORT` directives of every selected object and archive member (#7102).
;; The native-link manifest (#7037) will select a DLL target and supply them.
(import linker_coff_export_row as export_row)
(import linker_pe_exports as ex)
(import linker_explain as explain)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String core) as strings)
(import (vector.vector ex.ExportOrigin core) as origin_vec)
(import (vector.vector ex.Export core) as export_vec)
(import (vector.vector ex.ExportDiagnostic core) as diag_vec)
(import linker_coff_directive_reader as drectve)
(import linker_pe_def_reader as def)
(import (vector.vector drectve.CoffDirectiveRecord core) as record_vec)

;: One #6971 package C-ABI export: the public C name, the internal linker
;: identity, its code/data/const kind and source position. If these records
;: gain an explicit NONAME or PRIVATE policy, ExportDecl's noname/private must
;: become tri-state again with their conflict checks restored.
(defstruct PackageExport
  (name String)
  (link String)
  (kind i64)
  (path String)
  (line i64)
  (column i64))

(import (vector.vector PackageExport core) as package_vec)

;: One partial constraint. `target` is "" and `ordinal` -1 when unspecified;
;: `noname`/`private` say NONAME/PRIVATE was written (an unwritten flag
;: constrains nothing, so the flags never conflict); `kind` is -1 or a kind (a
;: DATA flag is `ex.data-kind`, satisfied by data or const).
(defstruct ExportDecl
  (public String)
  (target String)
  (ordinal i64)
  (noname bool)
  (private bool)
  (kind i64)
  (origin ex.ExportOrigin))

(import (vector.vector ExportDecl core) as decl_vec)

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

(define (copy-origin [o : (& ex.ExportOrigin)]) : ex.ExportOrigin
  (ex.ExportOrigin
    o.kind
    (string.copy (& o.source))
    o.section
    o.start
    o.end
    o.line
    o.column))

(define (kind-text [kind : i64]) : String
  (cond
    [(= kind ex.code-kind) "code"]
    [(= kind ex.data-kind) "data"]
    [(= kind ex.const-kind) "const"]
    [else "unspecified"]))

;: The import-library rows (#7127) of a table in declaration order (each
;: export's canonically first origin), the member order llvm-dlltool gives a
;: `.def` file. A local export `bind!` has not resolved (a `.def` file alone,
;: with no linked graph) takes its declared kind: data for DATA, else code.
(define (rows [table : (& t ex.ExportTable)]) : (__tl_dyn-array
    export_row.CoffExport)
  (let
    [keys (strings.with-capacity table.exports.len)]
    (for [e (& table.exports)]
      (strings.push-ref!
        (&mut keys)
        (origin-key (& (array-ref e.origins.slots 0)))))
    (let
      [order (ex.sorted-order (& keys))]
      [out (__tl_make-array export_row.CoffExport table.exports.len)]
      (for [i (iterator.range 0 table.exports.len)]
        (let
          [e : (& t ex.Export)
            (& (array-ref table.exports.slots (array-ref order i)))]
          [r : (& t export_row.CoffExport) (& e.row)]
          (set!
            (array-ref out i)
            (export_row.CoffExport
              (string.copy (& r.public-name))
              (string.copy (& r.emitted-name))
              r.ordinal
              (cond
                [(!= r.kind ex.unset) r.kind]
                [(= e.kind-constraint ex.unset) ex.code-kind]
                [else e.kind-constraint])
              r.private))))
      out)))

(define (default-limits) : ExportLimits
  (ExportLimits 262144 65535 64 4096 16777216 64))

(defenum ResultTable
  (:must-use)
  (Ok ex.ExportTable)
  (Err diag_vec.Vec))

(define (sources [dll : String]) : ExportSources
  (ExportSources dll (package_vec.new) false (def.empty "") (record_vec.new)))

(defenum ResultDefTable
  (:must-use)
  (Ok ex.ExportTable)
  (Err String))

;: The normalized table of the `.def` file `source` alone, whose LIBRARY
;: statement names the DLL (tools/coff-import-lib): the reader's diagnostic,
;: or every policy diagnostic one per line.
(define (def-table [source : (& str)] [data : (& d (__tl_dyn-array u8))]) : ResultDefTable
  (match (def.read source data (& (def.default-limits)))
    [(Err e) (Err (string.copy (& e.message)))]
    [(Ok file)
      (match (normalize
        (& (ExportSources "" (package_vec.new) true file (record_vec.new)))
        (& (default-limits)))
        [(Ok table) (Ok table)]
        [(Err diags) (Err (ex.messages (& diags)))])]))

(define (padded [n : i64]) : String
  (let
    [digits (string.int->string n)]
    [out ""]
    (for [_ (iterator.range (string.string-length (& digits)) 20)]
      (set! out (cat.str-cat out "0")))
    (cat.str-cat out digits)))

;; Canonical origin order: kind, source, section, then start offset.
(define (origin-key [o : (& ex.ExportOrigin)]) : String
  (cat.str-cat
    (string.int->string o.kind)
    (string.copy (& o.source))
    "\n"
    (padded o.section)
    (padded (+ o.start 1))
    (padded o.line)
    (padded o.column)))

;; Raw input in a diagnostic: at most `quote-limit` bytes (backed off to a
;; UTF-8 boundary), then how many bytes were left out.
(define quote-limit : i64
  64)

(define (bounded [text : (& str)]) : String
  (let
    [n (string.string-length text)]
    [cut quote-limit]
    (when (<= n quote-limit) (return (string.copy text)))
    (while (and
      (> cut 0)
      (= (bit-and (cast (string.string-ref text cut) : i64) 0xc0) 0x80))
      (-= cut 1))
    (cat.str-cat
      (string.substring text 0 cut)
      "…(+"
      (string.int->string (- n cut))
      " bytes)")))

(define (printable? [text : (& str)]) : bool
  (let
    [n (string.string-length text)]
    (and
      (> n 0)
      (all? [i (iterator.range 0 n)]
        (let
          [c (cast (string.string-ref text i) : i64)]
          (and (>= c 0x21) (<= c 0x7e)))))))

(define (push-diag!
  [out : (&mut diag_vec.Vec)]
  [limits : (& ExportLimits)]
  [d : ex.ExportDiagnostic]) : unit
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
      ex.unset)
    e.noname
    e.private
    (if e.data
      ex.data-kind
      ex.unset)
    (ex.ExportOrigin
      ex.def-origin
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
    ex.unset
    false
    false
    p.kind
    (ex.ExportOrigin
      ex.package-origin
      (string.copy (& p.path))
      0
      -1
      -1
      p.line
      p.column)))

(defenum ResultDecl
  (Ok ExportDecl)
  (Err String))

;: Parse one typed `/EXPORT` payload, documented by Microsoft as
;: `entry[=internal][,@ordinal[,NONAME]][,DATA]`. Keywords are uppercase.
(define (directive-decl [payload : (& str)] [origin : ex.ExportOrigin]) : ResultDecl
  (let
    [n (string.string-length payload)]
    [fields (strings.new)]
    [from : i64 0]
    [decl (ExportDecl "" "" ex.unset false false ex.unset origin)]
    (for [i (iterator.range 0 (+ n 1))]
      (when
        (or (= i n) (= (string.string-ref payload i) ','))
        (strings.push-ref!
          (&mut fields)
          (string.substring payload from (- i from)))
        (set! from (+ i 1))))
    (let
      [head : (& fields str) (& (array-ref fields.slots 0))]
      [eq : i64 -1]
      (for [i (iterator.range 0 (string.string-length head))]
        (when (and (< eq 0) (= (string.string-ref head i) '=')) (set! eq i)))
      (if (< eq 0)
        (set! decl.public (string.copy head))
        (begin
          (set! decl.public (string.substring head 0 eq))
          (set!
            decl.target
            (string.substring
              head
              (+ eq 1)
              (- (string.string-length head) (+ eq 1))))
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
              (or (!= i 1) (!= decl.kind ex.unset))
              (return (Err "@ordinal must directly follow the export name")))
            (match (def.parse-ordinal f)
              [(Ok value) (set! decl.ordinal value)]
              [(Err _ why) (return (Err (string.copy why)))])]
          [(string.eq f "NONAME")
            (when
              (or (= decl.ordinal ex.unset) (!= i 2))
              (return (Err "NONAME must directly follow @ordinal")))
            (set! decl.noname true)]
          [(string.eq f "DATA")
            (when
              (!= i (- fields.len 1))
              (return (Err "DATA must be the last field")))
            (set! decl.kind ex.data-kind)]
          [else
            (return
              (Err
                (cat.str-cat
                  "unsupported /EXPORT field `"
                  (bounded f)
                  "`; admitted are @ordinal, NONAME and DATA")))])))
    (Ok decl)))

;; ---------------------------------------------------------------------------
;; Merging.
;; Every origin that specifies one field across a group, in origin order, with
;; its value when that value is short (a target is named by origin only).
(define (conflict
  [decls : (& d decl_vec.Vec)]
  [order : (& o (__tl_dyn-array i64))]
  [from : i64]
  [to : i64]
  [field : (& str)]
  [value : (-> (& ExportDecl) String)]) : ex.ExportDiagnostic
  (let
    [public : (& d str)
      (& (array-ref decls.slots (array-ref order from)).public)]
    [text
      (cat.str-cat
        "export "
        (explain.quoted public)
        ": conflicting "
        (string.copy field)
        ":")]
    (for [k (iterator.range from to)]
      (let
        [d : (& d ExportDecl) (& (array-ref decls.slots (array-ref order k)))]
        [v (value d)]
        (cond
          [(string.eq (& v) "") unit]
          [(string.eq (& v) "=")
            (set!
              text
              (cat.str-cat text " (" (ex.origin-text (& d.origin)) ")"))]
          [else
            (set!
              text
              (cat.str-cat text " " v " (" (ex.origin-text (& d.origin)) ")"))])))
    (ex.diag (Conflict) public text)))

;; "=" marks a written target without repeating its unbounded text.
(define (target-value [d : (& ExportDecl)]) : String
  (if (= (string.string-length (& d.target)) 0)
    ""
    "="))

(define (ordinal-value [d : (& ExportDecl)]) : String
  (if (= d.ordinal ex.unset)
    ""
    (cat.str-cat "@" (string.int->string d.ordinal))))

(define (kind-value [d : (& ExportDecl)]) : String
  (if (= d.kind ex.unset)
    ""
    (kind-text d.kind)))

;; A field that two declarations supply with unequal values.
(define conflicted : i64
  -2)

;; Merge two tri-state constraints, `ex.unset` filling in.
(define (merged [current : i64] [value : i64]) : i64
  (cond
    [(= value ex.unset) current]
    [(or (= current ex.unset) (= current value)) value]
    [else conflicted]))

;; Merge two kind constraints. DATA accepts const.
(define (merge-kind [a : i64] [b : i64]) : i64
  (if (or
    (and (= a ex.data-kind) (= b ex.const-kind))
    (and (= a ex.const-kind) (= b ex.data-kind)))
    ex.const-kind
    (merged a b)))

(defenum ResultForward
  (Ok ex.ExportTarget)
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

;; A byte a DLL basename may hold: no path separator, drive colon or
;; Windows-reserved wildcard or quote.
(define (basename-byte? [c : char]) : bool
  (not
    (or
      (= c '/')
      (= c '\\')
      (= c ':')
      (= c '"')
      (= c '*')
      (= c '?')
      (= c '<')
      (= c '>')
      (= c '|'))))

;: Classify `DLL.symbol` or `DLL.#ordinal`. The module part is a basename:
;: no drive, slash, backslash or traversal can be spelled in it.
;: An error is a predicate about the forwarder; it never repeats the text.
(define (forwarder [text : (& str)] [max-bytes : i64]) : ResultForward
  (let
    [n (string.string-length text)]
    [dot : i64 -1]
    (for [i (iterator.range 0 n)]
      (when (and (< dot 0) (= (string.string-ref text i) '.')) (set! dot i)))
    (unless (printable? text) (return (Err "is not printable ASCII")))
    (when
      (or (<= dot 0) (= dot (- n 1)))
      (return (Err "needs a nonempty DLL and export name around its first `.`")))
    (when
      (or (> dot max-bytes) (> (- n (+ dot 1)) max-bytes))
      (return
        (Err
          (cat.str-cat
            "exceeds "
            (string.int->string max-bytes)
            " bytes in its DLL basename or export name"))))
    (let
      [dll (string.substring text 0 dot)]
      [rest (string.substring text (+ dot 1) (- n (+ dot 1)))]
      (for [i (iterator.range 0 dot)]
        (let
          [c (string.string-ref text i)]
          (when
            (not (basename-byte? c))
            (return (Err "names a path, not a DLL basename")))))
      (if (= (string.string-ref (& rest) 0) '#')
        (let
          [ordinal (forward-ordinal (& rest))]
          (if (< ordinal 0)
            (Err
              "has a `#ordinal` that is not a decimal 1..65535 without leading zeros")
            (Ok (Forward dll "" ordinal))))
        (Ok (Forward dll rest -1))))))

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
  (Err ex.ExportDiagnostic))

;; A basename gets `.dll` when it has no extension.
(define (dll-name [name : (& str)]) : ResultDll
  (let
    [n (string.string-length name)]
    [dot : i64 -1]
    (unless
      (printable? name)
      (return
        (Err
          (ex.diag
            (InvalidDll)
            name
            (cat.str-cat "DLL name `" (bounded name) "` is not printable ASCII")))))
    (for [i (iterator.range 0 n)]
      (let
        [c (string.string-ref name i)]
        (when (= c '.') (set! dot i))
        (when
          (not (basename-byte? c))
          (return
            (Err
              (ex.diag
                (InvalidDll)
                name
                (cat.str-cat
                  "DLL name `"
                  (bounded name)
                  "` must be a basename, not a path")))))))
    (when
      (or (= dot 0) (= dot (- n 1)))
      (return
        (Err
          (ex.diag
            (InvalidDll)
            name
            (cat.str-cat
              "DLL name `"
              (bounded name)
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
          (ex.diag
            (DllMismatch)
            (& manifest)
            (cat.str-cat
              "DLL name `"
              (bounded (& manifest))
              "` (manifest) differs from LIBRARY `"
              (bounded (& sources.def.library-name.text))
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
            (ex.diag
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

(define (fail-one [kind : ex.ExportErrorKind] [message : String]) : ResultTable
  (let
    [out (diag_vec.new)]
    (diag_vec.push-ref! (&mut out) (ex.diag kind "" message))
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
        [(drectve.CoffDirective.Export payload)
          (let
            [origin
              (ex.ExportOrigin
                ex.directive-origin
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
                  (ex.diag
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
                      (bounded payload)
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
        [order (ex.sorted-order (& keys))]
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
            (ex.diag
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
          (Ok (ex.ExportTable dll (by-ordinal exports) -1 -1)))))))

(defenum ResultExport
  (Ok ex.Export)
  (Err ex.ExportDiagnostic))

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
    [target-from : i64 -1]
    [ordinal ex.unset]
    [noname false]
    [private false]
    [kind ex.unset]
    [origins (origin_vec.new)]
    (when
      (> (string.string-length public) limits.max-name-bytes)
      (return
        (Err
          (ex.diag
            (InvalidName)
            public
            (cat.str-cat
              "export name ("
              (ex.origin-text (& first.origin))
              ") exceeds "
              (string.int->string limits.max-name-bytes)
              " bytes")))))
    (unless
      (printable? public)
      (return
        (Err
          (ex.diag
            (InvalidName)
            public
            (cat.str-cat
              "export name `"
              (bounded public)
              "` ("
              (ex.origin-text (& first.origin))
              ") is not printable ASCII")))))
    (when
      (> (- to from) limits.max-origins)
      (return
        (Err
          (ex.diag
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
              (set! target (string.copy (& d.target)))
              (set! target-from k)]
            [(not (string.eq (& target) (& d.target)))
              (return
                (Err (conflict decls order from to "target" target-value)))]
            [else unit])
          (when (= d.origin.kind ex.package-origin) (set! package-target true)))
        (set! ordinal (merged ordinal d.ordinal))
        (when d.noname (set! noname true))
        (when d.private (set! private true))
        (set! kind (merge-kind kind d.kind))
        (cond
          [(= ordinal conflicted)
            (return
              (Err (conflict decls order from to "ordinal" ordinal-value)))]
          [(= kind conflicted)
            (return (Err (conflict decls order from to "kind" kind-value)))]
          [else unit])))
    (when
      (and (!= ordinal ex.unset) (or (< ordinal 1) (> ordinal 65535)))
      (return
        (Err
          (ex.diag
            (OrdinalRange)
            public
            (cat.str-cat
              "export `"
              (string.copy public)
              "`: ordinal "
              (string.int->string ordinal)
              " is outside 1..65535")))))
    (when
      (and noname (= ordinal ex.unset))
      (return
        (Err
          (ex.diag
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
      [resolved : ex.ExportTarget (Local "")]
      (if (and has-dot written-target (not package-target))
        (match (forwarder (& local-target) limits.max-name-bytes)
          [(Ok t) (set! resolved t)]
          [(Err why)
            (return
              (Err
                (ex.diag
                  (InvalidForwarder)
                  public
                  (cat.str-cat
                    "export `"
                    (string.copy public)
                    "`: forwarder ("
                    (ex.origin-text
                      (&
                        (array-ref decls.slots (array-ref order target-from)).origin))
                    ") "
                    why))))])
        (begin
          (when
            (> (string.string-length (& local-target)) limits.max-name-bytes)
            (return
              (Err
                (ex.diag
                  (InvalidName)
                  public
                  (cat.str-cat
                    "export `"
                    (string.copy public)
                    "`: target ("
                    (ex.origin-text
                      (&
                        (array-ref decls.slots (array-ref order target-from)).origin))
                    ") exceeds "
                    (string.int->string limits.max-name-bytes)
                    " bytes")))))
          (set! resolved (Local local-target))))
      (Ok
        (ex.Export
          (export_row.CoffExport
            (string.copy public)
            (if noname
              ""
              (string.copy public))
            ordinal
            (match (& resolved)
              [(Local _) ex.unset]
              [(Forward _ _ _)
                (if (= kind ex.unset)
                  ex.code-kind
                  kind)])
            private)
          resolved
          kind
          origins)))))

;; Explicit ordinals are unique: report each reused one with both owners.
(define (check-ordinals
  [exports : (& x export_vec.Vec)]
  [diags : (&mut diag_vec.Vec)]
  [limits : (& ExportLimits)]) : unit
  (let
    [owner (__tl_make-array i64 65536)]
    (for [i (iterator.range 0 exports.len)]
      (let
        [e : (& x ex.Export) (& (array-ref exports.slots i))]
        [o e.row.ordinal]
        (when
          (> o 0)
          (if (> (array-ref owner o) 0)
            (let
              [prior : (& x ex.Export)
                (& (array-ref exports.slots (- (array-ref owner o) 1)))]
              (push-diag!
                diags
                limits
                (ex.diag
                  (DuplicateOrdinal)
                  (& e.row.public-name)
                  (cat.str-cat
                    "ordinal "
                    (string.int->string o)
                    " is declared by `"
                    (string.copy (& prior.row.public-name))
                    "` ("
                    (ex.first-origin prior)
                    ") and `"
                    (string.copy (& e.row.public-name))
                    "` ("
                    (ex.first-origin e)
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
        (= (array-ref exports.slots i).row.ordinal ex.unset)
        (while (and (<= next 65535) (array-ref taken next))
          (+= next 1))
        (when
          (> next 65535)
          (push-diag!
            diags
            limits
            (ex.diag (OrdinalSpace) "" "no free ordinal is left in 1..65535"))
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
            (ex.Export
              (export_row.CoffExport "" "" 0 0 false)
              (Local "")
              ex.unset
              (origin_vec.new))))))
    out))