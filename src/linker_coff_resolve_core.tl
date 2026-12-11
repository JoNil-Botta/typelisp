;; Link-wide AMD64 COFF symbol policy (#7102) over the shared static graph:
;; COMDAT leaders, weak-external and /ALTERNATENAME aliases, /INCLUDE roots,
;; /FAILIFMISMATCH pairs, /DEFAULTLIB suppression and /EXPORT collection.
;; The checked readers
;; (linker_coff_object_reader, linker_coff_directive_reader) decide only
;; well-formedness; linker_pe_input admits each object through this policy and
;; linker_pe_resolve applies its aliases, roots and library checks while
;; marking.
;;
;; lld-link 23 is the reference, except where noted:
;; - COMDAT: the first candidate in admission order leads its key. A later
;;   candidate of another selection is a duplicate, except that ANY and
;;   LARGEST mix as LARGEST. NODUPLICATES is always a duplicate, SAME_SIZE
;;   requires equal sizes, and EXACT_MATCH equal bytes and, stricter than
;;   lld-link, equal relocations. A strictly larger LARGEST candidate
;;   replaces the leader the way a strong definition replaces a weak one:
;;   the old leader's global definitions become weak, the new leader's
;;   override them, and every alias and selected name follows. An old
;;   leader marking has not reached is discarded with its associative
;;   chain. One it already reached keeps its bytes, and its own associative
;;   sections (.pdata, .xdata, .debug$S) keep describing it: their
;;   relocations to its globals are bound to local copies first.
;;   NEWEST (7) has no reproducible contract and fails closed.
;; - A weak external never extracts an archive member, whatever its search
;;   mode, and neither does any later reference to a name whose first
;;   reference was weak. A definition admitted for another reason wins;
;;   otherwise the name binds to its tag. Two different tags for one name are
;;   a duplicate.
;; - /ALTERNATENAME:from=to applies only to a name with no weak alias, after
;;   the archives cannot define it; conflicting pairs fail.
;; - /EXPORT records are kept with their object or member provenance, in
;;   admission order; linker_pe_static normalizes them through
;;   linker_pe_export_policy once marking settles and roots their targets.
;; - /DEFAULTLIB must name a library on the link unless a /NODEFAULTLIB
;;   admitted before it suppresses it, as in lld-link; the internal linker
;;   searches no path.
;; - Admission order is load order, and members load as GC marking reaches
;;   their references, not in lld-link's file order. The ANY winner and a
;;   LARGEST tie can therefore name another input than lld-link's, and a
;;   member only dead code references is never loaded or checked.
;; Diagnostics quote input text through explain.quoted.
(import linker_static_graph as graph)
(import linker_explain as explain)
(import linker_gc_core as gc)
(import stdlib.byte_buf_core as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.hashmap)
(import stdlib.str_cat_runtime as cat)
(import (hashmap.hashmap String i64) as names)
(import (vector.vector Leader core) as leaders)
(import (vector.vector Alias core) as aliases)
(import (vector.vector Named core) as named)
(import (vector.vector i64 core) as ints)
(import (vector.vector String core) as strings)
(import linker_coff_directive_reader as dr)
(import (vector.vector dr.CoffDirectiveRecord core) as records)

;; IMAGE_COMDAT_SELECT_* values.
(define no-duplicates : i64
  1)
(define any : i64
  2)
(define same-size : i64
  3)
(define exact-match : i64
  4)
(define associative : i64
  5)
(define largest : i64
  6)
(define newest : i64
  7)

;; A weak alias chain longer than this is a cycle or adversarial input.
(define max-alias-depth : i64
  64)

(define (selection-name [kind : i64]) : String
  (cond
    [(= kind no-duplicates) "NODUPLICATES"]
    [(= kind any) "ANY"]
    [(= kind same-size) "SAME_SIZE"]
    [(= kind exact-match) "EXACT_MATCH"]
    [(= kind associative) "ASSOCIATIVE"]
    [(= kind largest) "LARGEST"]
    [(= kind newest) "NEWEST"]
    [else (string.int->string kind)]))

;; A selection whose section is chosen by its key symbol.
(define (keyed? [kind : i64]) : bool
  (and (>= kind no-duplicates) (<= kind largest) (!= kind associative)))

;; `relocations` is the canonical relocation text of an EXACT_MATCH leader.
(defstruct Leader
  (section i64)
  (selection i64)
  (relocations String))

;; A name bound through another symbol: a weak external's tag (`symbol`, a
;; graph symbol) or an /ALTERNATENAME `target` (`symbol` -1). `origin` is a
;; graph section of the input that declared it.
(defstruct Alias
  (symbol i64)
  (target String)
  (origin i64))

;; A directive value and a graph section of the input that wrote it.
(defstruct Named
  (name String)
  (value String)
  (origin i64))

(defstruct Policy
  (comdats names.Map)
  (leaders leaders.Vec)
  ;; Pairs: a COMDAT root section and one associative section in its chain.
  (children ints.Vec)
  (weak names.Map)
  (alternates names.Map)
  (aliases aliases.Vec)
  ;; Names whose first reference was a weak external.
  (unsearched names.Map)
  (mismatch names.Map)
  (settings named.Vec)
  ;; Stems of the libraries on the link, and of suppressed default ones.
  (linked strings.Vec)
  (suppressed strings.Vec)
  (suppress-all bool)
  (includes named.Vec)
  (included i64)
  ;; Selected names whose winner a later input may still replace.
  (replaceable names.Map)
  ;; Pairs: a graph symbol binding an alias, and its `aliases` index.
  (bound ints.Vec)
  ;; /EXPORT records not yet taken by the export fixpoint.
  (exports records.Vec))

(define (new) : Policy
  (Policy
    (names.with-capacity 128)
    (leaders.new)
    (ints.new)
    (names.with-capacity 8)
    (names.with-capacity 8)
    (aliases.new)
    (names.with-capacity 8)
    (names.with-capacity 8)
    (named.new)
    (strings.new)
    (strings.new)
    false
    (named.new)
    0
    (names.with-capacity 8)
    (ints.new)
    (records.new)))

(define (index [map : (& names.Map)] [name : (& str)]) : i64
  (names.lookup-value-or (names.get-borrowed map name) -1))

(defenum Choice
  (Lead)
  (Lose i64)
  ;; The candidate replaced this leader section.
  (Replace i64)
  ;; A duplicate of this leader section, and why.
  (Conflict i64 String))

(define (same-bytes? [g : (& graph.Graph)] [a : i64] [b : i64]) : bool
  (let
    [n (array-length (array-ref g.sections.slots a).bytes)]
    (unless
      (= n (array-length (array-ref g.sections.slots b).bytes))
      (return false))
    (for [i (iterator.range 0 n)]
      (unless
        (=
          (array-ref (array-ref g.sections.slots a).bytes i)
          (array-ref (array-ref g.sections.slots b).bytes i))
        (return false)))
    true))

;; Select between COMDAT `section` under `key` and any earlier candidate.
;; `relocations` is its canonical relocation text when it is EXACT_MATCH.
(define (choose!
  [p : (&mut Policy)]
  [g : (& graph.Graph)]
  [key : (& str)]
  [section : i64]
  [selection : i64]
  [relocations : String]) : Choice
  (let
    [at (index (& p.comdats) key)]
    (when
      (< at 0)
      (names.insert-ref! (&mut p.comdats) (string.copy key) p.leaders.len)
      (leaders.push-ref!
        (&mut p.leaders)
        (Leader section selection relocations))
      (return (Lead)))
    (let
      [prior (array-ref p.leaders.slots at).section]
      [kind (array-ref p.leaders.slots at).selection]
      [old (array-ref g.sections.slots prior).size]
      [size (array-ref g.sections.slots section).size]
      [mixed
        (and
          (!= kind selection)
          (or (= kind any) (= kind largest))
          (or (= selection any) (= selection largest)))]
      (cond
        [(and (!= kind selection) (not mixed))
          (Conflict
            prior
            (cat.str-cat
              "COMDAT selections differ: "
              (selection-name kind)
              " and "
              (selection-name selection)))]
        [(= selection no-duplicates)
          (Conflict prior "NODUPLICATES COMDAT defined twice")]
        [mixed
          (set! (array-ref p.leaders.slots at).selection largest)
          (if (> size old)
            (begin
              (set! (array-ref p.leaders.slots at).section section)
              (Replace prior))
            (Lose prior))]
        [(= selection largest)
          (if (> size old)
            (begin
              (set! (array-ref p.leaders.slots at).section section)
              (Replace prior))
            (Lose prior))]
        [(and (= selection same-size) (!= size old))
          (Conflict prior "SAME_SIZE COMDAT sizes differ")]
        [(and
            (= selection exact-match)
            (not
              (and
                (= size old)
                (same-bytes? g prior section)
                (string.eq
                  (& relocations)
                  (& (array-ref p.leaders.slots at).relocations)))))
          (Conflict prior "EXACT_MATCH COMDAT contents differ")]
        [else (Lose prior)]))))

;; Associative `child` follows COMDAT `root`, through any chain.
(define (associate! [p : (&mut Policy)] [root : i64] [child : i64]) : unit
  (ints.push-ref! (&mut p.children) root)
  (ints.push-ref! (&mut p.children) child))

(define (discard-section! [g : (&mut graph.Graph)] [section : i64]) : unit
  (set! (array-ref g.sections.slots section).class -1)
  (graph.discard! g section (gc.ComdatLoser)))

;; Leader `prior` lost its key to a larger candidate. Its global definitions
;; become weak so the new leader's override them. A section marking already
;; reached keeps its bytes, and its names are selected again once overridden;
;; its associative chain keeps describing it through local copies of the
;; globals it relocates against. An unreached one is discarded with its chain.
(define (displace! [p : (&mut Policy)] [g : (&mut graph.Graph)] [prior : i64]) : graph.Status
  (let
    [reached (graph.live? g prior)]
    (when reached (try (keep-chain! p g prior)))
    (for [i (iterator.range 0 g.symbols.len)]
      (when
        (and
          (= (array-ref g.symbols.slots i).section prior)
          (array-ref g.symbols.slots i).global
          (= (graph.winner g i) i))
        (set! (array-ref g.symbols.slots i).weak true)
        (when
          reached
          (names.insert-ref!
            (&mut p.replaceable)
            (string.copy (& (array-ref g.symbols.slots i).name))
            i))))
    (unless
      reached
      (discard-section! g prior)
      (for [i (iterator.range 0 (/ p.children.len 2))]
        (when
          (= (array-ref p.children.slots (* i 2)) prior)
          (discard-section! g (array-ref p.children.slots (+ (* i 2) 1))))))
    (Ok)))

;; Bind every relocation of `prior`'s associative chain that reaches one of
;; its global definitions to a local copy, so the rows stay on `prior` once
;; the globals move to the new leader.
(define (keep-chain! [p : (& Policy)] [g : (&mut graph.Graph)] [prior : i64]) : graph.Status
  (for [i (iterator.range 0 (/ p.children.len 2))]
    (when
      (= (array-ref p.children.slots (* i 2)) prior)
      (let
        [e
          (array-ref
            g.sections.slots
            (array-ref p.children.slots (+ (* i 2) 1))).first-edge]
        (while (>= e 0)
          (let
            [target (graph.winner g (array-ref g.edges.slots e).symbol)]
            (when
              (and
                (>= target 0)
                (= (array-ref g.symbols.slots target).section prior)
                (array-ref g.symbols.slots target).global)
              (set! (array-ref g.edges.slots e).symbol g.symbols.len)
              (try
                (graph.add-symbol!
                  g
                  (graph.LinkSymbol
                    (string.copy (& (array-ref g.symbols.slots target).name))
                    prior
                    (array-ref g.symbols.slots target).value
                    false
                    false
                    (array-ref g.symbols.slots target).tls
                    false
                    (array-ref g.symbols.slots target).info
                    (array-ref g.symbols.slots target).other
                    (array-ref g.symbols.slots target).size)))))
          (set! e (array-ref g.edges.slots e).next)))))
  (Ok))

;; Graph symbol `symbol` binds the name of alias `alias`.
(define (bound! [p : (&mut Policy)] [symbol : i64] [alias : i64]) : unit
  (ints.push-ref! (&mut p.bound) symbol)
  (ints.push-ref! (&mut p.bound) alias))

;; Call before admitting a weak external named `name`: a name first seen
;; through a weak external never extracts an archive member.
(define (weak-reference!
  [p : (&mut Policy)]
  [g : (& graph.Graph)]
  [name : (& str)]) : unit
  (when
    (= (graph.global g name) graph.absent)
    (names.insert-ref! (&mut p.unsearched) (string.copy name) 0)))

(define (searchable? [p : (& Policy)] [name : (& str)]) : bool
  (not (names.contains-borrowed? (& p.unsearched) name)))

(define (duplicate-alias
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [first : i64]
  [again : i64]
  [what : (& str)]) : graph.Status
  (explain.note! (&mut g.explain) explain.symbol-duplicate name first again)
  (Err
    (graph.fail!
      g
      (graph.DuplicateSymbol)
      (cat.str-cat
        "duplicate symbol: "
        (explain.quoted name)
        " ("
        (string.copy what)
        ")"
        (explain.duplicate-note (& g.explain) first again)))))

;; Weak external `name` binds to graph symbol `tag` unless defined. Two
;; aliases are the same only when they name one global or one symbol.
(define (weak-alias!
  [p : (&mut Policy)]
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [tag : i64]
  [origin : i64]) : graph.Status
  (let
    [at (index (& p.weak) name)]
    (when
      (< at 0)
      (names.insert-ref! (&mut p.weak) (string.copy name) p.aliases.len)
      (aliases.push-ref! (&mut p.aliases) (Alias tag "" origin))
      (return (Ok)))
    (let
      [prior (array-ref p.aliases.slots at).symbol]
      [same
        (or
          (= prior tag)
          (and
            (array-ref g.symbols.slots prior).global
            (array-ref g.symbols.slots tag).global
            (string.eq
              (& (array-ref g.symbols.slots prior).name)
              (& (array-ref g.symbols.slots tag).name))))]
      (if same
        (Ok)
        (duplicate-alias
          g
          name
          (array-ref p.aliases.slots at).origin
          origin
          "weak externals name different aliases")))))

(define (alternate!
  [p : (&mut Policy)]
  [g : (&mut graph.Graph)]
  [from : (& str)]
  [to : (& str)]
  [origin : i64]) : graph.Status
  (let
    [at (index (& p.alternates) from)]
    (when
      (< at 0)
      (names.insert-ref! (&mut p.alternates) (string.copy from) p.aliases.len)
      (aliases.push-ref! (&mut p.aliases) (Alias -1 (string.copy to) origin))
      (return (Ok)))
    (if (string.eq (& (array-ref p.aliases.slots at).target) to)
      (Ok)
      (duplicate-alias
        g
        from
        (array-ref p.aliases.slots at).origin
        origin
        (cat.str-cat
          "/ALTERNATENAME conflicts: "
          (explain.quoted from)
          "="
          (explain.quoted (& (array-ref p.aliases.slots at).target))
          " and "
          (explain.quoted from)
          "="
          (explain.quoted to))))))

;; The alias `name` binds to once nothing defines it, or -1.
(define (alias-of [p : (& Policy)] [name : (& str)]) : i64
  (let
    [weak (index (& p.weak) name)]
    (if (>= weak 0)
      weak
      (index (& p.alternates) name))))

(define (mismatch!
  [p : (&mut Policy)]
  [g : (&mut graph.Graph)]
  [key : (& str)]
  [value : (& str)]
  [origin : i64]) : graph.Status
  (let
    [at (index (& p.mismatch) key)]
    (when
      (< at 0)
      (names.insert-ref! (&mut p.mismatch) (string.copy key) p.settings.len)
      (named.push-ref!
        (&mut p.settings)
        (Named (string.copy key) (string.copy value) origin))
      (return (Ok)))
    (let
      [first (string.copy (& (array-ref p.settings.slots at).value))]
      [where (array-ref p.settings.slots at).origin]
      (if (string.eq (& first) value)
        (Ok)
        (Err
          (cat.str-cat
            "/FAILIFMISMATCH: mismatch detected for "
            (explain.quoted key)
            ": "
            (explain.section-input-label (& g.explain) where)
            " has value "
            (explain.quoted (& first))
            ", "
            (explain.section-input-label (& g.explain) origin)
            " has value "
            (explain.quoted value)))))))

(define (export! [p : (&mut Policy)] [record : dr.CoffDirectiveRecord]) : unit
  (records.push-ref! (&mut p.exports) record))

(define (include! [p : (&mut Policy)] [name : (& str)] [origin : i64]) : unit
  (named.push-ref! (&mut p.includes) (Named (string.copy name) "" origin)))

;; The next /INCLUDE name to root, or "" once every one is taken.
(define (next-include! [p : (&mut Policy)]) : String
  (if (< p.included p.includes.len)
    (begin
      (set! (deref p).included (+ p.included 1))
      (string.copy (& (array-ref p.includes.slots (- p.included 1)).name)))
    ""))

;; Library `path` is on the link.
(define (link-library! [p : (&mut Policy)] [path : (& str)]) : unit
  (strings.push-ref! (&mut p.linked) (lower-stem path)))

;; Whether /DEFAULTLIB:`name` is on the link or already suppressed.
(define (default-library? [p : (& Policy)] [name : (& str)]) : bool
  (let
    [stem (lower-stem name)]
    (or
      p.suppress-all
      (stem-listed? (& p.linked) (& stem))
      (stem-listed? (& p.suppressed) (& stem)))))

;; /NODEFAULTLIB:`name`, or every default library when `name` is "".
(define (suppress! [p : (&mut Policy)] [name : (& str)]) : unit
  (if (string.eq name "")
    (set! (deref p).suppress-all true)
    (strings.push-ref! (&mut p.suppressed) (lower-stem name))))

;; A library name as /DEFAULTLIB matches it: the file stem, ignoring ASCII
;; case and an optional `.lib` suffix.
(define (lower-stem [path : (& str)]) : String
  (let
    [length (string.string-length path)]
    [start : i64 0]
    [out (buf.byte-buf-builder-with-capacity length)]
    (for [i (iterator.range 0 length)]
      (let
        [c (cast (string.string-ref path i) : i64)]
        (when (or (= c 47) (= c 92)) (set! start (+ i 1)))))
    (for [i (iterator.range start length)]
      (let
        [c (cast (string.string-ref path i) : i64)]
        (buf.byte-buf-builder-push
          (&mut out)
          (cast
            (if (and (>= c 65) (<= c 90))
              (+ c 32)
              c)
            : u8))))
    (when
      (and
        (>= out.len 4)
        (= (array-ref out.slots (- out.len 4)) (cast 46 : u8))
        (= (array-ref out.slots (- out.len 3)) (cast 108 : u8))
        (= (array-ref out.slots (- out.len 2)) (cast 105 : u8))
        (= (array-ref out.slots (- out.len 1)) (cast 98 : u8)))
      (-= out.len 4))
    (buf.byte-buf-builder-to-string (& out))))

(define (stem-listed? [stems : (& strings.Vec)] [stem : (& str)]) : bool
  (for [i (iterator.range 0 stems.len)]
    (when (string.eq (& (array-ref stems.slots i)) stem) (return true)))
  false)