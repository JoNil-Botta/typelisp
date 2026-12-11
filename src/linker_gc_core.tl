;; Typed liveness core for static links. Format adapters register nodes,
;; typed roots, and typed edges; only this module records an outcome. Marking
;; is an iterative FIFO walk, so every node is expanded at most once. Each
;; live node keeps a first witness: the smallest (reason, source) among the
;; predecessors at its least recorded depth. When every root is flushed before
;; the walk (ELF), depths are exact and the witness does not depend on
;; registration order. A root flushed mid-walk (PE archive extraction) lowers
;; only that node's depth, not its descendants', so their witnesses then
;; follow extraction order.
(import stdlib.vector)
(import stdlib.hashmap)
(import (vector.vector i64 core) as ints)
(import (vector.vector GcEdge core) as typed-edges)
(import (hashmap.hashmap i64 i64) as keys)

(defenum Root
  (Entry)
  (Forced)
  (Exported)
  (InitArray)
  (Tls)
  (TlsCallback)
  (TargetRuntime)
  (RetainAll)
  (Retain))

(defenum Edge
  (Relocation)
  (GroupMember)
  (Associative)
  (UnwindFde)
  (UnwindCie)
  (DebugDependency))

;; Why a node can never become live.
(defenum Discard
  (GroupLoser)
  (ComdatLoser)
  (NotAllocated))

;; Stable reason IDs. Roots are below every edge reason.
(define (root-id [root : Root]) : i64
  (match root
    [(Entry) 1]
    [(Forced) 2]
    [(Exported) 3]
    [(InitArray) 4]
    [(Tls) 5]
    [(TlsCallback) 6]
    [(TargetRuntime) 7]
    [(RetainAll) 8]
    [(Retain) 9]))

(define (edge-id [edge : Edge]) : i64
  (match edge
    [(Relocation) 16]
    [(GroupMember) 17]
    [(Associative) 18]
    [(UnwindFde) 19]
    [(UnwindCie) 20]
    [(DebugDependency) 21]))

(define (discard-id [why : Discard]) : i64
  (match why
    [(GroupLoser) 32]
    [(ComdatLoser) 33]
    [(NotAllocated) 34]))

;; Node kinds. A section is expanded by its adapter's relocations as well; a
;; record is a subsection such as an FDE or CIE; metadata is retained only
;; through its owners and never expanded, so it cannot root code.
(define section : i64
  0)
(define record : i64
  1)
(define metadata : i64
  2)

;; Outcomes.
(define unreached : i64
  0)
(define live : i64
  1)
(define retained : i64
  2)
(define discarded : i64
  3)

;; Identical-code folding retired this live node after marking: the equal
;; live node in its witness takes its place in the image. Its reason is
;; `folded-id`, above every root, edge and discard reason.
(define folded : i64
  4)
(define folded-id : i64
  48)

;; A merged input, such as a resource tree, is likewise retired after marking:
;; the linker-built node in its witness carries its contents.
(define merged-id : i64
  49)

;; Nodes stay below 2^28 so an edge key packs into one i64.
(define max-nodes : i64
  268435456)

(defstruct GcEdge
  (target i64)
  (kind i64)
  (next i64))

(defstruct Core
  (kinds ints.Vec)
  (subjects ints.Vec)
  (outcomes ints.Vec)
  (reasons ints.Vec)
  (witnesses ints.Vec)
  (depths ints.Vec)
  (owners ints.Vec)
  (first-edge ints.Vec)
  (edges typed-edges.Vec)
  (edge-keys keys.Map)
  ;; Pending roots as (node, reason) pairs, admitted last-first.
  (pending ints.Vec)
  (queue ints.Vec)
  (head i64)
  ;; Nodes below this were already offered to `retain-all!`.
  (retained-upto i64)
  (enabled bool)
  (finished bool))

(defstruct Summary
  (sections-live i64)
  (sections-dead i64)
  (edges-live i64)
  (edges-dead i64))

(defenum Status
  (Ok)
  (Err String))

(define (new) : Core
  (Core
    (ints.new)
    (ints.new)
    (ints.new)
    (ints.new)
    (ints.new)
    (ints.new)
    (ints.new)
    (ints.new)
    (typed-edges.new)
    (keys.with-capacity 64)
    (ints.new)
    (ints.new)
    0
    0
    true
    false))

(define (count [c : (& Core)]) : i64
  c.kinds.len)

(define (kind [c : (& Core)] [node : i64]) : i64
  (array-ref c.kinds.slots node))

(define (subject [c : (& Core)] [node : i64]) : i64
  (array-ref c.subjects.slots node))

(define (outcome [c : (& Core)] [node : i64]) : i64
  (array-ref c.outcomes.slots node))

(define (reason [c : (& Core)] [node : i64]) : i64
  (array-ref c.reasons.slots node))

(define (witness [c : (& Core)] [node : i64]) : i64
  (array-ref c.witnesses.slots node))

;; The associative owner of a node, or -1.
(define (owner [c : (& Core)] [node : i64]) : i64
  (array-ref c.owners.slots node))

(define (live? [c : (& Core)] [node : i64]) : bool
  (= (array-ref c.outcomes.slots node) live))

(define (enabled? [c : (& Core)]) : bool
  c.enabled)

(define (set-enabled! [c : (&mut Core)] [enabled : bool]) : unit
  (set! (deref c).enabled enabled))

(define (add-node! [c : (&mut Core)] [node-kind : i64] [node-subject : i64]) : i64
  (let
    [id : i64 c.kinds.len]
    (ints.push-ref! (&mut c.kinds) node-kind)
    (ints.push-ref! (&mut c.subjects) node-subject)
    (ints.push-ref! (&mut c.outcomes) unreached)
    (ints.push-ref! (&mut c.reasons) 0)
    (ints.push-ref! (&mut c.witnesses) -1)
    (ints.push-ref! (&mut c.depths) 0)
    (ints.push-ref! (&mut c.owners) -1)
    (ints.push-ref! (&mut c.first-edge) -1)
    id))

;; A resolver, group, or COMDAT loser. It can never become live.
(define (discard! [c : (&mut Core)] [node : i64] [why : Discard]) : unit
  (when
    (= (array-ref c.outcomes.slots node) unreached)
    (set! (array-ref c.outcomes.slots node) discarded)
    (set! (array-ref c.reasons.slots node) (discard-id why))))

;; A linker-generated contribution is live by construction; its producer
;; adds whatever it needs directly, so it is not expanded.
(define (add-synthetic! [c : (&mut Core)] [node : i64] [root : Root]) : unit
  (set! (array-ref c.outcomes.slots node) live)
  (set! (array-ref c.reasons.slots node) (root-id root)))

(define (add-edge!
  [c : (&mut Core)]
  [source : i64]
  [target : i64]
  [edge : Edge]) : Status
  (when c.finished (return (Err "linker GC: edge added after marking")))
  (when
    (or (>= source max-nodes) (>= target max-nodes))
    (return (Err "linker GC: node limit exceeded")))
  (let
    [id : i64 (edge-id edge)]
    [key : i64 (bit-or (shl source 34) (bit-or (shl target 5) id))]
    (when (keys.contains? (& c.edge-keys) key) (return (Ok)))
    (when
      (= id (edge-id (Associative)))
      (when
        (or (= source target) (>= (array-ref c.owners.slots target) 0))
        (return (Err "linker GC: invalid associative owner")))
      (set! (array-ref c.owners.slots target) source))
    (keys.insert-ref! (&mut c.edge-keys) key 0)
    (typed-edges.push-ref!
      (&mut c.edges)
      (GcEdge target id (array-ref c.first-edge.slots source)))
    (set! (array-ref c.first-edge.slots source) (- c.edges.len 1))
    (Ok)))

;; Owner chains must end before marking; a cycle fails the link.
(define (validate! [c : (&mut Core)]) : Status
  (let
    [n : i64 c.kinds.len]
    [state : (__tl_dyn-array u8) (__tl_make-array u8 n)]
    [i : i64 0]
    (while (< i n)
      (let
        [at : i64 i]
        (while (and (>= at 0) (= (array-ref state at) (cast 0 : u8)))
          (set! (array-ref state at) (cast 1 : u8))
          (set! at (array-ref c.owners.slots at)))
        (when
          (and (>= at 0) (= (array-ref state at) (cast 1 : u8)))
          (return (Err "linker GC: cyclic associative owner chain")))
        (set! at i)
        (while (and (>= at 0) (= (array-ref state at) (cast 1 : u8)))
          (set! (array-ref state at) (cast 2 : u8))
          (set! at (array-ref c.owners.slots at))))
      (+= i 1))
    (Ok)))

(define (add-root! [c : (&mut Core)] [node : i64] [root : Root]) : unit
  (ints.push-ref! (&mut c.pending) node)
  (ints.push-ref! (&mut c.pending) (root-id root)))

;; GC-disabled links root every admissible section and still mark, so the
;; ledger keeps the same shape and checks. Records and metadata still follow
;; their owners. Each node is offered once, however often roots are flushed.
(define (retain-all! [c : (&mut Core)]) : unit
  (let
    [i : i64 c.kinds.len]
    (while (> i c.retained-upto)
      (-= i 1)
      (when
        (and
          (= (array-ref c.kinds.slots i) section)
          (= (array-ref c.outcomes.slots i) unreached))
        (add-root! c i (RetainAll))))
    (set! (deref c).retained-upto c.kinds.len)))

(define (reach! [c : (&mut Core)] [node : i64] [why : i64] [source : i64]) : Status
  (let
    [state : i64 (array-ref c.outcomes.slots node)]
    [depth : i64
      (if (< source 0)
        0
        (+ (array-ref c.depths.slots source) 1))]
    (cond
      [(= state discarded)
        (return (Err "reference to discarded input section"))]
      ;; Metadata is reachable only from its owners; any other edge would
      ;; place it in the image.
      [(and
          (= (array-ref c.kinds.slots node) metadata)
          (>= why (edge-id (Relocation)))
          (!= why (edge-id (DebugDependency))))
        (return (Err "reference to discarded input section"))]
      [(= state unreached)
        (set! (array-ref c.reasons.slots node) why)
        (set! (array-ref c.witnesses.slots node) source)
        (set! (array-ref c.depths.slots node) depth)
        (if (= (array-ref c.kinds.slots node) metadata)
          (set! (array-ref c.outcomes.slots node) retained)
          (begin
            (set! (array-ref c.outcomes.slots node) live)
            (ints.push-ref! (&mut c.queue) node)))]
      [else
        (let
          [prior : i64 (array-ref c.depths.slots node)]
          [prior-why : i64 (array-ref c.reasons.slots node)]
          (when
            (or
              (< depth prior)
              (and
                (= depth prior)
                (or
                  (< why prior-why)
                  (and
                    (= why prior-why)
                    (< source (array-ref c.witnesses.slots node))))))
            (set! (array-ref c.reasons.slots node) why)
            (set! (array-ref c.witnesses.slots node) source)
            (set! (array-ref c.depths.slots node) depth)))])
    (Ok)))

(define (flush-roots! [c : (&mut Core)]) : Status
  (when c.finished (return (Err "linker GC: root added after marking")))
  (let
    [at : i64 c.pending.len]
    (while (> at 0)
      (-= at 2)
      (try
        (reach!
          c
          (array-ref c.pending.slots at)
          (array-ref c.pending.slots (+ at 1))
          -1)))
    (set! (deref c).pending (ints.new))
    (Ok)))

;; Typed adapters report each traversed edge here.
(define (follow! [c : (&mut Core)] [source : i64] [target : i64] [edge : Edge]) : Status
  (reach! c target (edge-id edge) source))

;; The next live node to expand, or -1 once the walk is drained.
(define (next! [c : (&mut Core)]) : i64
  (if (< c.head c.queue.len)
    (let
      [node : i64 (array-ref c.queue.slots c.head)]
      (set! (deref c).head (+ c.head 1))
      node)
    -1))

;; Expand typed structural edges in their list order (newest first).
(define (expand! [c : (&mut Core)] [node : i64]) : Status
  (let
    [edge : i64 (array-ref c.first-edge.slots node)]
    (while (>= edge 0)
      (let
        [e : GcEdge (array-ref c.edges.slots edge)]
        (try (reach! c e.target e.kind node))
        (set! edge e.next)))
    (Ok)))

(define (drain! [c : (&mut Core)]) : Status
  (let
    [node : i64 (next! c)]
    (while (>= node 0)
      (try (expand! c node))
      (set! node (next! c)))
    (Ok)))

;; Freeze the ledger. Later nodes may only be synthetic contributions.
(define (finish! [c : (&mut Core)]) : Status
  (unless
    (and (= c.head c.queue.len) (= c.pending.len 0))
    (return (Err "linker GC: marking finished with pending work")))
  (set! (deref c).finished true)
  (Ok))

;; Retire a live node in favour of the equal live `keeper` once marking is
;; finished.
(define (fold! [c : (&mut Core)] [node : i64] [keeper : i64]) : Status
  (retire! c node keeper folded-id))

;; Retire a live input in favour of the linker-built live `keeper` that merges
;; its contents, once marking is finished.
(define (merge! [c : (&mut Core)] [node : i64] [keeper : i64]) : Status
  (retire! c node keeper merged-id))

(define (retire! [c : (&mut Core)] [node : i64] [keeper : i64] [why : i64]) : Status
  (unless
    (and
      c.finished
      (!= node keeper)
      (= (array-ref c.outcomes.slots node) live)
      (= (array-ref c.outcomes.slots keeper) live))
    (return (Err "linker GC: invalid fold")))
  (set! (array-ref c.outcomes.slots node) folded)
  (set! (array-ref c.reasons.slots node) why)
  (set! (array-ref c.witnesses.slots node) keeper)
  (Ok))

;; Counters over sections and typed edges. Adapter relocation edges are
;; reported by the caller as (live, total).
(define (summary
  [c : (& Core)]
  [relocations-live : i64]
  [relocations-total : i64]) : Summary
  (let
    [result : Summary
      (Summary 0 0 relocations-live (- relocations-total relocations-live))]
    [i : i64 0]
    (while (< i c.kinds.len)
      (let
        [is-live : bool (!= (array-ref c.outcomes.slots i) unreached)]
        [is-live : bool
          (and
            is-live
            (!= (array-ref c.outcomes.slots i) discarded)
            (!= (array-ref c.outcomes.slots i) folded))]
        [edge : i64 (array-ref c.first-edge.slots i)]
        (when
          (!= (array-ref c.kinds.slots i) record)
          (if is-live
            (+= result.sections-live 1)
            (+= result.sections-dead 1)))
        (while (>= edge 0)
          (if is-live
            (+= result.edges-live 1)
            (+= result.edges-dead 1))
          (set! edge (array-ref c.edges.slots edge).next)))
      (+= i 1))
    result))