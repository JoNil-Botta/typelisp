;; DSO provider selection for a dynamic ELF output (#8293).
;;
;; `select` walks a link's ordered input events the way GNU ld does. It decides
;; which shared objects become DT_NEEDED entries, and which provider and
;; version each symbol reference of the regular objects binds to. It is pure:
;; every input is a view the caller already read (objects, archive members,
;; DSOs, linker scripts), and a library lookup resolves only against the
;; profile's declared `InventoryFile` rows, in `SearchRoot` order. No host
;; directory is ever probed.
;;
;; Semantics:
;; - Regular objects and pulled archive members define and reference names. A
;;   regular definition always wins over a DSO definition.
;; - An archive member is pulled only for a strong reference that is still
;;   unbound. A GROUP rescans its archives until nothing more is pulled.
;; - A DSO outside AS_NEEDED is always retained. Inside AS_NEEDED it is
;;   retained only if, when it is reached, it binds a strong reference that is
;;   still unbound; a dropped DSO contributes nothing to the link.
;; - Every retained DSO's definitions stay visible to references added later.
;;   The first retained DSO in input order that defines a name wins; a later
;;   strong definition is traced as interposed, not diagnosed.
;; - `name` binds to the default (`@@`) version and never to a hidden one;
;;   `name@V` binds to version V, hidden or not; `name@@V` binds to V only
;;   where V is the default. Hidden and internal references never bind to a
;;   DSO.
;; - Deviation from GNU ld: GNU ld also keeps an AS_NEEDED DSO that binds a
;;   strong undefined reference of another needed DSO which does not list it
;;   in its own DT_NEEDED. References from DSOs are not modelled here, so such
;;   a DSO is dropped; every drop where no retained DSO lists the dropped name
;;   adds an `unmodelled` trace entry, so the case is never silent.
;; - Two retained inputs with one DT_NEEDED name are an `AmbiguousProvider`:
;;   the loader can load only one of them.
;; - The DT_NEEDED names of retained DSOs must be declared by the profile or be
;;   another input's DT_NEEDED name. They are checked, never recorded.
;;
;; Output contract, consumed by the binding plan (#8292) and the version
;; sections (#8297):
;; - `needed` lists the DT_NEEDED providers in output order. Each row holds
;;   the index of its `SelectFile`, its DT_NEEDED name (the soname, else the
;;   file label) and the versions bound against it in first-binding order.
;;   `NeededVersion.index` is the provider's own Verdef index and `hash` the
;;   ELF hash of the version name, as Vernaux needs them.
;; - `bindings` holds one row per distinct reference as written (`name`,
;;   `name@V` or `name@@V`), in first-reference order. `target` is exactly one
;;   of `BoundOutput` (the output defines it), `BoundObject file`,
;;   `BoundMember file member`, `BoundDso needed symbol version` (a `needed`
;;   row, the provider's dynsym index, and a row of that provider's
;;   `versions`, or -1 when unversioned) or `Unbound`. An unbound weak
;;   reference is not diagnosed.
;; - `trace` names every kept or dropped DSO, every pulled archive member,
;;   every lookup candidate rejected, every interposition and every
;;   transitive check. `diagnostics` is empty exactly when the selection is
;;   usable.
(import linker_elf_dso_reader as dso)
(import linker_elf_object_reader as elf)
(import linker_elf_dynamic as dynamic)
(import linker_elf_version_codec as versions)
(import linker_script_subset as script)
(import native_link_manifest_types as native)
(import stdlib.byte_buf)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.str_cat_runtime as cat)
(import (hashmap.hashmap String i64) as names)
(import (hashmap.hashmap i64 i64) as keys)
(import (vector.vector String) as strings)
(import (vector.vector i64 core) as ints)

;: One global or weak symbol of a regular object. `local` marks a hidden or
;: internal reference, which must bind inside the output.
(defstruct ObjectSymbol
  (name String)
  (defined bool)
  (weak bool)
  (local bool))

(import (vector.vector ObjectSymbol core) as object_symbols)

(defstruct ObjectView
  (symbols object_symbols.Vec))

(import (vector.vector ObjectView core) as object_views)

;: A version a provider defines; `index` is its Verdef index.
(defstruct NeededVersion
  (name String)
  (hash i64)
  (index i64))

(import (vector.vector NeededVersion core) as needed_versions)

;: One exported dynamic definition. `version` is a row of `DsoView.versions`,
;: or -1 when unversioned; `next` chains definitions of the same name.
(defstruct DsoDefinition
  (version i64)
  (hidden bool)
  (weak bool)
  (symbol i64)
  (next i64))

(import (vector.vector DsoDefinition core) as definitions)

(defstruct DsoView
  (soname String)
  (needed strings.Vec)
  (versions needed_versions.Vec)
  (definitions definitions.Vec)
  (by-name names.Map))

(defenum InputBody
  (ObjectInput ObjectView)
  (ArchiveInput object_views.Vec)
  (DsoInput DsoView)
  (ScriptInput script.LinkerScript))

(defstruct SelectFile
  (label String)
  (body InputBody))

(import (vector.vector SelectFile core) as select_files)

;: A file the profile declares: its search root, leaf name and full path. A
;: lookup matches `root` and `name`; a linker-script path matches `path`.
(defstruct InventoryFile
  (root String)
  (name String)
  (path String)
  (file i64))

(import (vector.vector InventoryFile core) as inventory_files)

;: The ordered link events. `AsNeeded` and `Preference` switch the region
;: for what follows, like GNU ld's `--as-needed` and `-Bstatic`.
(defenum SelectEvent
  (UseFile i64)
  (Lookup String)
  (SearchRoot String)
  (BeginGroup)
  (EndGroup)
  (AsNeeded bool)
  (Preference native.LibraryPreference))

(import (vector.vector SelectEvent core) as select_events)

;: `output-defined` names the symbols the output itself defines, such as
;: `_GLOBAL_OFFSET_TABLE_`.
(defstruct SelectRequest
  (files select_files.Vec)
  (inventory inventory_files.Vec)
  (events select_events.Vec)
  (output-defined strings.Vec))

(defstruct NeededProvider
  (file i64)
  (name String)
  (versions needed_versions.Vec))

(import (vector.vector NeededProvider core) as needed_providers)

(defenum RequestKind
  (DefaultVersion)
  (ExactVersion)
  (DefaultNamedVersion))

(defenum BindingTarget
  (Unbound)
  (BoundOutput)
  (BoundObject i64)
  (BoundMember i64 i64)
  (BoundDso i64 i64 i64))

(defstruct Binding
  (reference String)
  (name String)
  (version String)
  (kind RequestKind)
  (weak bool)
  (local bool)
  (target BindingTarget))

(import (vector.vector Binding core) as select_bindings)

(defenum Diagnostic
  ;; reference
  (MissingProvider String)
  ;; provider, reference, requested version, available definitions
  (MissingVersion String String String String)
  ;; DT_NEEDED name, first label, second label
  (AmbiguousProvider String String String)
  ;; provider, its DT_NEEDED name
  (MissingTransitive String String)
  ;; input as written, reason
  (MissingInput String String)
  (InvalidInput String String))

(import (vector.vector Diagnostic core) as select_diagnostics)

(defstruct DsoSelection
  (needed needed_providers.Vec)
  (bindings select_bindings.Vec)
  ;; The objects and archive members read, in order, by origin: `file *
  ;; member-scale` for an object, plus member + 1 for an archive member.
  (absorbed ints.Vec)
  (trace strings.Vec)
  (diagnostics select_diagnostics.Vec))

(defenum DsoViewResult
  (ViewReady DsoView)
  (ViewFailed dso.DsoError))

(define member-scale : i64
  1048576)
(define max-script-depth : i64
  8)

(define (span-string
  [data : (& b (__tl_dyn-array u8))]
  [span : (& s elf.ElfSpan)]) : String
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 span.size)]
    [i : i64 0]
    (while (< i span.size)
      (set! (array-ref out i) (array-ref data (+ span.offset i)))
      (set! i (+ i 1)))
    (byte_buf.to-string (byte_buf.ByteBuf out span.size))))

;: The global and weak symbols of a read relocatable object.
(define (object-view [object : (& o (elf.ElfObject input))]) : ObjectView
  (let
    [out : ObjectView (ObjectView (object_symbols.new))]
    (for [i (iterator.range 1 (array-length object.symbols))]
      (let
        [symbol : (& o elf.ElfSymbol) (& (array-ref object.symbols i))]
        (when
          (and
            (> symbol.name.size 0)
            (match symbol.binding
              [(or (Global) (Weak) (GnuUnique)) true]
              [_ false])
            (match symbol.symbol-type
              [(or (SectionSymbol) (FileSymbol)) false]
              [_ true]))
          (object_symbols.push-ref!
            (&mut out.symbols)
            (ObjectSymbol
              (span-string object.bytes (& symbol.name))
              (match symbol.section
                [(Undefined) false]
                [_ true])
              (match symbol.binding
                [(Weak) true]
                [_ false])
              (match symbol.visibility
                [(or (Hidden) (Internal)) true]
                [_ false]))))))
    out))

;: The soname, DT_NEEDED names and exported definitions of a read DSO.
(define (dso-view [object : (& o (dso.DsoObject input))]) : DsoViewResult
  (let
    [request : dso.DsoReadRequest
      (dso.DsoReadRequest
        (elf.clone-elf-identity (& object.identity))
        (dso.default-limits))]
    [check : dso.DsoCheck (dso.new-check (& request))]
    [view : DsoView
      (DsoView
        (span-string object.bytes (& object.soname))
        (strings.new)
        (needed_versions.new)
        (definitions.new)
        (names.new))]
    [rows : keys.Map (keys.new)]
    (for [i (iterator.range 0 (array-length object.entries))]
      (let
        [entry : (& o dso.DsoDynamic) (& (array-ref object.entries i))]
        (when
          (= entry.tag dynamic.dt-needed)
          (strings.push-ref!
            (&mut view.needed)
            (span-string object.bytes (& entry.name))))))
    (for [i (iterator.range 1 (array-length object.symbols))]
      (let
        [symbol : (& o elf.ElfSymbol) (& (array-ref object.symbols i))]
        [raw : i64
          (match object.versions
            [(Unversioned) 1]
            [(Versioned table) (cast (array-ref table.symbols i) : i64)])]
        [id : i64 (bit-and raw versions.index-mask)]
        (when
          (and check.ok (dso.exported? symbol) (> id 0))
          (let
            [row : i64 (keys.lookup-value-or (keys.get (& rows) id) -1)]
            (when
              (and (< row 0) (> id 1))
              (let
                [span : elf.ElfSpan (dso.version-name! object i (&mut check))]
                (set! row view.versions.len)
                (needed_versions.push-ref!
                  (&mut view.versions)
                  (NeededVersion
                    (span-string object.bytes (& span))
                    (versions.elf-hash
                      object.bytes
                      span.offset
                      (+ span.offset span.size))
                    id))
                (keys.insert-ref! (&mut rows) id row)))
            (let
              [name : String (span-string object.bytes (& symbol.name))]
              [prior : i64
                (names.lookup-value-or
                  (names.get-borrowed (& view.by-name) (& name))
                  -1)]
              (definitions.push-ref!
                (&mut view.definitions)
                (DsoDefinition
                  row
                  (!= (bit-and raw versions.index-hidden) 0)
                  (match symbol.binding
                    [(Weak) true]
                    [_ false])
                  i
                  prior))
              (names.insert-ref!
                (&mut view.by-name)
                name
                (- view.definitions.len 1)))))))
    (if check.ok
      (ViewReady view)
      (ViewFailed (dso.clone-dso-error (& check.error))))))

(defstruct Selector
  (bindings select_bindings.Vec)
  (by-reference names.Map)
  ;; name -> file * member-scale + member + 1 (0 for an object input)
  (regular names.Map)
  (output names.Map)
  ;; `needed` row -> SelectFile index
  (retained ints.Vec)
  (by-needed-name names.Map)
  ;; file * member-scale + member -> 1
  (pulled keys.Map)
  (absorbed ints.Vec)
  (needed needed_providers.Vec)
  (trace strings.Vec)
  (diagnostics select_diagnostics.Vec)
  (roots strings.Vec)
  (as-needed bool)
  (prefer-static bool)
  (group-depth i64)
  (group ints.Vec))

(define (trace! [s : (&mut Selector)] [line : String]) : unit
  (strings.push-ref! (&mut s.trace) line))

(define (diagnose! [s : (&mut Selector)] [d : Diagnostic]) : unit
  (select_diagnostics.push-ref! (&mut s.diagnostics) d))

(define (file-at [request : (& r SelectRequest)] [file : i64]) : (&
    r
    SelectFile)
  (& (array-ref request.files.slots file)))

(define (view-of [request : (& r SelectRequest)] [file : i64]) : (& r DsoView)
  (let
    [f : (& r SelectFile) (file-at request file)]
    (match f.body
      [(DsoInput view) (& view)]
      [_ (io.panic "linker_elf_dso_select: retained input is not a DSO")])))

;: `name`, `name@V` or `name@@V` split into its parts.
(define (new-binding [reference : (& str)] [weak : bool] [local : bool]) : Binding
  (let
    [at : i64 (string.index-of-byte reference 0 (cast 64 : u8))]
    [size : i64 (string.string-length reference)]
    (cond
      [(< at 0)
        (Binding
          (string.copy reference)
          (string.copy reference)
          ""
          (DefaultVersion)
          weak
          local
          (Unbound))]
      [(= (string.index-of-byte reference (+ at 1) (cast 64 : u8)) (+ at 1))
        (Binding
          (string.copy reference)
          (string.substring reference 0 at)
          (string.substring reference (+ at 2) (- size (+ at 2)))
          (DefaultNamedVersion)
          weak
          local
          (Unbound))]
      [else
        (Binding
          (string.copy reference)
          (string.substring reference 0 at)
          (string.substring reference (+ at 1) (- size (+ at 1)))
          (ExactVersion)
          weak
          local
          (Unbound))])))

;: The definition `b` binds to in `view`, or -1.
(define (find-definition [view : (& v DsoView)] [b : (& Binding)]) : i64
  (let
    [i : i64
      (names.lookup-value-or
        (names.get-borrowed (& view.by-name) (& b.name))
        -1)]
    (while (>= i 0)
      (let
        [d : (& v DsoDefinition) (& (array-ref view.definitions.slots i))]
        [same : bool
          (if (>= d.version 0)
            (string.eq
              (& (array-ref view.versions.slots d.version).name)
              (& b.version))
            (= (string.string-length (& b.version)) 0))]
        (when
          (match b.kind
            [(DefaultVersion) (not d.hidden)]
            [(ExactVersion) same]
            [(DefaultNamedVersion) (and (not d.hidden) same)])
          (return i))
        (set! i d.next)))
    -1))

(define (regular-target [origin : i64]) : BindingTarget
  (let
    [member : i64 (% origin member-scale)]
    (if (= member 0)
      (BoundObject (/ origin member-scale))
      (BoundMember (/ origin member-scale) (- member 1)))))

(define (unbound? [b : (& Binding)]) : bool
  (match b.target
    [(Unbound) true]
    [_ false]))

(define (reference!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [name : (& str)]
  [weak : bool]
  [local : bool]) : unit
  (let
    [row : i64
      (names.lookup-value-or (names.get-borrowed (& s.by-reference) name) -1)]
    (when
      (>= row 0)
      (unless weak (set! (array-ref s.bindings.slots row).weak false))
      (when local (set! (array-ref s.bindings.slots row).local true))
      (return unit))
    (let
      [b : Binding (new-binding name weak local)]
      [origin : i64
        (names.lookup-value-or (names.get-borrowed (& s.regular) name) -1)]
      (cond
        [(>= origin 0) (set! b.target (regular-target origin))]
        [(names.contains-borrowed? (& s.output) name)
          (set! b.target (BoundOutput))]
        [local unit]
        [else
          (let
            [k : i64 0]
            (while (and (< k s.retained.len) (unbound? (& b)))
              (let
                [def : i64
                  (find-definition
                    (view-of request (array-ref s.retained.slots k))
                    (& b))]
                (when (>= def 0) (set! b.target (BoundDso k def -1))))
              (set! k (+ k 1))))])
      (names.insert-ref!
        (&mut s.by-reference)
        (string.copy name)
        s.bindings.len)
      (select_bindings.push-ref! (&mut s.bindings) b))))

(define (absorb!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [view : (& ov ObjectView)]
  [origin : i64]) : unit
  (ints.push-ref! (&mut s.absorbed) origin)
  (for [i (iterator.range 0 view.symbols.len)]
    (let
      [symbol : (& ov ObjectSymbol) (& (array-ref view.symbols.slots i))]
      (when
        (and
          symbol.defined
          (not (names.contains-borrowed? (& s.regular) (& symbol.name))))
        (names.insert-ref!
          (&mut s.regular)
          (string.copy (& symbol.name))
          origin)
        (let
          [row : i64
            (names.lookup-value-or
              (names.get-borrowed (& s.by-reference) (& symbol.name))
              -1)]
          (when
            (and
              (>= row 0)
              (match (array-ref s.bindings.slots row).target
                [(or (Unbound) (BoundDso _ _ _)) true]
                [_ false]))
            (set!
              (array-ref s.bindings.slots row).target
              (regular-target origin)))))))
  (for [i (iterator.range 0 view.symbols.len)]
    (let
      [symbol : (& ov ObjectSymbol) (& (array-ref view.symbols.slots i))]
      (unless
        symbol.defined
        (reference! s request (& symbol.name) symbol.weak symbol.local)))))

;: The binding row a member would satisfy: a strong unbound reference to a
;: name it defines, or -1.
(define (wanted [s : (& sl Selector)] [member : (& m ObjectView)]) : i64
  (for [i (iterator.range 0 member.symbols.len)]
    (let
      [symbol : (& m ObjectSymbol) (& (array-ref member.symbols.slots i))]
      [row : i64
        (names.lookup-value-or
          (names.get-borrowed (& s.by-reference) (& symbol.name))
          -1)]
      (when
        (and
          symbol.defined
          (>= row 0)
          (not (array-ref s.bindings.slots row).weak)
          (unbound? (& (array-ref s.bindings.slots row))))
        (return row))))
  -1)

;: Pull members until none is wanted; whether any was pulled.
(define (scan-archive!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [file : i64]) : bool
  (let
    [f : (& r SelectFile) (file-at request file)]
    [any : bool false]
    [again : bool true]
    (match f.body
      [(ArchiveInput members)
        (while again
          (set! again false)
          (for [m (iterator.range 0 members.len)]
            (let
              [key : i64 (+ (* file member-scale) m)]
              [member : (& r ObjectView) (& (array-ref members.slots m))]
              (unless
                (keys.contains? (& s.pulled) key)
                (let
                  [row : i64 (wanted s member)]
                  (when
                    (>= row 0)
                    (keys.insert-ref! (&mut s.pulled) key 1)
                    (let
                      [line : String
                        (cat.str-cat
                          "pulled "
                          (& f.label)
                          " member "
                          (string.int->string m)
                          " for "
                          (& (array-ref s.bindings.slots row).reference))]
                      (trace! s line))
                    (absorb! s request member (+ key 1))
                    (set! again true)
                    (set! any true)))))))]
      [_ unit])
    any))

;: The first strong unbound reference `view` would bind, or -1.
(define (as-needed-row [s : (& sl Selector)] [view : (& v DsoView)]) : i64
  (for [i (iterator.range 0 s.bindings.len)]
    (let
      [b : (& sl Binding) (& (array-ref s.bindings.slots i))]
      (when
        (and
          (not b.weak)
          (not b.local)
          (unbound? b)
          (>= (find-definition view b) 0))
        (return i))))
  -1)

;: Whether a retained DSO lists `name` among its own DT_NEEDED entries.
(define (listed?
  [s : (& Selector)]
  [request : (& r SelectRequest)]
  [name : (& str)]) : bool
  (for [k (iterator.range 0 s.retained.len)]
    (let
      [view : (& r DsoView) (view-of request (array-ref s.retained.slots k))]
      (for [j (iterator.range 0 view.needed.len)]
        (when
          (string.eq (& (array-ref view.needed.slots j)) name)
          (return true)))))
  false)

(define (load-dso!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [file : i64]
  [as-needed : bool]) : unit
  (let
    [f : (& r SelectFile) (file-at request file)]
    [view : (& r DsoView) (view-of request file)]
    [name : (& r str)
      (if (> (string.string-length (& view.soname)) 0)
        (& view.soname)
        (& f.label))]
    (when
      as-needed
      (let
        [row : i64 (as-needed-row s view)]
        (when
          (< row 0)
          (trace!
            s
            (cat.str-cat
              "dropped "
              (& f.label)
              ": AS_NEEDED and binds no strong unresolved reference"))
          (unless
            (listed? s request name)
            (trace!
              s
              (cat.str-cat
                "unmodelled "
                (& f.label)
                ": no needed DSO lists "
                name
                " in DT_NEEDED; references from needed DSOs are not modelled")))
          (return unit))
        (let
          [line : String
            (cat.str-cat
              "kept "
              (& f.label)
              ": AS_NEEDED, binds "
              (& (array-ref s.bindings.slots row).reference))]
          (trace! s line))))
    (let
      [prior : i64
        (names.lookup-value-or
          (names.get-borrowed (& s.by-needed-name) name)
          -1)]
      (when
        (>= prior 0)
        (let
          [first : i64 (array-ref s.needed.slots prior).file]
          [earlier : (& r SelectFile) (file-at request first)]
          (unless
            (= first file)
            (diagnose!
              s
              (AmbiguousProvider
                (string.copy name)
                (string.copy (& earlier.label))
                (string.copy (& f.label)))))
          (return unit))))
    (unless
      as-needed
      (trace! s (cat.str-cat "kept " (& f.label) ": linked outside AS_NEEDED")))
    (let
      [row : i64 s.needed.len]
      (needed_providers.push-ref!
        (&mut s.needed)
        (NeededProvider file (string.copy name) (needed_versions.new)))
      (names.insert-ref! (&mut s.by-needed-name) (string.copy name) row)
      (ints.push-ref! (&mut s.retained) file)
      (for [i (iterator.range 0 s.bindings.len)]
        (let
          [def : i64
            (if (array-ref s.bindings.slots i).local
              -1
              (find-definition view (& (array-ref s.bindings.slots i))))]
          [first : i64
            (match (array-ref s.bindings.slots i).target
              [(Unbound) -1]
              [(BoundDso first _ _) first]
              [_ -2])]
          (cond
            [(< def 0) unit]
            [(= first -1)
              (set! (array-ref s.bindings.slots i).target (BoundDso row def -1))]
            [(and
                (>= first 0)
                (not (array-ref view.definitions.slots def).weak))
              (let
                [line : String
                  (cat.str-cat
                    "interposed "
                    (& (array-ref s.bindings.slots i).reference)
                    ": "
                    (& (array-ref s.needed.slots first).name)
                    " wins over "
                    (& f.label))]
                (trace! s line))]
            [else unit]))))))

(define (find-inventory
  [request : (& r SelectRequest)]
  [root : (& str)]
  [name : (& str)]) : i64
  (for [i (iterator.range 0 request.inventory.len)]
    (let
      [row : (& r InventoryFile) (& (array-ref request.inventory.slots i))]
      (when
        (and (string.eq (& row.root) root) (string.eq (& row.name) name))
        (return row.file))))
  -1)

;: Resolve `-lNAME` against the profile's search roots in order. A static
;: preference region admits only `libNAME.a`; otherwise `libNAME.so` is tried
;: before `libNAME.a` in each root.
(define (lookup-file!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [name : (& str)]) : i64
  (let
    [shared : String (cat.str-cat "lib" name ".so")]
    [archive : String (cat.str-cat "lib" name ".a")]
    (for [r (iterator.range 0 s.roots.len)]
      (let
        [root : String (string.copy (& (array-ref s.roots.slots r)))]
        [so : i64 (find-inventory request (& root) (& shared))]
        [a : i64 (find-inventory request (& root) (& archive))]
        (cond
          [(and (not s.prefer-static) (>= so 0))
            (trace!
              s
              (cat.str-cat "found -l" name ": " (& root) "/" (& shared)))
            (return so)]
          [(not s.prefer-static)
            (trace!
              s
              (cat.str-cat
                "rejected -l"
                name
                ": "
                (& root)
                "/"
                (& shared)
                " is not declared by the profile"))]
          [(>= so 0)
            (trace!
              s
              (cat.str-cat
                "rejected -l"
                name
                ": "
                (& root)
                "/"
                (& shared)
                " is outside the static preference region"))]
          [else unit])
        (when
          (>= a 0)
          (trace! s (cat.str-cat "found -l" name ": " (& root) "/" (& archive)))
          (return a))
        (trace!
          s
          (cat.str-cat
            "rejected -l"
            name
            ": "
            (& root)
            "/"
            (& archive)
            " is not declared by the profile"))))
    (diagnose!
      s
      (MissingInput
        (cat.str-cat "-l" name)
        (if (= s.roots.len 0)
          "no search root is declared"
          "no search root declares a candidate")))
    -1))

(define (begin-group! [s : (&mut Selector)]) : unit
  (set! s.group-depth (+ s.group-depth 1)))

(define (end-group! [s : (&mut Selector)] [request : (& r SelectRequest)]) : unit
  (when (<= s.group-depth 0) (return unit))
  (set! s.group-depth (- s.group-depth 1))
  (when
    (= s.group-depth 0)
    (let
      [again : bool true]
      (while again
        (set! again false)
        (for [k (iterator.range 0 s.group.len)]
          (when
            (scan-archive! s request (array-ref s.group.slots k))
            (set! again true)))))
    (set! s.group (ints.new))))

(define (script-path [request : (& r SelectRequest)] [path : (& str)]) : i64
  (for [i (iterator.range 0 request.inventory.len)]
    (when
      (string.eq (& (array-ref request.inventory.slots i).path) path)
      (return (array-ref request.inventory.slots i).file)))
  -1)

;: A script's bare file name (no `/`) that names no declared path, as GNU ld
;: then looks it up: that name in each search root, in order.
(define (script-name
  [s : (& Selector)]
  [request : (& r SelectRequest)]
  [name : (& str)]) : i64
  (when (string.contains name "/") (return -1))
  (for [r (iterator.range 0 s.roots.len)]
    (let
      [found : i64
        (find-inventory request (& (array-ref s.roots.slots r)) name)]
      (when (>= found 0) (return found))))
  -1)

(define (script-inputs!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [file : i64]
  [first : i64]
  [count : i64]
  [as-needed : bool]
  [depth : i64]) : unit
  (let
    [f : (& r SelectFile) (file-at request file)]
    (match f.body
      [(ScriptInput body)
        (for [j (iterator.range first (+ first count))]
          (let
            [input : (& r script.LinkerScriptInput)
              (& (array-ref body.inputs.slots j))]
            [target : i64
              (match input.kind
                [(Library) (lookup-file! s request (& input.name))]
                [(Path)
                  (let
                    [exact : i64 (script-path request (& input.name))]
                    (if (>= exact 0)
                      exact
                      (script-name s request (& input.name))))])]
            (if (>= target 0)
              (use-file! s request target (or as-needed input.as-needed) depth)
              (match input.kind
                [(Library) unit]
                [(Path)
                  (diagnose!
                    s
                    (MissingInput
                      (string.copy (& input.name))
                      (cat.str-cat
                        "named by "
                        (& f.label)
                        " but not declared by the profile")))]))))]
      [_ unit])))

(define (expand-script!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [file : i64]
  [as-needed : bool]
  [depth : i64]) : unit
  (let
    [f : (& r SelectFile) (file-at request file)]
    (when
      (>= depth max-script-depth)
      (diagnose!
        s
        (InvalidInput
          (string.copy (& f.label))
          "linker scripts nest too deeply"))
      (return unit))
    (match f.body
      [(ScriptInput body)
        (for [i (iterator.range 0 body.items.len)]
          (match (array-ref body.items.slots i).command
            [(Input first count)
              (script-inputs! s request file first count as-needed (+ depth 1))]
            [(Group first count)
              (begin-group! s)
              (script-inputs! s request file first count as-needed (+ depth 1))
              (end-group! s request)]
            [(SearchDir _)
              (diagnose!
                s
                (InvalidInput
                  (string.copy (& f.label))
                  "SEARCH_DIR is not admitted; search roots come from the profile"))]
            [_ unit]))]
      [_ unit])))

(define (use-file!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [file : i64]
  [as-needed : bool]
  [depth : i64]) : unit
  (when
    (or (< file 0) (>= file request.files.len))
    (diagnose!
      s
      (InvalidInput (string.int->string file) "input index is out of range"))
    (return unit))
  (match (file-at request file).body
    [(ObjectInput view) (absorb! s request view (* file member-scale))]
    [(ArchiveInput _)
      (scan-archive! s request file)
      (when (> s.group-depth 0) (ints.push-ref! (&mut s.group) file))]
    [(DsoInput _) (load-dso! s request file as-needed)]
    [(ScriptInput _) (expand-script! s request file as-needed depth)]))

(define (version-row!
  [s : (&mut Selector)]
  [rows : (&mut keys.Map)]
  [needed : i64]
  [version : (& NeededVersion)]) : i64
  (let
    [key : i64 (bit-or (shl needed 32) version.index)]
    [row : i64 (keys.lookup-value-or (keys.get rows key) -1)]
    (when (>= row 0) (return row))
    (let
      [next : i64 (array-ref s.needed.slots needed).versions.len]
      (needed_versions.push-ref!
        (&mut (array-ref s.needed.slots needed).versions)
        (NeededVersion
          (string.copy (& version.name))
          version.hash
          version.index))
      (keys.insert-ref! rows key next)
      next)))

;: Diagnose the strong unbound reference in binding `row`: a missing version
;: when a retained provider defines its name, else a missing provider.
(define (missing!
  [s : (&mut Selector)]
  [request : (& r SelectRequest)]
  [row : i64]) : unit
  (let
    [name : String (string.copy (& (array-ref s.bindings.slots row).name))]
    [reference : String
      (string.copy (& (array-ref s.bindings.slots row).reference))]
    [requested : String
      (match (array-ref s.bindings.slots row).kind
        [(DefaultVersion) "a default version"]
        [(ExactVersion)
          (cat.str-cat "version " (& (array-ref s.bindings.slots row).version))]
        [(DefaultNamedVersion)
          (cat.str-cat
            "default version "
            (& (array-ref s.bindings.slots row).version))])]
    (for [k (iterator.range 0 s.retained.len)]
      (let
        [view : (& r DsoView) (view-of request (array-ref s.retained.slots k))]
        [i : i64
          (names.lookup-value-or
            (names.get-borrowed (& view.by-name) (& name))
            -1)]
        [available : String ""]
        (while (>= i 0)
          (let
            [d : (& r DsoDefinition) (& (array-ref view.definitions.slots i))]
            [text : String
              (if (< d.version 0)
                (string.copy (& name))
                (cat.str-cat
                  (& name)
                  (if d.hidden
                    "@"
                    "@@")
                  (array-ref view.versions.slots d.version).name))]
            (set!
              available
              (if (= (string.string-length (& available)) 0)
                text
                (cat.str-cat text ", " available)))
            (set! i d.next)))
        (when
          (> (string.string-length (& available)) 0)
          (let
            [provider : String
              (string.copy (& (array-ref s.needed.slots k).name))]
            (diagnose!
              s
              (MissingVersion provider reference requested available)))
          (return unit))))
    (diagnose! s (MissingProvider reference))))

(define (declared?
  [s : (& Selector)]
  [request : (& r SelectRequest)]
  [name : (& str)]) : bool
  (when (names.contains-borrowed? (& s.by-needed-name) name) (return true))
  (for [r (iterator.range 0 s.roots.len)]
    (when
      (>= (find-inventory request (& (array-ref s.roots.slots r)) name) 0)
      (return true)))
  false)

(define (finish! [s : (&mut Selector)] [request : (& r SelectRequest)]) : unit
  (let
    [rows : keys.Map (keys.new)]
    (for [i (iterator.range 0 s.bindings.len)]
      (let
        [needed : i64
          (match (array-ref s.bindings.slots i).target
            [(BoundDso needed _ _) needed]
            [(Unbound) -1]
            [_ -2])]
        [def : i64
          (match (array-ref s.bindings.slots i).target
            [(BoundDso _ def _) def]
            [_ -1])]
        (cond
          [(>= needed 0)
            (let
              [view : (& r DsoView)
                (view-of request (array-ref s.retained.slots needed))]
              [d : (& r DsoDefinition)
                (& (array-ref view.definitions.slots def))]
              [version : i64
                (if (< d.version 0)
                  -1
                  (version-row!
                    s
                    (&mut rows)
                    needed
                    (& (array-ref view.versions.slots d.version))))]
              (set!
                (array-ref s.bindings.slots i).target
                (BoundDso needed d.symbol version)))]
          [(and (= needed -1) (not (array-ref s.bindings.slots i).weak))
            (missing! s request i)]
          [else unit]))))
  (for [k (iterator.range 0 s.retained.len)]
    (let
      [view : (& r DsoView) (view-of request (array-ref s.retained.slots k))]
      [provider : String (string.copy (& (array-ref s.needed.slots k).name))]
      (for [j (iterator.range 0 view.needed.len)]
        (let
          [name : (& r str) (& (array-ref view.needed.slots j))]
          (if (declared? s request name)
            (trace!
              s
              (cat.str-cat
                "transitive "
                (& provider)
                " needs "
                name
                ": declared"))
            (diagnose!
              s
              (MissingTransitive (string.copy (& provider)) (string.copy name)))))))))

;: Select the DT_NEEDED providers of `request` and bind every reference.
(define (select [request : (& r SelectRequest)]) : DsoSelection
  (let
    [s : Selector
      (Selector
        (select_bindings.new)
        (names.new)
        (names.new)
        (names.new)
        (ints.new)
        (names.new)
        (keys.new)
        (ints.new)
        (needed_providers.new)
        (strings.new)
        (select_diagnostics.new)
        (strings.new)
        false
        false
        0
        (ints.new))]
    (for [i (iterator.range 0 request.output-defined.len)]
      (names.insert-ref!
        (&mut s.output)
        (string.copy (& (array-ref request.output-defined.slots i)))
        1))
    (for [i (iterator.range 0 request.events.len)]
      (match (array-ref request.events.slots i)
        [(UseFile file) (use-file! (&mut s) request file s.as-needed 0)]
        [(Lookup name)
          (let
            [file : i64 (lookup-file! (&mut s) request (& name))]
            (when (>= file 0) (use-file! (&mut s) request file s.as-needed 0)))]
        [(SearchRoot root)
          (strings.push-ref! (&mut s.roots) (string.copy (& root)))]
        [(BeginGroup) (begin-group! (&mut s))]
        [(EndGroup) (end-group! (&mut s) request)]
        [(AsNeeded on) (set! s.as-needed on)]
        [(Preference preference)
          (set!
            s.prefer-static
            (match preference
              [(native.PreferStatic) true]
              [(native.PreferDynamic) false]))]))
    (while (> s.group-depth 0)
      (end-group! (&mut s) request))
    (finish! (&mut s) request)
    (DsoSelection s.needed s.bindings s.absorbed s.trace s.diagnostics)))

(define (diagnostic-message [d : (& Diagnostic)]) : String
  (match d
    [(MissingProvider reference)
      (cat.str-cat "no selected input provides `" reference "`")]
    [(MissingVersion provider reference requested available)
      (cat.str-cat
        "`"
        reference
        "`: "
        provider
        " lacks "
        requested
        " (available: "
        available
        ")")]
    [(AmbiguousProvider name first second)
      (cat.str-cat
        "DT_NEEDED "
        name
        " is provided by both "
        first
        " and "
        second)]
    [(MissingTransitive provider name)
      (cat.str-cat
        provider
        " needs "
        name
        ", which no profile search root declares")]
    [(MissingInput input reason) (cat.str-cat input ": " reason)]
    [(InvalidInput input reason) (cat.str-cat input ": " reason)]))

;: A deterministic text projection: providers with their versions, bindings,
;: trace and diagnostics.
(define (render
  [selection : (& se DsoSelection)]
  [request : (& r SelectRequest)]) : String
  (let
    [out : String ""]
    (for [k (iterator.range 0 selection.needed.len)]
      (let
        [p : (& se NeededProvider) (& (array-ref selection.needed.slots k))]
        [f : (& r SelectFile) (file-at request p.file)]
        (set! out (cat.str-cat out "needed " (& p.name) " " (& f.label) "\n"))
        (for [j (iterator.range 0 p.versions.len)]
          (let
            [v : (& se NeededVersion) (& (array-ref p.versions.slots j))]
            (set!
              out
              (cat.str-cat
                out
                "  version "
                (& v.name)
                " hash "
                (string.int->string v.hash)
                " index "
                (string.int->string v.index)
                "\n"))))))
    (for [i (iterator.range 0 selection.bindings.len)]
      (let
        [b : (& se Binding) (& (array-ref selection.bindings.slots i))]
        [target : String
          (match b.target
            [(Unbound)
              (if b.weak
                "unbound weak"
                "unbound")]
            [(BoundOutput) "output"]
            [(BoundObject file)
              (let
                [f : (& r SelectFile) (file-at request file)]
                (cat.str-cat "object " (& f.label)))]
            [(BoundMember file member)
              (let
                [f : (& r SelectFile) (file-at request file)]
                (cat.str-cat
                  "member "
                  (& f.label)
                  "["
                  (string.int->string member)
                  "]"))]
            [(BoundDso needed symbol version)
              (let
                [p : (& se NeededProvider)
                  (& (array-ref selection.needed.slots needed))]
                (cat.str-cat
                  "dso "
                  (& p.name)
                  " symbol "
                  (string.int->string symbol)
                  " "
                  (if (< version 0)
                    "unversioned"
                    (string.copy (& (array-ref p.versions.slots version).name)))))])]
        (set!
          out
          (cat.str-cat out "binding " (& b.reference) " -> " target "\n"))))
    (for [i (iterator.range 0 selection.trace.len)]
      (set!
        out
        (cat.str-cat out "trace " (& (array-ref selection.trace.slots i)) "\n")))
    (for [i (iterator.range 0 selection.diagnostics.len)]
      (set!
        out
        (cat.str-cat
          out
          "error "
          (diagnostic-message (& (array-ref selection.diagnostics.slots i)))
          "\n")))
    out))

(define (new-request) : SelectRequest
  (SelectRequest
    (select_files.new)
    (inventory_files.new)
    (select_events.new)
    (strings.new)))

;: Append an input and return its file index.
(define (add-file!
  [request : (&mut SelectRequest)]
  [label : String]
  [body : InputBody]) : i64
  (select_files.push-ref! (&mut request.files) (SelectFile label body))
  (- request.files.len 1))

(define (add-event! [request : (&mut SelectRequest)] [event : SelectEvent]) : unit
  (select_events.push-ref! (&mut request.events) event))

;: Declare a profile file under search root `root`.
(define (declare!
  [request : (&mut SelectRequest)]
  [root : String]
  [name : String]
  [path : String]
  [file : i64]) : unit
  (inventory_files.push-ref!
    (&mut request.inventory)
    (InventoryFile root name path file)))

(define (define-output! [request : (&mut SelectRequest)] [name : String]) : unit
  (strings.push-ref! (&mut request.output-defined) name))

(define (new-object) : ObjectView
  (ObjectView (object_symbols.new)))

(define (add-symbol! [view : (&mut ObjectView)] [symbol : ObjectSymbol]) : unit
  (object_symbols.push-ref! (&mut view.symbols) symbol))

(define (new-members) : object_views.Vec
  (object_views.new))

(define (add-member! [members : (&mut object_views.Vec)] [member : ObjectView]) : unit
  (object_views.push-ref! members member))

;: The binding row of `reference` as written, or -1.
(define (binding-row [selection : (& DsoSelection)] [reference : (& str)]) : i64
  (for [i (iterator.range 0 selection.bindings.len)]
    (when
      (string.eq (& (array-ref selection.bindings.slots i).reference) reference)
      (return i)))
  -1)