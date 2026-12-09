;; Selected input sections and symbol identities for a static link. ELF
;; adapters assign storage classes and relocation kinds; graph traversal does
;; not interpret either. Local relocation targets retain their object index.
;; Liveness belongs to the typed GC core: adapters add roots and edges here.
(import linker_gc_core as gc)
(import linker_explain as explain)
(import compiler_eh_frame as eh)
(import compiler_sframe_v3 as sframe)
(import stdlib.vector)
(import stdlib.hashmap)
(import stdlib.string)
(import stdlib.clone)
(import stdlib.str_cat_runtime as cat)
(import (hashmap.hashmap String i64) as names)
(import (vector.vector LinkSection core) as sections)
(import (vector.vector LinkSymbol core) as symbols)
(import (vector.vector LinkEdge core) as edges)
(import (vector.vector i64 core) as ints)
(import stdlib.iterator)

(defstruct LinkSection
  (name String)
  (class i64)
  (alignment i64)
  (size i64)
  (bytes (__tl_dyn-array u8))
  (first-edge i64)
  ;; GC node, assigned by `add-section!`.
  (node i64)
  (offset i64))

(defstruct LinkSymbol
  (name String)
  (section i64)
  (value i64)
  (global bool)
  (weak bool)
  (tls bool)
  (common bool)
  (info i64)
  (other i64)
  (size i64))

(defstruct LinkEdge
  (symbol i64)
  (offset i64)
  (kind i64)
  (addend i64)
  (next i64))

;; Associated metadata relocations describe a selected owner. They are applied
;; after GC, and never participate in the ordinary relocation worklist.
;; `records` is the first GC node of per-record subsections, or -1. `image`
;; indexes `unwind-images` for an `.eh_frame` and `sframe-images` for an
;; `.sframe` section: a table decoded once at input, or -1.
(defstruct AssociatedFixups
  (owner i64)
  (section i64)
  (first-edge i64)
  (records i64)
  (image i64))

(import (vector.vector AssociatedFixups core) as associations)

;; Full mode: the layout sorts the array keys with `(sort.vec i64)`.
(import (vector.vector i64) as array-keys)
(import (vector.vector eh.CompilerEhFrameImage core) as unwind-images)
(import (vector.vector sframe.CompilerSframeV3Image core) as sframe-images)

(defstruct Graph
  (sections sections.Vec)
  (symbols symbols.Vec)
  (edges edges.Vec)
  (associated associations.Vec)
  (unwind-images unwind-images.Vec)
  (sframe-images sframe-images.Vec)
  (globals names.Map)
  (gc gc.Core)
  (explain explain.Ledger)
  ;; Dense winner per symbol, valid while `winners-current` holds.
  (winners (__tl_dyn-array i32))
  (winners-current bool)
  ;; Selected COMDAT sections an adapter offers to identical-code folding.
  (foldable ints.Vec)
  ;; Array contribution keys in input order; the layout sorts them.
  (init-arrays array-keys.Vec)
  (failure FailureKind))

;; Why a link stopped. A classified kind names a cause the user can fix;
;; `Invariant` marks a broken reader, layout or image invariant.
(defenum FailureKind
  (Invariant)
  (Capacity)
  (UndefinedSymbol)
  (DuplicateSymbol)
  (OutputWrite))

(clone.gen-clone FailureKind)

(defstruct Failure
  (kind FailureKind)
  (message String))

(clone.gen-clone Failure)

(defenum Status
  (Ok)
  (Err String))

(define undefined : i64
  -1)
(define absolute : i64
  -2)
(define absent : i64
  -3)
(define weak-undefined : i64
  -6)

(define (new) : Graph
  (Graph
    (sections.new)
    (symbols.new)
    (edges.new)
    (associations.new)
    (unwind-images.new)
    (sframe-images.new)
    (names.with-capacity 256)
    (gc.new)
    (explain.new)
    (__tl_make-array i32 0)
    false
    (ints.new)
    (array-keys.new)
    (Invariant)))

;; Record why the link stops and return `reason` for the failing status.
(define (fail! [g : (&mut Graph)] [kind : FailureKind] [reason : String]) : String
  (set! (deref g).failure kind)
  reason)

(define (capacity! [g : (&mut Graph)] [reason : String]) : String
  (explain.note! (&mut g.explain) explain.link-limit (& reason) -1 -1)
  (fail! g (Capacity) reason))

;; A limit stopped the link while reading archive `path` (member `member`,
;; or -1). The ledger keeps only `reason` and the archive, which renders as
;; its basename; `message`, which may name the path as given, is returned.
(define (archive-capacity!
  [g : (&mut Graph)]
  [path : (& str)]
  [member : i64]
  [reason : (& str)]
  [message : String]) : String
  (let
    [file : i64 (explain.file! (&mut g.explain) path)]
    (explain.note! (&mut g.explain) explain.link-limit reason file member))
  (fail! g (Capacity) message))

(define (failed [g : (& Graph)] [message : String]) : Failure
  (Failure (clone-failure-kind (& g.failure)) message))

(define (global [g : (& Graph)] [name : (& str)]) : i64
  (names.lookup-value-or (names.get-borrowed (& g.globals) name) absent))

(define (push-section! [g : (&mut Graph)] [s : LinkSection] [kind : i64]) : i64
  (let
    [id : i64 (gc.add-node! (&mut g.gc) kind g.sections.len)]
    (set! s.node id)
    (sections.push-ref! (&mut g.sections) s)
    id))

(define (add-section! [g : (&mut Graph)] [s : LinkSection]) : unit
  (push-section! g s gc.section)
  unit)

;; Debug metadata is retained only through its owners and never feeds layout.
(define (add-metadata-section! [g : (&mut Graph)] [s : LinkSection]) : unit
  (push-section! g s gc.metadata)
  unit)

;; A linker-generated contribution, live with a typed root reason.
(define (add-synthetic-section!
  [g : (&mut Graph)]
  [s : LinkSection]
  [root : gc.Root]) : unit
  (let
    [id : i64 (push-section! g s gc.section)]
    (gc.add-synthetic! (&mut g.gc) id root)))

(define (foldable! [g : (&mut Graph)] [section : i64]) : unit
  (ints.push-ref! (&mut g.foldable) section))

(define (node [g : (& Graph)] [section : i64]) : i64
  (array-ref g.sections.slots section).node)

(define (live? [g : (& Graph)] [section : i64]) : bool
  (gc.live? (& g.gc) (array-ref g.sections.slots section).node))

(define (section-live? [g : (& Graph)] [s : (& LinkSection)]) : bool
  (gc.live? (& g.gc) s.node))

(define (root! [g : (&mut Graph)] [section : i64] [root : gc.Root]) : unit
  (gc.add-root! (&mut g.gc) (node g section) root))

;; GCC emits priorities up to 65535; a larger one has no room in the key.
(define array-priority-limit : i64
  536870912)

;; A preinit (0), init (1) or fini (2) array contribution of a selected input
;; as one sort key: kind, then numeric priority with unprioritized (-1)
;; entries last, then section index, which follows input order.
(define (array-key [section : i64] [kind : i64] [priority : i64]) : i64
  (bit-or
    (shl kind 61)
    (bit-or
      (if (< priority 0)
        (shl 1 60)
        (shl priority 31))
      section)))

(define (add-init-array!
  [g : (&mut Graph)]
  [section : i64]
  [kind : i64]
  [priority : i64]) : unit
  (root! g section (gc.InitArray))
  (array-keys.push-ref! (&mut g.init-arrays) (array-key section kind priority)))

(define (array-key-kind [key : i64]) : i64
  (shr key 61))

(define (array-key-section [key : i64]) : i64
  (bit-and key 0x7fffffff))

(define (discard! [g : (&mut Graph)] [section : i64] [why : gc.Discard]) : unit
  (gc.discard! (&mut g.gc) (node g section) why))

;; Whether marking could still reach and expand this section.
(define (expandable? [g : (& Graph)] [section : i64]) : bool
  (let
    [id : i64 (node g section)]
    (and
      (= (gc.kind (& g.gc) id) gc.section)
      (!= (gc.outcome (& g.gc) id) gc.discarded))))

;; A typed structural edge between two sections.
(define (link!
  [g : (&mut Graph)]
  [source : i64]
  [target : i64]
  [edge : gc.Edge]) : Status
  (match (gc.add-edge! (&mut g.gc) (node g source) (node g target) edge)
    [(Ok) (Ok)]
    [(Err reason) (Err reason)]))

;; Ownership is per record for a contribution such as an ELF frame table.
(define per-record-owner : i64
  -1)

;; Keep a frame table decoded at input for the unwind stage; returns its index.
(define (keep-unwind-image!
  [g : (&mut Graph)]
  [image : eh.CompilerEhFrameImage]) : i64
  (unwind-images.push-ref! (&mut g.unwind-images) image)
  (- g.unwind-images.len 1))

;; Keep an SFrame table decoded at input for the merge stage; returns its index.
(define (keep-sframe-image!
  [g : (&mut Graph)]
  [image : sframe.CompilerSframeV3Image]) : i64
  (sframe-images.push-ref! (&mut g.sframe-images) image)
  (- g.sframe-images.len 1))

(define (defer-associated!
  [g : (&mut Graph)]
  [owner : i64]
  [section : i64]
  [records : i64]
  [image : i64]) : Status
  (associations.push-ref!
    (&mut g.associated)
    (AssociatedFixups
      owner
      section
      (array-ref g.sections.slots section).first-edge
      records
      image))
  (set! (array-ref g.sections.slots section).first-edge -1)
  ;; A multi-owner section selects individual records after GC.
  (if (>= owner 0)
    (link! g owner section (gc.Associative))
    (Ok)))

(define (add-edge! [g : (&mut Graph)] [source : i64] [edge : LinkEdge]) : unit
  (set! edge.next (array-ref g.sections.slots source).first-edge)
  (set! (array-ref g.sections.slots source).first-edge g.edges.len)
  (edges.push-ref! (&mut g.edges) edge))

;; Note a contested definition: a strong override names the new symbol's
;; section first, every other decision the prior winner's.
(define (decide!
  [g : (&mut Graph)]
  [code : i64]
  [s : (& LinkSymbol)]
  [prior : i64]) : unit
  (let
    [kept : i64 (array-ref g.symbols.slots prior).section]
    (if (= code explain.symbol-overrides)
      (explain.note! (&mut g.explain) code (& s.name) s.section kept)
      (explain.note! (&mut g.explain) code (& s.name) kept s.section))))

(define (add-symbol! [g : (&mut Graph)] [s : LinkSymbol]) : Status
  ;; Any new symbol invalidates the dense winners until they are rebuilt.
  (set! (deref g).winners-current false)
  (when
    s.global
    (let
      [prior : i64 (global g (& s.name))]
      (cond
        [(= s.section undefined)
          (when
            (or (= prior absent) (and (= prior weak-undefined) (not s.weak)))
            (names.insert-ref!
              (&mut g.globals)
              (string.copy (& s.name))
              (if s.weak
                weak-undefined
                undefined)))]
        [(< prior 0)
          (names.insert-ref!
            (&mut g.globals)
            (string.copy (& s.name))
            g.symbols.len)]
        [(or
            (and s.tls (array-ref g.symbols.slots prior).common)
            (and s.common (array-ref g.symbols.slots prior).tls))
          (return
            (Err (cat.str-cat "TLS/common symbol type mismatch: " s.name)))]
        [(and s.common (array-ref g.symbols.slots prior).common)
          (decide! g explain.symbol-common-merged (& s) prior)
          (let
            [section : i64 (array-ref g.symbols.slots prior).section]
            [alignment : i64 (array-ref g.sections.slots s.section).alignment]
            (when
              (> alignment (array-ref g.sections.slots section).alignment)
              (set! (array-ref g.sections.slots section).alignment alignment))
            (when
              (> s.size (array-ref g.sections.slots section).size)
              (set! (array-ref g.sections.slots section).size s.size)
              (set! (array-ref g.symbols.slots prior).size s.size)))]
        [(and
          (not s.weak)
          (or
            (array-ref g.symbols.slots prior).weak
            (and (not s.common) (array-ref g.symbols.slots prior).common)))
          (decide! g explain.symbol-overrides (& s) prior)
          (names.insert-ref!
            (&mut g.globals)
            (string.copy (& s.name))
            g.symbols.len)]
        [(and (not s.weak) (not s.common))
          (decide! g explain.symbol-duplicate (& s) prior)
          (return
            (Err
              (fail!
                g
                (DuplicateSymbol)
                (cat.str-cat
                  "duplicate symbol: "
                  s.name
                  (explain.duplicate-note
                    (& g.explain)
                    (array-ref g.symbols.slots prior).section
                    s.section)))))]
        [else (decide! g explain.symbol-kept (& s) prior)])))
  (symbols.push-ref! (&mut g.symbols) s)
  (Ok))

(define (winner [g : (& local Graph)] [index : i64]) : i64
  (let
    [s : (& local LinkSymbol) (& (array-ref g.symbols.slots index))]
    (if s.global
      (global g (& s.name))
      index)))

(define (resolved [g : (& local Graph)] [index : i64]) : i64
  (cast (array-ref g.winners index) : i64))

;; Rebuild the dense winners. A reader phase checks `winners-current`, which
;; every later `add-symbol!` clears.
(define (resolve-winners! [g : (&mut Graph)]) : unit
  (let
    [n : i64 g.symbols.len]
    [table : (__tl_dyn-array i32) (__tl_make-array i32 n)]
    [i : i64 0]
    (while (< i n)
      (set! (array-ref table i) (cast (winner g i) : i32))
      (+= i 1))
    (set! (deref g).winners table)
    (set! (deref g).winners-current true)))

;; A live relocation to a strong symbol that no input defines. Call it once
;; linker-provided boundaries are defined, before any fixup.
(define (check-defined! [g : (&mut Graph)]) : Status
  (for [i (iterator.range 0 g.sections.len)]
    (when
      (live? g i)
      (let
        [edge : i64 (array-ref g.sections.slots i).first-edge]
        (while (>= edge 0)
          (let
            [symbol : i64 (array-ref g.edges.slots edge).symbol]
            (when
              (and
                (< (resolved g symbol) 0)
                (not (array-ref g.symbols.slots symbol).weak))
              (explain.note!
                (&mut g.explain)
                explain.symbol-unresolved
                (& (array-ref g.symbols.slots symbol).name)
                i
                -1)
              (return
                (Err
                  (fail!
                    g
                    (UndefinedSymbol)
                    (cat.str-cat
                      "undefined reference to "
                      (string.copy (& (array-ref g.symbols.slots symbol).name))
                      (explain.reference-note
                        (& g.explain)
                        (& (array-ref g.sections.slots i).name)
                        i)))))))
          (set! edge (array-ref g.edges.slots edge).next)))))
  (Ok))

;; Follow the relocations of a live section to their resolved winners.
;; Linker-provided boundaries have values only after liveness. Unresolved
;; targets have no graph edge and are checked at fixup.
(define (expand-relocations! [g : (&mut Graph)] [source : i64]) : Status
  (when (!= (gc.kind (& g.gc) source) gc.section) (return (Ok)))
  (let
    [edge : i64
      (array-ref g.sections.slots (gc.subject (& g.gc) source)).first-edge]
    (while (>= edge 0)
      (let
        [id : i64 (resolved g (array-ref g.edges.slots edge).symbol)]
        (when
          (>= id 0)
          (let
            [section : i64 (array-ref g.symbols.slots id).section]
            (when
              (>= section 0)
              (match (gc.follow!
                (&mut g.gc)
                source
                (node g section)
                (gc.Relocation))
                [(Ok) unit]
                [(Err reason) (return (Err reason))]))))
        (set! edge (array-ref g.edges.slots edge).next)))
    (Ok)))

(define (gc-status [status : gc.Status]) : Status
  (match status
    [(Ok) (Ok)]
    [(Err reason) (Err reason)]))

;; Admit pending roots. A GC-disabled link roots every admissible node.
(define (flush-roots! [g : (&mut Graph)]) : Status
  (unless (gc.enabled? (& g.gc)) (gc.retain-all! (&mut g.gc)))
  (gc-status (gc.flush-roots! (&mut g.gc))))

;; Mark everything reachable from the pending roots and freeze the ledger.
(define (mark! [g : (&mut Graph)]) : Status
  (resolve-winners! g)
  (try (gc-status (gc.validate! (&mut g.gc))))
  (try (flush-roots! g))
  (let
    [at : i64 (gc.next! (&mut g.gc))]
    (while (>= at 0)
      (try (gc-status (gc.expand! (&mut g.gc) at)))
      (try (expand-relocations! g at))
      (set! at (gc.next! (&mut g.gc)))))
  (gc-status (gc.finish! (&mut g.gc))))