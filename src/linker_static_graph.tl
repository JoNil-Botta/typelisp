;; Selected input sections and symbol identities for a static link. ELF
;; adapters assign storage classes and relocation kinds; graph traversal does
;; not interpret either. Local relocation targets retain their object index.
(import stdlib.vector)
(import stdlib.hashmap)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import (hashmap.hashmap String i64) as names)
(import (vector.vector LinkSection core) as sections)
(import (vector.vector LinkSymbol core) as symbols)
(import (vector.vector LinkEdge core) as edges)
(import (vector.vector i64 core) as queue)

(defstruct LinkSection
  (name String)
  (class i64)
  (alignment i64)
  (size i64)
  (bytes (__tl_dyn-array u8))
  (group-peer i64)
  (first-edge i64)
  (first-child i64)
  (next-child i64)
  (live bool)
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
(defstruct AssociatedFixups
  (owner i64)
  (section i64)
  (first-edge i64))

(import (vector.vector AssociatedFixups core) as associations)

(defstruct Graph
  (sections sections.Vec)
  (symbols symbols.Vec)
  (edges edges.Vec)
  (associated associations.Vec)
  (globals names.Map)
  ;; Dense winner per symbol, valid while `winners-current` holds.
  (winners (__tl_dyn-array i32))
  (winners-current bool)
  (capacity-exceeded bool))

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
    (names.with-capacity 256)
    (__tl_make-array i32 0)
    false
    false))

(define (capacity! [g : (&mut Graph)] [reason : String]) : String
  (set! (deref g).capacity-exceeded true)
  reason)

(define (global [g : (& Graph)] [name : (& str)]) : i64
  (names.lookup-value-or (names.get-borrowed (& g.globals) name) absent))

(define (add-section! [g : (&mut Graph)] [s : LinkSection]) : unit
  (sections.push-ref! (&mut g.sections) s))

(define (associate! [g : (&mut Graph)] [owner : i64] [child : i64]) : unit
  (let
    [previous : i64 (array-ref g.sections.slots owner).first-child]
    (set! (array-ref g.sections.slots child).next-child previous)
    (set! (array-ref g.sections.slots owner).first-child child)))

;; Ownership is per record for a contribution such as an ELF frame table.
(define per-record-owner : i64
  -1)

(define (defer-associated! [g : (&mut Graph)] [owner : i64] [section : i64]) : unit
  (associations.push-ref!
    (&mut g.associated)
    (AssociatedFixups
      owner
      section
      (array-ref g.sections.slots section).first-edge))
  (set! (array-ref g.sections.slots section).first-edge -1)
  ;; A multi-owner section selects individual records after GC.
  (when (>= owner 0) (associate! g owner section)))

(define (add-edge! [g : (&mut Graph)] [source : i64] [edge : LinkEdge]) : unit
  (set! edge.next (array-ref g.sections.slots source).first-edge)
  (set! (array-ref g.sections.slots source).first-edge g.edges.len)
  (edges.push-ref! (&mut g.edges) edge))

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
          (names.insert-ref!
            (&mut g.globals)
            (string.copy (& s.name))
            g.symbols.len)]
        [(and (not s.weak) (not s.common))
          (return (Err (cat.str-cat "duplicate symbol: " s.name)))]
        [else unit])))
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

(define (enqueue! [g : (&mut Graph)] [work : (&mut queue.Vec)] [section : i64]) : unit
  (unless
    (array-ref g.sections.slots section).live
    (set! (array-ref g.sections.slots section).live true)
    (queue.push-ref! work section)))

(define (select! [g : (&mut Graph)] [entry : i64]) : unit
  (resolve-winners! g)
  (let
    [work : queue.Vec (queue.new)]
    [index : i64 0]
    (enqueue! g (&mut work) entry)
    (while (< index work.len)
      (let
        [source : i64 (array-ref work.slots index)]
        [peer : i64 (array-ref g.sections.slots source).group-peer]
        [child : i64 (array-ref g.sections.slots source).first-child]
        [edge : i64 (array-ref g.sections.slots source).first-edge]
        (when (>= peer 0) (enqueue! g (&mut work) peer))
        (while (>= child 0)
          (enqueue! g (&mut work) child)
          (set! child (array-ref g.sections.slots child).next-child))
        (while (>= edge 0)
          (let
            [ref : i64 (array-ref g.edges.slots edge).symbol]
            [id : i64 (resolved g ref)]
            ;; Linker-provided boundaries have values only after liveness.
            ;; Unresolved targets have no graph edge and are checked at fixup.
            (when
              (>= id 0)
              (let
                [section : i64 (array-ref g.symbols.slots id).section]
                (when (>= section 0) (enqueue! g (&mut work) section))))
            (set! edge (array-ref g.edges.slots edge).next))))
      (+= index 1))
    unit))