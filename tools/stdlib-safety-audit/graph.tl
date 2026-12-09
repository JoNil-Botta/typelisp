;; Canonically sorted compiler events enter here. Keep direct adjacency only.
(import cost)
(import table)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as index)
(import (vector.vector String) as strings)
(import (vector.vector i64 core) as ints)

(define max-nodes : i64
  6144)
(define max-events : i64
  65536)

(defstruct Graph
  (ids index.Map)
  (names strings.Vec)
  (out (__tl_dyn-array ints.Vec))
  (incoming (__tl_dyn-array ints.Vec))
  (observations (__tl_dyn-array strings.Vec))
  (gap (__tl_dyn-array bool))
  (unsafe-decl (__tl_dyn-array bool)))

(define (node [graph : (& graph Graph)] [key : (& key str)]) : i64
  (let
    [id (table.lookup (& graph.ids) key)]
    (when
      (< id 0)
      (io.eprint "missing checked declaration {}\n" key)
      (io.panic "proof-ledger: dangling edge"))
    id))

(define (load-events [lines : (& lines strings.Vec)]) : Graph
  (let
    [ids (index.with-capacity 256)]
    [names (strings.new)]
    [n (strings.len lines)]
    (when (> n max-events) (io.panic "proof-ledger: event cap exceeded"))
    ;; Split only declaration rows here; the second pass splits every row.
    (for [line (strings.view lines)]
      (when
        (or
          (string.eq line "decl")
          (string.is-string-prefix-at line "decl\t" 0))
        (let
          [fields (table.fields line)]
          [name (strings.get (& fields) 1 "")]
          [id (strings.len (& names))]
          (when
            (or
              (!= (strings.len (& fields)) 10)
              (>= id max-nodes)
              (>= (table.lookup (& ids) (& name)) 0))
            (io.eprint "invalid declaration {}\n" line)
            (io.panic "proof-ledger: declaration schema or cap"))
          (index.insert-ref! (&mut ids) (string.copy (& name)) id)
          (strings.push-ref! (&mut names) name))))
    (let
      [count (strings.len (& names))]
      [calls : i64 0]
      [operations : i64 0]
      (when (= count 0) (io.panic "proof-ledger: missing declarations"))
      (let
        [g
          (Graph
            ids
            names
            (__tl_make-array ints.Vec count)
            (__tl_make-array ints.Vec count)
            (__tl_make-array strings.Vec count)
            (__tl_make-array bool count)
            (__tl_make-array bool count))]
        (for [i (iterator.range 0 count)]
          (set! (array-ref g.out i) (ints.new))
          (set! (array-ref g.incoming i) (ints.new))
          (set! (array-ref g.observations i) (strings.new)))
        (for [line (strings.view lines)]
          (let
            [f (table.fields line)]
            [kind (strings.get (& f) 0 "")]
            [name (strings.get (& f) 1 "")]
            [id (node (& g) (& name))]
            [value (strings.get (& f) 2 "")]
            (when
              (and (not (string.eq (& kind) "decl")) (!= (strings.len (& f)) 3))
              (io.panic "proof-ledger: invalid event width"))
            (cond
              [(string.eq (& kind) "call")
                (let
                  [dest (node (& g) (& value))]
                  (+= calls 1)
                  (when
                    (> calls 10240)
                    (io.panic "proof-ledger: resolved edge cap exceeded"))
                  (ints.push-ref! (&mut (array-ref g.out id)) dest)
                  (ints.push-ref! (&mut (array-ref g.incoming dest)) id))]
              [(string.eq (& kind) "operation")
                (+= operations 1)
                (when
                  (> operations 16384)
                  (io.panic "proof-ledger: operation edge cap exceeded"))
                (strings.push-ref! (&mut (array-ref g.observations id)) value)]
              [(string.eq (& kind) "unresolved-call")
                (set! (array-ref g.gap id) true)]
              [(string.eq (& kind) "extern-link") unit]
              [(string.eq (& kind) "decl")
                (set!
                  (array-ref g.unsafe-decl id)
                  (string.eq (strings.get (& f) 6 "") "unsafe"))]
              [else (io.panic "proof-ledger: unknown event")])))
        g))))

;; The intersection of forward and backward reachability is exactly one SCC.
;; A work cap bounds the repeated traversals. Reuse two visit arrays and one
;; stack for the entire snapshot, including cyclic and disconnected programs.
(define (visit!
  [edges : (& edges (__tl_dyn-array ints.Vec))]
  [root : i64]
  [seen : (&mut seen (__tl_dyn-array i64))]
  [stack : (&mut stack (__tl_dyn-array i64))]) : unit
  (let
    [top : i64 1]
    [mark (+ root 1)]
    (set! (array-ref stack 0) root)
    (set! (array-ref seen root) mark)
    (while (> top 0)
      (-= top 1)
      (let
        [v (array-ref stack top)]
        (for [j (iterator.range 0 (ints.len (& (array-ref edges v))))]
          (let
            [w (ints.get (& (array-ref edges v)) j -1)]
            (cost.charge!)
            (when
              (!= (array-ref seen w) mark)
              (set! (array-ref seen w) mark)
              (set! (array-ref stack top) w)
              (+= top 1))))))))

(define (publish [g : (& g Graph)]) : unit
  (let
    [n (strings.len (& g.names))]
    [forward (__tl_make-array i64 n)]
    [backward (__tl_make-array i64 n)]
    [stack (__tl_make-array i64 n)]
    (for [root (iterator.range 0 n)]
      (let
        [mark (+ root 1)]
        [component root]
        [gap false]
        [unsafe-path false]
        [owner (strings.get (& g.names) root "")]
        (visit! (& g.out) root (&mut forward) (&mut stack))
        (visit! (& g.incoming) root (&mut backward) (&mut stack))
        (for [v (iterator.range 0 n)]
          (cost.charge!)
          (when
            (= (array-ref forward v) mark)
            (when
              (and (= (array-ref backward v) mark) (< v component))
              (set! component v))
            (when (array-ref g.unsafe-decl v) (set! unsafe-path true))
            (when (array-ref g.gap v) (set! gap true))
            (for [j
              (iterator.range 0 (strings.len (& (array-ref g.observations v))))]
              (cost.charge!)
              (io.print
                "reaches-operation\t{}\t{}\n"
                owner
                (strings.get (& (array-ref g.observations v)) j "")))))
        (io.print "scc\t{}\t{}\n" owner (strings.get (& g.names) component ""))
        (when
          unsafe-path
          (io.print "unsafe-declaration-path\t{}\tpresent\n" owner))
        (when gap (io.print "blocked-call-closure\t{}\tunknown\n" owner))))))

(define (main) : i64
  (cost.start! 32000000)
  (unless (= (io.arg-count) 2) (io.panic "usage: graph SORTED-EVENTS"))
  (let
    [lines (table.lines (io.arg 1))]
    [graph (load-events (& lines))]
    (publish (& graph))
    ;; The largest coverage graph allocates 24.6 MB on main before HTTPS.
    ;; Once the net.http groups reach TLS, x509 and crypto through
    ;; http_connector it allocates 55.8 MB on Linux and 76.6 MB on hosted
    ;; Windows CI; 96 MiB leaves about 25% headroom over the Windows peak.
    (cost.report "graph" (* 96 1048576))
    0))