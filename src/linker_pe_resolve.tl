;; Archive physical identities are independent of their spelling. Index exactly
;; once, then extract members only as selected sections demand a definition.
(import compiler_runtime_bindings as runtime)
(import linker_archive_core as ar)
(import linker_ar_dialect_reader as index)
(import linker_coff_library_reader as mslib)
(import linker_coff_object_reader as cor)
(import linker_pe_input as input)
(import linker_coff_resolve_core as rc)
(import linker_pe_imports as imp)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_explain as explain)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.iterator)
(import stdlib.vector)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import (hashmap.hashmap String SymbolHint) as hints)
(import (vector.vector Member core) as members)
(import (vector.vector Library core) as files)
(import (vector.vector Object core) as objects)

(defstruct Object
  (origin input.ObjectOrigin)
  (first-section i64)
  (raw (__tl_dyn-array u8))
  (coff cor.CoffObject))

(defstruct Inspection
  (enabled bool)
  (objects objects.Vec))

(define (inspection [enabled : bool]) : Inspection
  (Inspection
    enabled
    (if enabled
      (objects.new)
      (objects.Vec (__tl_make-array Object 0) 0))))

(define (admit!
  [g : (&mut graph.Graph)]
  [policy : (&mut rc.Policy)]
  [inspect : (&mut Inspection)]
  [origin : input.ObjectOrigin]
  [raw : (__tl_dyn-array u8)]) : graph.Status
  (match (cor.read (& raw) (& (cor.default-limits)))
    [(Object o) (admit-object! g policy inspect origin raw o)]
    [(ShortImport) (Err "a short import object is not a linkable COFF object")]
    [(Failed e) (Err (cor.describe (& e)))]))

(define (admit-object!
  [g : (&mut graph.Graph)]
  [policy : (&mut rc.Policy)]
  [inspect : (&mut Inspection)]
  [origin : input.ObjectOrigin]
  [raw : (__tl_dyn-array u8)]
  [o : cor.CoffObject]) : graph.Status
  (let
    [first g.sections.len]
    (explain.open-input!
      (&mut g.explain)
      (if (< origin.member.ordinal 0)
        -1
        (cast origin.member.archive.input : i64))
      origin.member.ordinal
      ""
      first)
    (try (input.object! g policy (& raw) (& o) (& origin) inspect.enabled))
    (explain.close-input! (&mut g.explain) g.sections.len)
    (when
      inspect.enabled
      (objects.push-ref! (&mut inspect.objects) (Object origin first raw o)))
    (Ok)))

(defstruct Member
  (file i64)
  (id ar.ArchiveMemberId)
  (offset i64)
  (size i64)
  (loaded bool))

(defstruct Library
  (path String)
  (bytes String))

;; PE selects from the first linker member (physical ordinal zero).
;; Entry and byte offsets fit in u32 under the archive reader's limits.
(defstruct SymbolHint
  (member i64)
  (entry u32)
  (offset u32))

(defstruct Libraries
  (files files.Vec)
  (members members.Vec)
  (index hints.Map)
  (policy rc.Policy)
  (bytes i64))

(define (new) : Libraries
  (Libraries (files.new) (members.new) (hints.with-capacity 256) (rc.new) 0))

(define (index! [libs : (&mut Libraries)] [path : (& str)] [raw : (& raw str)]) : graph.Status
  (let
    [file libs.files.len]
    [identity (ar.ArchiveIdentity (cast file : u64) (cast 0 : u64))]
    (match (mslib.read path raw identity)
      [(Failed why) (Err why)]
      [(Library library)
        (let
          [count (array-length library.directory.members)]
          [base libs.members.len]
          (for [i (iterator.range 0 count)]
            (let
              [member (& (array-ref library.directory.members i))]
              (members.push-ref!
                (&mut libs.members)
                (Member
                  file
                  (ar.clone-archive-member-id (& member.id))
                  member.payload-offset
                  member.payload-size
                  false))))
          (for [i (iterator.range 0 (array-length library.hints))]
            (let
              [hint (& (array-ref library.hints i))]
              [name : String
                (string.substring raw hint.name-offset hint.name-size)]
              (unless
                (hints.contains-borrowed? (& libs.index) (& name))
                (hints.insert-ref!
                  (&mut libs.index)
                  name
                  (SymbolHint
                    (+ base hint.target.ordinal)
                    (cast i : u32)
                    (cast hint.name-offset : u32))))))
          (Ok))])))

;; Index one archive's bytes under `path`.
(define (add-archive! [libs : (&mut Libraries)] [path : (& str)] [raw : String]) : graph.Status
  (rc.link-library! (&mut libs.policy) path)
  (let
    [size (string.string-length (& raw))]
    (when
      (> size (- input.max-bytes libs.bytes))
      (return
        (Err (index.diagnostic path -1 -1 0 "COFF archives exceed input limit"))))
    (try (index! libs path (& raw)))
    (+= libs.bytes size)
    (files.push-ref! (&mut libs.files) (Library (string.copy path) raw))
    (Ok)))

(define (open! [libs : (&mut Libraries)] [path : (& str)]) : graph.Status
  (match (io.try-read-file path)
    [(ErrIoBytes error) (Err (io.error-message error))]
    [(OkIoBytes contents) (add-archive! libs path (buf.to-string contents))]))

(define (missing-definition [path : (& str)] [hint : SymbolHint]) : graph.Status
  (Err
    (index.diagnostic
      path
      0
      (cast hint.entry : i64)
      (cast hint.offset : i64)
      "COFF archive index names missing definition")))

;; GNU dlltool import members (#11108) name their DLL indirectly: the head
;; symbol's member references the DLL-name symbol that the library's tail
;; defines. Both must come from the importing member's archive; neither is
;; admitted as an object. The folded DLL key, or "" when the chain breaks.
(define (gnu-classify
  [libs : (& lib Libraries)]
  [file : i64]
  [symbol : (& str)]) : mslib.CoffMember
  (let
    [hint
      (hints.lookup-value-or
        (hints.get-borrowed (& libs.index) symbol)
        (SymbolHint -1 0 0))]
    (if (or
      (< hint.member 0)
      (!= (array-ref libs.members.slots hint.member).file file))
      (Rejected "" 0)
      (let
        [m : (& lib Member) (& (array-ref libs.members.slots hint.member))]
        [raw
          (buf.to-array
            (buf.from-bytes-range
              (buf.str-as-bytes (& (array-ref libs.files.slots file).bytes))
              m.offset
              m.size))]
        (mslib.classify (& raw) (ar.clone-archive-member-id (& m.id)))))))

(define (gnu-dll [libs : (& lib Libraries)] [file : i64] [head : (& str)]) : String
  (match (gnu-classify libs file head)
    [(GnuHead label name)
      (if (string.eq (& label) head)
        (match (gnu-classify libs file (& name))
          [(GnuTail label dll key)
            (if (string.eq (& label) (& name))
              key
              "")]
          [_ ""])
        "")]
    [_ ""]))

(define (extract!
  [g : (&mut graph.Graph)]
  [libs : (&mut lib Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]
  [hint : SymbolHint]) : graph.Status
  (let
    [id hint.member]
    [m : (& lib Member) (& (array-ref libs.members.slots id))]
    [file (& (array-ref libs.files.slots m.file))]
    [path (& file.path)]
    [_ (when m.loaded (return (missing-definition path hint)))]
    [raw
      (buf.to-array
        (buf.from-bytes-range (buf.str-as-bytes (& file.bytes)) m.offset m.size))]
    (match (mslib.classify (& raw) (ar.clone-archive-member-id (& m.id)))
      [(ShortImport r) (try (imp.add! g s (& r.dll-key) (& r.plan)))]
      [(GnuImport member)
        (let
          [key (gnu-dll libs m.file (& member.head))]
          (when
            (= (string.string-length (& key)) 0)
            (return
              (Err
                (index.diagnostic
                  path
                  m.id.ordinal
                  -1
                  m.offset
                  "GNU import member's head or DLL-name tail is missing from its archive"))))
          (try (imp.add! g s (& key) (& member.plan))))]
      [(GnuHead label _)
        (return
          (Err
            (index.diagnostic
              path
              m.id.ordinal
              -1
              m.offset
              (mslib.long-import-reason "GNU import head member" (& label)))))]
      [(GnuTail label _ _)
        (return
          (Err
            (index.diagnostic
              path
              m.id.ordinal
              -1
              m.offset
              (mslib.long-import-reason "GNU import tail member" (& label)))))]
      [(Rejected reason at)
        (return
          (Err (index.diagnostic path m.id.ordinal -1 (+ m.offset at) reason)))]
      [(Object o)
        (match (admit-object!
          g
          (&mut libs.policy)
          inspect
          (input.ObjectOrigin (ar.clone-archive-member-id (& m.id)) m.offset)
          raw
          o)
          [(Ok) unit]
          [(Err reason)
            (return
              (Err (index.diagnostic path m.id.ordinal -1 m.offset reason)))])]
      [(ImportDescriptor dll)
        (return
          (Err
            (index.diagnostic
              path
              m.id.ordinal
              -1
              m.offset
              (mslib.long-import-reason "import descriptor member" (& dll)))))]
      [(NullImportDescriptor)
        (return
          (Err
            (index.diagnostic
              path
              m.id.ordinal
              -1
              m.offset
              (mslib.long-import-reason "null import descriptor member" ""))))]
      [(NullThunk stem)
        (return
          (Err
            (index.diagnostic
              path
              m.id.ordinal
              -1
              m.offset
              (mslib.long-import-reason "null thunk member" (& stem)))))])
    (set! (array-ref libs.members.slots id).loaded true)
    (Ok)))

(define (select-symbol!
  [g : (&mut graph.Graph)]
  [s : (&mut imp.State)]
  [replaceable : (&mut names.Map)]
  [id : i64]
  [source : i64]) : graph.Status
  (let
    [dest (array-ref g.symbols.slots id).section]
    [row (array-ref g.symbols.slots id).info]
    (when
      (and
        (or
          (array-ref g.symbols.slots id).common
          (array-ref g.symbols.slots id).weak)
        (not
          (names.contains-borrowed?
            replaceable
            (& (array-ref g.symbols.slots id).name))))
      (names.insert-ref!
        replaceable
        (string.copy (& (array-ref g.symbols.slots id).name))
        id))
    (when (> row 0) (set! (array-ref s.rows.slots (- row 1)).needs-thunk true))
    (if (>= dest 0)
      (coff-status
        (gc.follow! (&mut g.gc) source (graph.node g dest) (gc.Relocation)))
      (Ok))))

;; Marking fails only when an edge reaches a discarded COMDAT loser or
;; CodeView metadata, neither of which may enter the image.
(define (coff-status [status : gc.Status]) : graph.Status
  (match status
    [(Ok) (Ok)]
    [(Err _) (Err "reference to discarded COFF section")]))

;; Define `name`, which a live reference from GC node `node` (or -1) needs:
;; extract the archive member that defines it unless a weak external hid the
;; name from archive search first, else bind its weak or /ALTERNATENAME
;; alias, else provide a builtin. Every new definition that displaces a
;; selected one is selected in its place.
(define (define!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]
  [node : i64]
  [name : (& str)]
  [depth : i64]) : graph.Status
  (when
    (> depth rc.max-alias-depth)
    (return
      (Err
        (cat.str-cat
          "weak alias chain for "
          (explain.quoted name)
          " is cyclic or deeper than "
          (string.int->string rc.max-alias-depth)))))
  (let
    [hint
      (if (rc.searchable? (& libs.policy) name)
        (hints.lookup-value-or
          (hints.get-borrowed (& libs.index) name)
          (SymbolHint -1 0 0))
        (SymbolHint -1 0 0))]
    [alias (rc.alias-of (& libs.policy) name)]
    [first g.symbols.len]
    ;; A loaded member that the index names only for a weak external.
    [_
      (when
        (and
          (>= hint.member 0)
          (>= alias 0)
          (array-ref libs.members.slots hint.member).loaded)
        (set! hint.member -1))]
    (cond
      [(>= hint.member 0)
        (let
          [file (array-ref libs.members.slots hint.member).file]
          [ordinal (array-ref libs.members.slots hint.member).id.ordinal]
          (try (extract! g libs s inspect hint))
          (explain.note!
            (&mut g.explain)
            explain.member-loaded
            name
            file
            ordinal))]
      [(>= alias 0) (try (bind-alias! g libs s inspect node name alias depth))]
      [(string.eq name "_tls_index")
        (let
          [sec g.sections.len]
          (imp.section! g ".data" input.data 4 4 (gc.Tls))
          (try (imp.symbol! g (string.copy name) sec 0 true)))]
      [else
        (let
          [section
            (if (< node 0)
              -1
              (gc.subject (& g.gc) node))]
          (match (imp.builtin! g s name)
            [(Ok)
              (explain.note!
                (&mut g.explain)
                explain.symbol-builtin
                name
                section
                -1)]
            [(Err why)
              (explain.note!
                (&mut g.explain)
                explain.symbol-unresolved
                name
                section
                -1)
              (return (Err why))]))])
    ;; Only the new symbols can have displaced a visited winner.
    (unless
      (names.is-empty? (& libs.policy.replaceable))
      (for [i (iterator.range first g.symbols.len)]
        (when
          (and
            (array-ref g.symbols.slots i).global
            (names.contains-borrowed?
              (& libs.policy.replaceable)
              (& (array-ref g.symbols.slots i).name))
            (= i (graph.winner g i)))
          (try (select-symbol! g s (&mut libs.policy.replaceable) i node)))))
    (try (rebind! g libs s node))
    (try (graph.flush-roots! g))
    (try (include! g libs s inspect))
    ;; The archive index lists a weak external as a definition; a member
    ;; extracted for it may bring only that alias.
    (when
      (and
        (>= hint.member 0)
        (< (graph.global g name) 0)
        (>= (rc.alias-of (& libs.policy) name) 0))
      (try
        (bind-alias!
          g
          libs
          s
          inspect
          node
          name
          (rc.alias-of (& libs.policy) name)
          depth)))
    (when
      (< (graph.global g name) 0)
      (when
        (>= hint.member 0)
        (let
          [file (array-ref libs.members.slots hint.member).file]
          (return
            (missing-definition (& (array-ref libs.files.slots file).path) hint))))
      (return (Err "archive member does not define requested symbol")))
    (Ok)))

;; The current definition of alias `alias`'s target, or a negative id.
(define (alias-target [g : (& graph.Graph)] [p : (& rc.Policy)] [alias : i64]) : i64
  (let
    [tag (array-ref p.aliases.slots alias).symbol]
    (if (< tag 0)
      (graph.global g (& (array-ref p.aliases.slots alias).target))
      (graph.winner g tag))))

;; Bind undefined `name` to its alias's definition, defining that first. The
;; binding is a weak definition at the target's address, so a definition a
;; later member brings still replaces it, and `rebind!` moves it with its
;; target.
(define (bind-alias!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]
  [node : i64]
  [name : (& str)]
  [alias : i64]
  [depth : i64]) : graph.Status
  (let
    [tag (array-ref libs.policy.aliases.slots alias).symbol]
    [target
      (if (< tag 0)
        (string.copy (& (array-ref libs.policy.aliases.slots alias).target))
        (string.copy (& (array-ref g.symbols.slots tag).name)))]
    [id (alias-target g (& libs.policy) alias)]
    (when
      (< id 0)
      (try (define! g libs s inspect node (& target) (+ depth 1)))
      (set! id (alias-target g (& libs.policy) alias)))
    (rc.bound! (&mut libs.policy) g.symbols.len alias)
    (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        (array-ref g.symbols.slots id).section
        (array-ref g.symbols.slots id).value
        true
        true
        (array-ref g.symbols.slots id).tls
        false
        (array-ref g.symbols.slots id).info
        (array-ref g.symbols.slots id).other
        (array-ref g.symbols.slots id).size))))

;; Move every alias binding to its target's current definition, which a
;; loaded member may have replaced (a strong definition of a weak target, or
;; a larger LARGEST leader). Bindings are recorded after their targets', so
;; each pass settles one more link of a chain; a selected binding is
;; selected again where it moved.
(define (rebind!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [node : i64]) : graph.Status
  (let
    [count (/ libs.policy.bound.len 2)]
    [changed true]
    [passes : i64 0]
    (while changed
      (set! changed false)
      (+= passes 1)
      (when
        (> passes (+ count 1))
        (return (Err "weak alias bindings do not settle")))
      (for [i (iterator.range 0 count)]
        (let
          [b (array-ref libs.policy.bound.slots (* i 2))]
          [id
            (alias-target
              g
              (& libs.policy)
              (array-ref libs.policy.bound.slots (+ (* i 2) 1)))]
          (when
            (and
              (>= id 0)
              (!= id b)
              (or
                (!=
                  (array-ref g.symbols.slots id).section
                  (array-ref g.symbols.slots b).section)
                (!=
                  (array-ref g.symbols.slots id).value
                  (array-ref g.symbols.slots b).value)))
            (set! changed true)
            (set!
              (array-ref g.symbols.slots b).section
              (array-ref g.symbols.slots id).section)
            (set!
              (array-ref g.symbols.slots b).value
              (array-ref g.symbols.slots id).value)
            (set!
              (array-ref g.symbols.slots b).tls
              (array-ref g.symbols.slots id).tls)
            (set!
              (array-ref g.symbols.slots b).info
              (array-ref g.symbols.slots id).info)
            (set!
              (array-ref g.symbols.slots b).size
              (array-ref g.symbols.slots id).size)
            (set! (deref g).winners-current false)
            (when
              (and
                (= (graph.winner g b) b)
                (names.contains-borrowed?
                  (& libs.policy.replaceable)
                  (& (array-ref g.symbols.slots b).name)))
              (try (select-symbol! g s (&mut libs.policy.replaceable) b node)))))))
    (Ok)))

;; Root `name` for `reason`, defining it first, like the entry point.
(define (root!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]
  [name : (& str)]
  [reason : gc.Root]) : graph.Status
  (when (< (graph.global g name) 0) (try (define! g libs s inspect -1 name 0)))
  (let
    [id (graph.global g name)]
    (when
      (>= (array-ref g.symbols.slots id).section 0)
      (graph.root! g (array-ref g.symbols.slots id).section reason))
    (try (select-symbol! g s (&mut libs.policy.replaceable) id -1))
    (graph.flush-roots! g)))

;; Root every /INCLUDE symbol admitted so far. Members loaded for one may add
;; more.
(define (include!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]) : graph.Status
  (let
    [name (rc.next-include! (&mut libs.policy))]
    (while (> (string.string-length (& name)) 0)
      (try (root! g libs s inspect (& name) (gc.Forced)))
      (set! name (rc.next-include! (&mut libs.policy))))
    (Ok)))

;; Marking drives archive extraction: an unresolved relocation loads its
;; member, whose sections enter as typed roots before the walk continues.
;; The caller may add roots and `mark!` again before finishing the walk.
(define (select!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]) : graph.Status
  ;; Ledger files follow `libs.files`, so a member names its archive.
  (for [i (iterator.range 0 libs.files.len)]
    (explain.file! (&mut g.explain) (& (array-ref libs.files.slots i).path)))
  (try (graph.flush-roots! g))
  (let
    [start (graph.global g (& runtime.windows-process-entry))]
    (when
      (or (< start 0) (< (array-ref g.symbols.slots start).section 0))
      (return (Err "missing _tl_start")))
    (graph.root! g (array-ref g.symbols.slots start).section (gc.Entry))
    (try (select-symbol! g s (&mut libs.policy.replaceable) start -1))
    (try (graph.flush-roots! g)))
  (try (include! g libs s inspect))
  (mark! g libs s inspect))

;; Walk every pending root.
(define (mark!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]) : graph.Status
  (let
    [node (gc.next! (&mut g.gc))]
    (while (>= node 0)
      (try (coff-status (gc.expand! (&mut g.gc) node)))
      (let
        [e (array-ref g.sections.slots (gc.subject (& g.gc) node)).first-edge]
        (while (>= e 0)
          (let
            [ref (array-ref g.edges.slots e).symbol]
            [id (graph.winner g ref)]
            (when
              (< id 0)
              (let
                [name (string.copy (& (array-ref g.symbols.slots ref).name))]
                (try (define! g libs s inspect node (& name) 0))
                (set! id (graph.winner g ref))))
            (try (select-symbol! g s (&mut libs.policy.replaceable) id node))
            (set! e (array-ref g.edges.slots e).next))))
      (set! node (gc.next! (&mut g.gc))))
    (Ok)))