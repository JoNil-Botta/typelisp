;; Identical COMDAT folding (ICF) for the static PE link.
;;
;; After marking, the live COMDAT code sections a reader offered through
;; `graph.foldable!` are split into classes of equal units. A unit is one such
;; section and its live associative children (`.pdata`, abort and backtrace
;; rows), in section order. Two units are equal when every member pair has the
;; same name, class, alignment, size, bytes and relocation sites, and every
;; relocation reaches an equal target: the same section, or the same member
;; of the unit itself or of unpinned units in one class, at the same offset.
;; Targets compare up to the classes themselves, so the classes start from
;; equal content and split until no class splits (the greatest fixpoint):
;; mutually recursive twins fold.
;;
;; Safe folding: an address that the program can observe stays unique. A unit
;; is pinned when its section is a GC root (the entry, a TLS callback, and any
;; export or runtime root; a DLL export table reaches code through ADDR32NB
;; edges and so pins it, input-side /EXPORT directives are still rejected
;; pending #7102, and /GUARD is rejected so no load config refers to code), or
;; when a live
;; relocation reaches it other than as a direct branch: data, `.xdata` handler
;; RVAs and RIP-relative operands all pin, its own code's included. Only the
;; unit's own `.pdata` and rows fold with it, so they pin nothing. Pinning is
;; settled before partitioning, and a reference into another pinned unit is
;; equal only to a reference to that same section. A class keeps its
;; first pinned member, else its first member, and every unpinned member folds
;; into that keeper with its children: a call cannot tell equal code apart. Any
;; other pinned member stays. The symbols a folded member defines move to the
;; keeper's matching member at the same offset, so layout and relocation see
;; only the keeper and no orphan `.pdata` or row remains. Every order is by
;; section index, so equal inputs fold identically.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_pe_input as input)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.hashmap)
(import (vector.vector i64 core) as ints)
(import (hashmap.hashmap i64 i64) as buckets)

(defstruct Fold
  ;; Candidate index -> its section.
  (candidates ints.Vec)
  ;; Section -> the candidate whose unit it belongs to, or -1.
  (home (__tl_dyn-array i64))
  ;; Section -> 0 for a candidate, k + 1 for its child k.
  (slot (__tl_dyn-array i64))
  ;; Candidate -> first position in `members`; one extra end entry.
  (first-member (__tl_dyn-array i64))
  (members (__tl_dyn-array i64))
  ;; Member position -> first index in `relocations`; one extra end entry.
  (first-relocation (__tl_dyn-array i64))
  ;; Edge ids of each member, by offset.
  (relocations ints.Vec)
  ;; Candidate -> class.
  (class (__tl_dyn-array i64))
  ;; Candidate -> whether its address is observable; set before partitioning.
  (pin (__tl_dyn-array bool)))

;; Hashes only pick buckets; equality is always checked exactly.
(define hash-mask : i64
  0xffffffffff)

(define (mix [h : i64] [x : i64]) : i64
  (bit-and (+ (* h 31) (bit-and x hash-mask)) hash-mask))

(define (filled [n : i64] [value : i64]) : (__tl_dyn-array i64)
  (let
    [a (__tl_make-array i64 n)]
    (for [i (iterator.range 0 n)]
      (set! (array-ref a i) value))
    a))

;; Whether relocation `e` of section `s` is a direct branch: a call, jump or
;; conditional jump. Only IMAGE_REL_AMD64_REL32 from code qualifies, and only
;; after the opcode E8 (call), E9 (jmp) or 0F 80..8F (jcc). Every other use of
;; a rel32 field is a RIP-relative memory operand, whose ModRM byte directly
;; precedes the displacement (RIP-relative takes no SIB) and has mod 00 and
;; r/m 101: 05, 0D, ..., 3D. That byte is never E8, E9 or 80..8F.
(define (branch? [g : (& g graph.Graph)] [s : i64] [e : i64]) : bool
  (let
    [sec : (& g graph.LinkSection) (& (array-ref g.sections.slots s))]
    [at (array-ref g.edges.slots e).offset]
    (and
      (= (array-ref g.edges.slots e).kind 4)
      (= sec.class input.code)
      (>= at 1)
      (<= at (array-length sec.bytes))
      (let
        [op (cast (array-ref sec.bytes (- at 1)) : i64)]
        (or
          (= op 0xe8)
          (= op 0xe9)
          (and
            (>= at 2)
            (= (cast (array-ref sec.bytes (- at 2)) : i64) 0x0f)
            (>= op 0x80)
            (<= op 0x8f)))))))

(define (member-count [f : (& Fold)] [c : i64]) : i64
  (- (array-ref f.first-member (+ c 1)) (array-ref f.first-member c)))

;; Collect the units: candidates, then each live associative child of one.
(define (units [g : (& g graph.Graph)]) : Fold
  (let
    [n g.sections.len]
    [home (filled n -1)]
    [slot (__tl_make-array i64 n)]
    [candidates (ints.new)]
    (for [k (iterator.range 0 g.foldable.len)]
      (let
        [s (array-ref g.foldable.slots k)]
        (when
          (graph.live? g s)
          (set! (array-ref home s) candidates.len)
          (ints.push-ref! (&mut candidates) s))))
    (let
      [m candidates.len]
      [count (filled m 1)]
      (for [s (iterator.range 1 n)]
        (let
          [node (graph.node g s)]
          [owner (gc.owner (& g.gc) node)]
          (when
            (and
              (>= owner 0)
              (graph.live? g s)
              (= (gc.kind (& g.gc) node) gc.section))
            (let
              [c (array-ref home (gc.subject (& g.gc) owner))]
              (when
                (>= c 0)
                (set! (array-ref home s) c)
                (set! (array-ref slot s) (array-ref count c))
                (+= (array-ref count c) 1))))))
      (let
        [first (__tl_make-array i64 (+ m 1))]
        (for [c (iterator.range 0 m)]
          (set!
            (array-ref first (+ c 1))
            (+ (array-ref first c) (array-ref count c))))
        (let
          [total (array-ref first m)]
          [members (__tl_make-array i64 total)]
          [first-relocation (__tl_make-array i64 (+ total 1))]
          [relocations (ints.new)]
          (for [s (iterator.range 1 n)]
            (let
              [c (array-ref home s)]
              (when
                (>= c 0)
                (set!
                  (array-ref members (+ (array-ref first c) (array-ref slot s)))
                  s))))
          (for [p (iterator.range 0 total)]
            (let
              [start relocations.len]
              [e (array-ref g.sections.slots (array-ref members p)).first-edge]
              (set! (array-ref first-relocation p) start)
              (while (>= e 0)
                (ints.push-ref! (&mut relocations) e)
                (set! e (array-ref g.edges.slots e).next))
              ;; Sort this member's edges by offset; each list is short.
              (for [i (iterator.range (+ start 1) relocations.len)]
                (let
                  [moving (array-ref relocations.slots i)]
                  [j i]
                  (while (and
                    (> j start)
                    (>
                      (array-ref
                        g.edges.slots
                        (array-ref relocations.slots (- j 1))).offset
                      (array-ref g.edges.slots moving).offset))
                    (set!
                      (array-ref relocations.slots j)
                      (array-ref relocations.slots (- j 1)))
                    (-= j 1))
                  (set! (array-ref relocations.slots j) moving)))))
          (set! (array-ref first-relocation total) relocations.len)
          (Fold
            candidates
            home
            slot
            first
            members
            first-relocation
            relocations
            (__tl_make-array i64 m)
            (__tl_make-array bool 0)))))))

(defstruct Target
  (tag i64)
  (a i64)
  (b i64)
  (value i64))

;; What relocation `e` of unit `from` reaches. A member of another pinned unit
;; is named by its section: its address stays unique, so only a reference to
;; that very section is equal. Any other unit member is named by class and
;; slot.
(define (target [g : (& g graph.Graph)] [f : (& Fold)] [from : i64] [e : i64]) : Target
  (let
    [symbol (array-ref g.edges.slots e).symbol]
    [w (graph.resolved g symbol)]
    (if (< w 0)
      (Target 3 symbol 0 0)
      (let
        [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots w))]
        [sec sym.section]
        (cond
          [(and
              (>= sec 0)
              (>= (array-ref f.home sec) 0)
              (or
                (= (array-ref f.home sec) from)
                (not (array-ref f.pin (array-ref f.home sec)))))
            (Target
              0
              (array-ref f.class (array-ref f.home sec))
              (array-ref f.slot sec)
              sym.value)]
          [(>= sec 0) (Target 1 sec 0 sym.value)]
          [else (Target 2 w 0 sym.value)])))))

(define (same-target? [x : Target] [y : Target]) : bool
  (and (= x.tag y.tag) (= x.a y.a) (= x.b y.b) (= x.value y.value)))

(define (content-hash [g : (& g graph.Graph)] [f : (& Fold)] [c : i64]) : i64
  (let
    [h (member-count f c)]
    (for [p
      (iterator.range
        (array-ref f.first-member c)
        (array-ref f.first-member (+ c 1)))]
      (let
        [sec : (& g graph.LinkSection)
          (& (array-ref g.sections.slots (array-ref f.members p)))]
        (set! h (mix (mix (mix h sec.class) sec.alignment) sec.size))
        (for [i (iterator.range 0 (array-length sec.bytes))]
          (set! h (mix h (cast (array-ref sec.bytes i) : i64))))
        (for [r
          (iterator.range
            (array-ref f.first-relocation p)
            (array-ref f.first-relocation (+ p 1)))]
          (let
            [edge : (& g graph.LinkEdge)
              (& (array-ref g.edges.slots (array-ref f.relocations.slots r)))]
            (set! h (mix (mix h edge.offset) edge.kind))))))
    h))

(define (same-content?
  [g : (& g graph.Graph)]
  [f : (& Fold)]
  [a : i64]
  [b : i64]) : bool
  (unless (= (member-count f a) (member-count f b)) (return false))
  (for [k (iterator.range 0 (member-count f a))]
    (let
      [pa (+ (array-ref f.first-member a) k)]
      [pb (+ (array-ref f.first-member b) k)]
      [x : (& g graph.LinkSection)
        (& (array-ref g.sections.slots (array-ref f.members pa)))]
      [y : (& g graph.LinkSection)
        (& (array-ref g.sections.slots (array-ref f.members pb)))]
      [ra (array-ref f.first-relocation pa)]
      [rb (array-ref f.first-relocation pb)]
      [n (- (array-ref f.first-relocation (+ pa 1)) ra)]
      (unless
        (and
          (string.eq (& x.name) (& y.name))
          (= x.class y.class)
          (= x.alignment y.alignment)
          (= x.size y.size)
          (= (array-length x.bytes) (array-length y.bytes))
          (= n (- (array-ref f.first-relocation (+ pb 1)) rb)))
        (return false))
      (for [i (iterator.range 0 (array-length x.bytes))]
        (unless (= (array-ref x.bytes i) (array-ref y.bytes i)) (return false)))
      (for [i (iterator.range 0 n)]
        (let
          [u : (& g graph.LinkEdge)
            (&
              (array-ref g.edges.slots (array-ref f.relocations.slots (+ ra i))))]
          [v : (& g graph.LinkEdge)
            (&
              (array-ref g.edges.slots (array-ref f.relocations.slots (+ rb i))))]
          (unless (and (= u.offset v.offset) (= u.kind v.kind)) (return false))))))
  true)

;; Relocation ranges of a unit: all its members' relocations are contiguous.
(define (first-of [f : (& Fold)] [c : i64]) : i64
  (array-ref f.first-relocation (array-ref f.first-member c)))

(define (end-of [f : (& Fold)] [c : i64]) : i64
  (array-ref f.first-relocation (array-ref f.first-member (+ c 1))))

(define (target-hash [g : (& g graph.Graph)] [f : (& Fold)] [c : i64]) : i64
  (let
    [h (array-ref f.class c)]
    (for [r (iterator.range (first-of f c) (end-of f c))]
      (let
        [t (target g f c (array-ref f.relocations.slots r))]
        (set! h (mix (mix (mix (mix h t.tag) t.a) t.b) t.value))))
    h))

;; Units of one class have equal relocation counts.
(define (same-targets?
  [g : (& g graph.Graph)]
  [f : (& Fold)]
  [a : i64]
  [b : i64]) : bool
  (unless (= (array-ref f.class a) (array-ref f.class b)) (return false))
  (let
    [ra (first-of f a)]
    [rb (first-of f b)]
    (for [i (iterator.range 0 (- (end-of f a) ra))]
      (unless
        (same-target?
          (target g f a (array-ref f.relocations.slots (+ ra i)))
          (target g f b (array-ref f.relocations.slots (+ rb i))))
        (return false))))
  true)

;; One partition step: each unit joins the first earlier unit of its bucket
;; that it equals, or starts a class. Returns the new class per unit; the
;; class count is the last entry.
(define (partition [g : (& g graph.Graph)] [f : (& Fold)] [content? : bool]) : (__tl_dyn-array
    i64)
  (let
    [m f.candidates.len]
    [next (__tl_make-array i64 (+ m 1))]
    [chain (filled m -1)]
    [heads (buckets.with-capacity (* 2 m))]
    [classes : i64 0]
    (for [c (iterator.range 0 m)]
      (let
        [h
          (if content?
            (content-hash g f c)
            (target-hash g f c))]
        [rep (buckets.get-value-or (& heads) h -1)]
        [found : i64 -1]
        (while (and (>= rep 0) (< found 0))
          (if (if content?
            (same-content? g f rep c)
            (same-targets? g f rep c))
            (set! found rep)
            (set! rep (array-ref chain rep))))
        (if (>= found 0)
          (set! (array-ref next c) (array-ref next found))
          (begin
            (set! (array-ref next c) classes)
            (+= classes 1)
            (set! (array-ref chain c) (buckets.get-value-or (& heads) h -1))
            (buckets.insert-ref! (&mut heads) h c)))))
    (set! (array-ref next m) classes)
    next))

;; Pinned units: GC roots, and units reached other than by a direct branch,
;; except from their own `.pdata` and rows, which fold with them. A unit's own
;; code taking its address pins it.
(define (pinned [g : (& g graph.Graph)] [f : (& Fold)]) : (__tl_dyn-array bool)
  (let
    [m f.candidates.len]
    [result (__tl_make-array bool m)]
    (for [c (iterator.range 0 m)]
      (when
        (<
          (gc.reason (& g.gc) (graph.node g (array-ref f.candidates.slots c)))
          (gc.edge-id (gc.Relocation)))
        (set! (array-ref result c) true)))
    (for [s (iterator.range 1 g.sections.len)]
      (when
        (graph.live? g s)
        (let
          [e (array-ref g.sections.slots s).first-edge]
          (while (>= e 0)
            (let
              [w (graph.resolved g (array-ref g.edges.slots e).symbol)]
              (when
                (>= w 0)
                (let
                  [t (array-ref g.symbols.slots w).section]
                  (when
                    (and
                      (>= t 0)
                      (>= (array-ref f.home t) 0)
                      (not
                        (and
                          (= (array-ref f.home t) (array-ref f.home s))
                          (> (array-ref f.slot s) 0)))
                      (not (branch? g s e)))
                    (set! (array-ref result (array-ref f.home t)) true)))))
            (set! e (array-ref g.edges.slots e).next)))))
    result))

;; Fold every unpinned unit into the keeper of its class.
(define (fold! [g : (&mut graph.Graph)]) : graph.Status
  (graph.resolve-winners! g)
  (let
    [f (units g)]
    [m f.candidates.len]
    (when (< m 2) (return (Ok)))
    (set! f.pin (pinned g (& f)))
    (let
      [next (partition g (& f) true)]
      [classes (array-ref next m)]
      [rounds : i64 0]
      (while true
        (for [c (iterator.range 0 m)]
          (set! (array-ref f.class c) (array-ref next c)))
        (set! next (partition g (& f) false))
        (when (= (array-ref next m) classes) (break))
        (set! classes (array-ref next m))
        (+= rounds 1)
        (when
          (> rounds m)
          (return (Err "identical-code folding did not converge"))))
      (let
        [keeper (filled classes -1)]
        [redirect (filled g.sections.len -1)]
        (for [c (iterator.range 0 m)]
          (let
            [k (array-ref keeper (array-ref f.class c))]
            (when
              (or (< k 0) (and (array-ref f.pin c) (not (array-ref f.pin k))))
              (set! (array-ref keeper (array-ref f.class c)) c))))
        (for [c (iterator.range 0 m)]
          (let
            [k (array-ref keeper (array-ref f.class c))]
            (when
              (and (!= k c) (not (array-ref f.pin c)))
              (for [i (iterator.range 0 (member-count (& f) c))]
                (let
                  [from
                    (array-ref f.members (+ (array-ref f.first-member c) i))]
                  [to (array-ref f.members (+ (array-ref f.first-member k) i))]
                  (match (gc.fold!
                    (&mut g.gc)
                    (graph.node g from)
                    (graph.node g to))
                    [(Ok) unit]
                    [(Err reason) (return (Err reason))])
                  (set! (array-ref redirect from) to))))))
        (for [i (iterator.range 0 g.symbols.len)]
          (let
            [s (array-ref g.symbols.slots i).section]
            (when
              (and (>= s 0) (>= (array-ref redirect s) 0))
              (set!
                (array-ref g.symbols.slots i).section
                (array-ref redirect s)))))
        (Ok)))))