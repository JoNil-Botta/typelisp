;; Global-write reachability over the checked program's call graph.
(import stdlib.vector)
(import stdlib.hashmap)
(import stdlib.iterator)
(import (hashmap.hashmap i64 i64) as ids)

;; Graph storage uses only construction, indexed reads and append.
(import (vector.vector i64 core) as words)

(defstruct Edge
  (node i64)
  (next i64))

(defstruct Graph
  ;; Reverse call edges let one query propagate a global's writers to every
  ;; caller. Cached witness successors always decrease the propagation depth,
  ;; including inside recursive SCCs; absence is published only at fixpoint.
  (callers (__tl_dyn-array i64))
  ;; Every nonempty reverse adjacency occurs once in this sparse index.
  (callee-nodes words.Vec)
  (links words.Vec)
  (writers ids.Map)
  (summaries ids.Map)
  ;; The first `summary-count` arrays are current. A forgotten one is reused
  ;; once the nodes its walk set (`summary-nodes`) are zeroed again.
  (summary-arrays (__tl_dyn-array (__tl_dyn-array i64)))
  (summary-nodes (__tl_dyn-array words.Vec))
  (summary-count i64)
  (indirect i64))

(define (new [node-count : i64]) : Graph
  (new-with-extra node-count 0))

;; A graph whose nodes past the indirect node `node-count` are `extra` more
;; union nodes of the caller's own.
(define (new-with-extra [node-count : i64] [extra : i64]) : Graph
  (Graph
    (__tl_make-array i64 (+ node-count (+ 1 extra)))
    (words.new)
    (words.with-capacity 8)
    (ids.with-capacity 0)
    (ids.with-capacity 0)
    (__tl_make-array (__tl_dyn-array i64) 0)
    (__tl_make-array words.Vec 0)
    0
    node-count))

;; An arena-store graph may discover another synthetic node during collection.
(define (reserve-node! [graph : (&mut graph Graph)] [node : i64]) : unit
  (let
    [old-size : i64 (array-length graph.callers)]
    (when
      (>= node old-size)
      (let
        [size : i64
          (if (>= node (* 2 old-size))
            (+ node 1)
            (* 2 old-size))]
        [grown : (__tl_dyn-array i64) (__tl_make-array i64 size)]
        (for [index (iterator.range 0 old-size)]
          (set! (array-ref grown index) (array-ref graph.callers index)))
        (set! graph.callers grown)))))

;; Retained edges never point into the source collector's scratch arena.
(define (append! [out : (&mut out Graph)] [source : (& source Graph)]) : unit
  (append-except! out source -1))

;; `append!` without the call edges into node `skip`.
(define (append-except!
  [out : (&mut out Graph)]
  [source : (& source Graph)]
  [skip : i64]) : unit
  (when (= (words.len (& source.links)) 0) (return unit))
  (for [index (iterator.range 0 (words.len (& source.callee-nodes)))]
    (let
      [callee : i64 (words.get (& source.callee-nodes) index 0)]
      [head : i64
        (if (= callee skip)
          0
          (array-ref source.callers callee))]
      (while (!= head 0)
        (let
          [edge : Edge (link-at (& source.links) (- head 1))]
          (add-call! out edge.node callee)
          (set! head edge.next)))))
  (for [index (iterator.range 0 (ids.capacity (& source.writers)))]
    (match (ids.entry-at (& source.writers) index)
      [(EntrySome global head)
        (while (!= head 0)
          (let
            [edge : Edge (link-at (& source.links) (- head 1))]
            (add-write! out edge.node global)
            (set! head edge.next)))]
      [_ unit])))

;; Link handles are one-based logical indices; storage holds two full-width
;; words per link. Bounds are checked before doubling an arbitrary index.
(define (link-at [links : (& links words.Vec)] [index : i64]) : Edge
  (if (or (< index 0) (>= index (/ (words.len links) 2)))
    (Edge 0 0)
    (let
      [word : i64 (* index 2)]
      (Edge (words.get links word 0) (words.get links (+ word 1) 0)))))

(define (link! [graph : (&mut graph Graph)] [node : i64] [next : i64]) : i64
  (words.push-ref! (&mut graph.links) node)
  (words.push-ref! (&mut graph.links) next)
  (/ (words.len (& graph.links)) 2))

;; A new edge may change every summary.
(define (forget-summaries! [graph : (&mut graph Graph)]) : unit
  (unless
    (ids.is-empty? (& graph.summaries))
    (ids.clear-ref! (&mut graph.summaries))
    (set! graph.summary-count 0)))

(define (add-call! [graph : (&mut graph Graph)] [caller : i64] [callee : i64]) : unit
  (forget-summaries! graph)
  (let
    [head : i64 (array-ref graph.callers callee)]
    (when (= head 0) (words.push-ref! (&mut graph.callee-nodes) callee))
    (let
      [next : i64 (link! graph caller head)]
      (set! (array-ref graph.callers callee) next))))

(define (add-write!
  [graph : (&mut graph Graph)]
  [function : i64]
  [global : i64]) : unit
  (forget-summaries! graph)
  (let
    [head : i64 (ids.get-value-or (& graph.writers) global 0)]
    [next : i64 (link! graph function head)]
    (ids.insert-ref! (&mut graph.writers) global next)))

(define (summary-index! [graph : (&mut graph Graph)] [global : i64]) : i64
  (let
    [cached : i64 (ids.get-value-or (& graph.summaries) global 0)]
    (if (!= cached 0)
      (- cached 1)
      (let
        [slot : i64 graph.summary-count]
        [spare? : bool
          (and
            (< slot (array-length graph.summary-arrays))
            (=
              (array-length (array-ref graph.summary-arrays slot))
              (array-length graph.callers)))]
        [result : (__tl_dyn-array i64)
          (if spare?
            (replace!
              (array-ref graph.summary-arrays slot)
              (__tl_make-array i64 0))
            (__tl_make-array i64 (array-length graph.callers)))]
        (when
          spare?
          (let
            [stale : (& graph words.Vec)
              (& (array-ref graph.summary-nodes slot))]
            (for [at (iterator.range 0 (words.len stale))]
              (set! (array-ref result (words.get stale at 0)) 0))))
        (let
          [nodes : words.Vec (reach! graph global (&mut result))]
          (if (< slot (array-length graph.summary-arrays))
            (begin
              (set! (array-ref graph.summary-arrays slot) result)
              (set! (array-ref graph.summary-nodes slot) nodes))
            (begin
              (__tl_array-push! graph.summary-arrays result)
              (__tl_array-push! graph.summary-nodes nodes)))
          (set! graph.summary-count (+ slot 1))
          (ids.insert-ref! (&mut graph.summaries) global (+ slot 1))
          slot)))))

;; Set in `result` the witness successor of every node reaching `global` (-1
;; at a direct writer) and return those nodes. A node already set is taken as
;; reached and not followed. A caller reusing `result` zeroes the returned
;; nodes again, so a walk costs what it reaches, not the graph's size.
(define (reach!
  [graph : (& graph Graph)]
  [global : i64]
  [result : (&mut result (__tl_dyn-array i64))]) : words.Vec
  (let
    [queue : words.Vec (words.new)]
    [cursor : i64 (ids.get-value-or (& graph.writers) global 0)]
    (while (!= cursor 0)
      (let
        [edge : Edge (link-at (& graph.links) (- cursor 1))]
        [node : i64 edge.node]
        (when
          (= (array-ref (deref result) node) 0)
          ;; -1 ends the witness at a direct writer.
          (set! (array-ref (deref result) node) -1)
          (words.push-ref! (&mut queue) node))
        (set! cursor edge.next)))
    (let
      [index : i64 0]
      (while (< index (words.len (& queue)))
        (let
          [callee : i64 (words.get (& queue) index 0)]
          [head : i64 (array-ref graph.callers callee)]
          (while (!= head 0)
            (let
              [edge : Edge (link-at (& graph.links) (- head 1))]
              [caller : i64 edge.node]
              (when
                (= (array-ref (deref result) caller) 0)
                (set! (array-ref (deref result) caller) (+ callee 1))
                (words.push-ref! (&mut queue) caller))
              (set! head edge.next)))
          (+= index 1))))
    queue))

;; A copy the caller may keep: `summary-index!` reuses a forgotten array.
(define (summary! [graph : (&mut graph Graph)] [global : i64]) : (__tl_dyn-array
    i64)
  (let
    [slot : i64 (summary-index! graph global)]
    [out : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length graph.callers))]
    [nodes : (& graph words.Vec) (& (array-ref graph.summary-nodes slot))]
    (for [at (iterator.range 0 (words.len nodes))]
      (let
        [node : i64 (words.get nodes at 0)]
        (set!
          (array-ref out node)
          (array-ref (array-ref graph.summary-arrays slot) node))))
    out))

(define (witness! [graph : (&mut graph Graph)] [callee : i64] [global : i64]) : words.Vec
  ;; No call path can write a global without a direct writer. Recheck this
  ;; sparse index on every query so adding a writer still invalidates absence.
  (when
    (= (ids.get-value-or (& graph.writers) global 0) 0)
    (return (words.new)))
  (let
    [slot : i64 (summary-index! graph global)]
    [path : words.Vec (words.new)]
    [node : i64 callee]
    (while (and
      (>= node 0)
      (!= (array-ref (array-ref graph.summary-arrays slot) node) 0))
      (words.push-ref! (&mut path) node)
      (set! node (- (array-ref (array-ref graph.summary-arrays slot) node) 1)))
    path))

;; Whether `node` itself writes `key`, not only through a call.
(define (direct-writer? [graph : (& graph Graph)] [node : i64] [key : i64]) : bool
  (let
    [cursor : i64 (ids.get-value-or (& graph.writers) key 0)]
    [found : bool false]
    (while (and (not found) (!= cursor 0))
      (let
        [edge : Edge (link-at (& graph.links) (- cursor 1))]
        (when (= edge.node node) (set! found true))
        (set! cursor edge.next)))
    found))

;; Whether any function writes `key`.
(define (written? [graph : (& graph Graph)] [key : i64]) : bool
  (!= (ids.get-value-or (& graph.writers) key 0) 0))

;; Every key that has at least one direct writer in `graph`.
(define (written-keys [graph : (& graph Graph)]) : words.Vec
  (let
    [out : words.Vec (words.new)]
    (for [index (iterator.range 0 (ids.capacity (& graph.writers)))]
      (match (ids.entry-at (& graph.writers) index)
        [(EntrySome key head)
          (when (!= head 0) (words.push-ref! (&mut out) key))]
        [_ unit]))
    out))

;; Register a signature-bucket union node between `indirect` and `wild`.
(define (reserve-bucket! [graph : (&mut graph Graph)] [node : i64] [wild : i64]) : unit
  (reserve-node! graph node)
  (add-call! graph graph.indirect node)
  (add-call! graph node wild))

;; Deterministic index into `keys` of the first reachable entry from `start`
;; (smallest `globals[i]`, breaking ties by smallest `kinds[i]`), or -1.
(define (first-reachable-index!
  [graph : (&mut graph Graph)]
  [start : i64]
  [keys : (& keys words.Vec)]
  [globals : (& globals words.Vec)]
  [kinds : (& kinds words.Vec)]) : i64
  (let
    [best : i64 -1]
    [best-global : i64 -1]
    [best-kind : i64 0]
    (for [i (iterator.range 0 (words.len keys))]
      (let
        [g : i64 (words.get globals i 0)]
        [k : i64 (words.get kinds i 0)]
        (when
          (or
            (< best 0)
            (< g best-global)
            (and (= g best-global) (< k best-kind)))
          (when
            (> (words.len (& (witness! graph start (words.get keys i 0)))) 0)
            (set! best i)
            (set! best-global g)
            (set! best-kind k)))))
    best))

;; Whether any root in `[start-base, start-base + start-count)` reaches `node`
;; via a fresh synthetic `marker-key`.
(define (any-reaches-marker!
  [graph : (&mut graph Graph)]
  [start-base : i64]
  [start-count : i64]
  [node : i64]
  [marker-key : i64]) : bool
  (add-write! graph node marker-key)
  (for [i (iterator.range 0 start-count)]
    (when
      (> (words.len (& (witness! graph (+ start-base i) marker-key))) 0)
      (return true)))
  false)