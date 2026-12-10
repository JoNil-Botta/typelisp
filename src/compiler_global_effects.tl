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
  ;; Monotonic counter incremented by `add-call!`, plus a flat `(caller, callee)`
  ;; edge log populated once any reachability bitset exists. Small increments
  ;; (`<= 512` edges) update bitsets incrementally; larger batches rebuild the
  ;; compact bitset in place from `writers` so unrelated edges are never scanned.
  (call-epoch i64)
  (call-edges words.Vec)
  (writers ids.Map)
  ;; Per-global reachability bitsets (`ceil(nodes / 64)` i64 words per queried
  ;; written global).
  (reach-map ids.Map)
  (reach-arrays (__tl_dyn-array (__tl_dyn-array i64)))
  (reach-synced-epochs (__tl_dyn-array i64))
  (reach-synced-edges (__tl_dyn-array i64))
  (reach-synced-writers (__tl_dyn-array i64))
  ;; Exact shortest-BFS witness arrays, built on demand for positive witnesses
  ;; and full `summary!` queries.
  (summaries ids.Map)
  (summary-arrays (__tl_dyn-array (__tl_dyn-array i64)))
  (summary-epochs (__tl_dyn-array i64))
  (summary-writers (__tl_dyn-array i64))
  (indirect i64))

(define (new [node-count : i64]) : Graph
  (new-with-extra node-count 0))

;; A graph backed by a caller-supplied zeroed `callers` array (length >=
;; `node-count + 1`). Used by collectors reusing scratch storage.
(define (new-with-callers [callers : (__tl_dyn-array i64)] [node-count : i64]) : Graph
  (Graph
    callers
    (words.new)
    (words.with-capacity 8)
    0
    (words.new)
    (ids.with-capacity 0)
    (ids.with-capacity 0)
    (__tl_make-array (__tl_dyn-array i64) 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (ids.with-capacity 0)
    (__tl_make-array (__tl_dyn-array i64) 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    node-count))

;; A graph whose nodes past the indirect node `node-count` are `extra` more
;; union nodes of the caller's own.
(define (new-with-extra [node-count : i64] [extra : i64]) : Graph
  (new-with-callers (__tl_make-array i64 (+ node-count (+ 1 extra))) node-count))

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

(define (add-call! [graph : (&mut graph Graph)] [caller : i64] [callee : i64]) : unit
  (let
    [head : i64 (array-ref graph.callers callee)]
    (when (= head 0) (words.push-ref! (&mut graph.callee-nodes) callee))
    (let
      [next : i64 (link! graph caller head)]
      (set! (array-ref graph.callers callee) next)
      (+= graph.call-epoch 1)
      (when
        (not (ids.is-empty? (& graph.reach-map)))
        (words.push-ref! (&mut graph.call-edges) caller)
        (words.push-ref! (&mut graph.call-edges) callee)))))

(define (add-write!
  [graph : (&mut graph Graph)]
  [function : i64]
  [global : i64]) : unit
  (let
    [head : i64 (ids.get-value-or (& graph.writers) global 0)]
    [next : i64 (link! graph function head)]
    (ids.insert-ref! (&mut graph.writers) global next)))

(define (bitset-words [node-count : i64]) : i64
  (if (<= node-count 0)
    0
    (/ (+ node-count 63) 64)))

(define (bitset-has? [bits : (& bits (__tl_dyn-array i64))] [node : i64]) : bool
  (let
    [word : i64 (shr node 6)]
    (and
      (>= node 0)
      (< word (array-length bits))
      (!= (bit-and (array-ref bits word) (shl 1 (bit-and node 63))) 0))))

(define (bitset-set! [bits : (&mut bits (__tl_dyn-array i64))] [node : i64]) : bool
  (let
    [word : i64 (shr node 6)]
    [mask : i64 (shl 1 (bit-and node 63))]
    [old : i64 (array-ref (deref bits) word)]
    (if (!= (bit-and old mask) 0)
      false
      (begin
        (set! (array-ref (deref bits) word) (bit-or old mask))
        true))))

(define (reach-bitset-bfs!
  [callers : (& callers (__tl_dyn-array i64))]
  [links : (& links words.Vec)]
  [bits : (&mut bits (__tl_dyn-array i64))]
  [queue : (&mut queue words.Vec)]) : unit
  (let
    [index : i64 0]
    (while (< index (words.len queue))
      (let
        [callee : i64 (array-ref queue.slots index)]
        [head : i64 (array-ref callers callee)]
        (while (!= head 0)
          (let
            [word : i64 (* (- head 1) 2)]
            [caller : i64 (array-ref links.slots word)]
            (when (bitset-set! bits caller) (words.push-ref! queue caller))
            (set! head (array-ref links.slots (+ word 1)))))
        (+= index 1)))))

(define (sync-reach-slot! [graph : (&mut graph Graph)] [global : i64]) : i64
  (let
    [cur-epoch : i64 graph.call-epoch]
    [cur-edges : i64 (words.len (& graph.call-edges))]
    [cur-writers : i64 (ids.get-value-or (& graph.writers) global 0)]
    [cached : i64 (ids.get-value-or (& graph.reach-map) global 0)]
    [need-words : i64 (bitset-words (array-length graph.callers))]
    (if (!= cached 0)
      (let
        [slot : i64 (- cached 1)]
        [synced-epoch : i64 (array-ref graph.reach-synced-epochs slot)]
        [synced-edges : i64 (array-ref graph.reach-synced-edges slot)]
        [synced-writers : i64 (array-ref graph.reach-synced-writers slot)]
        (when
          (and (= cur-epoch synced-epoch) (= cur-writers synced-writers))
          (return slot))
        ;; Use incremental edge propagation when at most 512 new call edges
        ;; arrived (`<= 1024` words); otherwise rebuild the compact bitset in
        ;; place from `writers` so giant sweeps never scan unrelated edges.
        (if (or (= cur-epoch synced-epoch) (<= (- cur-edges synced-edges) 1024))
          (begin
            (when
              (< (array-length (array-ref graph.reach-arrays slot)) need-words)
              (let
                [old-words : i64
                  (array-length (array-ref graph.reach-arrays slot))]
                [grown : (__tl_dyn-array i64) (__tl_make-array i64 need-words)]
                (for [i (iterator.range 0 old-words)]
                  (set!
                    (array-ref grown i)
                    (array-ref (array-ref graph.reach-arrays slot) i)))
                (set! (array-ref graph.reach-arrays slot) grown)))
            (let
              [queue : words.Vec (words.new)]
              (when
                (!= cur-writers synced-writers)
                (let
                  [cursor : i64 cur-writers]
                  (while (and (!= cursor 0) (!= cursor synced-writers))
                    (let
                      [word : i64 (* (- cursor 1) 2)]
                      [writer : i64 (array-ref graph.links.slots word)]
                      (when
                        (bitset-set!
                          (&mut (array-ref graph.reach-arrays slot))
                          writer)
                        (words.push-ref! (&mut queue) writer))
                      (set! cursor (array-ref graph.links.slots (+ word 1)))))))
              (when
                (< synced-edges cur-edges)
                (let
                  [edge-idx : i64 synced-edges]
                  (while (< edge-idx cur-edges)
                    (let
                      [caller : i64 (array-ref graph.call-edges.slots edge-idx)]
                      [callee : i64
                        (array-ref graph.call-edges.slots (+ edge-idx 1))]
                      (when
                        (and
                          (bitset-has?
                            (& (array-ref graph.reach-arrays slot))
                            callee)
                          (bitset-set!
                            (&mut (array-ref graph.reach-arrays slot))
                            caller))
                        (words.push-ref! (&mut queue) caller)))
                    (+= edge-idx 2))))
              (when
                (> (words.len (& queue)) 0)
                (reach-bitset-bfs!
                  (& graph.callers)
                  (& graph.links)
                  (&mut (array-ref graph.reach-arrays slot))
                  (&mut queue)))))
          (begin
            (if (<
              (array-length (array-ref graph.reach-arrays slot))
              need-words)
              (set!
                (array-ref graph.reach-arrays slot)
                (__tl_make-array i64 need-words))
              (for [i (iterator.range 0 need-words)]
                (set! (array-ref (array-ref graph.reach-arrays slot) i) 0)))
            (let
              [queue : words.Vec (words.new)]
              [cursor : i64 cur-writers]
              (while (!= cursor 0)
                (let
                  [word : i64 (* (- cursor 1) 2)]
                  [writer : i64 (array-ref graph.links.slots word)]
                  (when
                    (bitset-set!
                      (&mut (array-ref graph.reach-arrays slot))
                      writer)
                    (words.push-ref! (&mut queue) writer))
                  (set! cursor (array-ref graph.links.slots (+ word 1)))))
              (when
                (> (words.len (& queue)) 0)
                (reach-bitset-bfs!
                  (& graph.callers)
                  (& graph.links)
                  (&mut (array-ref graph.reach-arrays slot))
                  (&mut queue))))))
        (set! (array-ref graph.reach-synced-epochs slot) cur-epoch)
        (set! (array-ref graph.reach-synced-edges slot) cur-edges)
        (set! (array-ref graph.reach-synced-writers slot) cur-writers)
        slot)
      (let
        [bits : (__tl_dyn-array i64) (__tl_make-array i64 need-words)]
        [queue : words.Vec (words.new)]
        [cursor : i64 cur-writers]
        (while (!= cursor 0)
          (let
            [word : i64 (* (- cursor 1) 2)]
            [writer : i64 (array-ref graph.links.slots word)]
            (when
              (bitset-set! (&mut bits) writer)
              (words.push-ref! (&mut queue) writer))
            (set! cursor (array-ref graph.links.slots (+ word 1)))))
        (reach-bitset-bfs!
          (& graph.callers)
          (& graph.links)
          (&mut bits)
          (&mut queue))
        (let
          [slot : i64 (array-length graph.reach-arrays)]
          (__tl_array-push! graph.reach-arrays bits)
          (__tl_array-push! graph.reach-synced-epochs cur-epoch)
          (__tl_array-push! graph.reach-synced-edges cur-edges)
          (__tl_array-push! graph.reach-synced-writers cur-writers)
          (ids.insert-ref! (&mut graph.reach-map) global (+ slot 1))
          slot)))))

;; Read-only probe for `reaches!`: returns 0 (unreachable), 1 (reachable), or
;; -1 when the bitset for `global` needs creation or refresh.
(define (reaches-cached [graph : (& graph Graph)] [callee : i64] [global : i64]) : i64
  (when (or (< callee 0) (>= callee (array-length graph.callers))) (return 0))
  (let
    [cur-writers : i64 (ids.get-value-or (& graph.writers) global 0)]
    (when (= cur-writers 0) (return 0))
    (let
      [cached : i64 (ids.get-value-or (& graph.reach-map) global 0)]
      (when (= cached 0) (return -1))
      (let
        [slot : i64 (- cached 1)]
        (if (and
          (= graph.call-epoch (array-ref graph.reach-synced-epochs slot))
          (= cur-writers (array-ref graph.reach-synced-writers slot)))
          (if (bitset-has? (& (array-ref graph.reach-arrays slot)) callee)
            1
            0)
          -1)))))

;; Whether `callee` can reach any direct writer of `global`. Uses incremental
;; per-global reachability bitsets so graph growth never wipes prior work.
(define (reaches! [graph : (&mut graph Graph)] [callee : i64] [global : i64]) : bool
  (when
    (or (< callee 0) (>= callee (array-length graph.callers)))
    (return false))
  (when (= (ids.get-value-or (& graph.writers) global 0) 0) (return false))
  (let
    [slot : i64 (sync-reach-slot! graph global)]
    (bitset-has? (& (array-ref graph.reach-arrays slot)) callee)))

(define (reach-fields!
  [callers : (& callers (__tl_dyn-array i64))]
  [links : (& links words.Vec)]
  [writers : (& writers ids.Map)]
  [global : i64]
  [result : (&mut result (__tl_dyn-array i64))]) : words.Vec
  (let
    [queue : words.Vec (words.new)]
    [cursor : i64 (ids.get-value-or writers global 0)]
    (while (!= cursor 0)
      (let
        [edge : Edge (link-at links (- cursor 1))]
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
          [head : i64 (array-ref callers callee)]
          (while (!= head 0)
            (let
              [edge : Edge (link-at links (- head 1))]
              [caller : i64 edge.node]
              (when
                (= (array-ref (deref result) caller) 0)
                (set! (array-ref (deref result) caller) (+ callee 1))
                (words.push-ref! (&mut queue) caller))
              (set! head edge.next)))
          (+= index 1))))
    queue))

(define (summary-index! [graph : (&mut graph Graph)] [global : i64]) : i64
  (let
    [epoch : i64 graph.call-epoch]
    [cur-writers : i64 (ids.get-value-or (& graph.writers) global 0)]
    [cached : i64 (ids.get-value-or (& graph.summaries) global 0)]
    (if (!= cached 0)
      (let
        [slot : i64 (- cached 1)]
        (when
          (and
            (= (array-ref graph.summary-epochs slot) epoch)
            (= (array-ref graph.summary-writers slot) cur-writers))
          (return slot))
        (let
          [len : i64 (array-length graph.callers)]
          (if (= (array-length (array-ref graph.summary-arrays slot)) len)
            (for [i (iterator.range 0 len)]
              (set! (array-ref (array-ref graph.summary-arrays slot) i) 0))
            (set!
              (array-ref graph.summary-arrays slot)
              (__tl_make-array i64 len)))
          (reach-fields!
            (& graph.callers)
            (& graph.links)
            (& graph.writers)
            global
            (&mut (array-ref graph.summary-arrays slot)))
          (set! (array-ref graph.summary-epochs slot) epoch)
          (set! (array-ref graph.summary-writers slot) cur-writers)
          slot))
      (let
        [result : (__tl_dyn-array i64)
          (__tl_make-array i64 (array-length graph.callers))]
        (reach-fields!
          (& graph.callers)
          (& graph.links)
          (& graph.writers)
          global
          (&mut result))
        (let
          [slot : i64 (array-length graph.summary-arrays)]
          (__tl_array-push! graph.summary-arrays result)
          (__tl_array-push! graph.summary-epochs epoch)
          (__tl_array-push! graph.summary-writers cur-writers)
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
  (reach-fields!
    (& graph.callers)
    (& graph.links)
    (& graph.writers)
    global
    result))

(define (summary! [graph : (&mut graph Graph)] [global : i64]) : (__tl_dyn-array
    i64)
  (let
    [slot : i64 (summary-index! graph global)]
    (unsafe
      (ptr-read (ptr-offset (__tl_array-data graph.summary-arrays) slot)))))

(define (witness! [graph : (&mut graph Graph)] [callee : i64] [global : i64]) : words.Vec
  (unless (reaches! graph callee global) (return (words.new)))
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
            (reaches! graph start (words.get keys i 0))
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
    (when (reaches! graph (+ start-base i) marker-key) (return true)))
  false)