;; Join by the public-language manifest ID only. A missing classification stays
;; visible for both direct and transitive observations.
(import cost)
(import table)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as index)
(import (vector.vector String) as strings)

(define (main) : i64
  (cost.start! 65536)
  (unless (= (io.arg-count) 3) (io.panic "usage: policy GRAPH POLICY"))
  (let
    [p (table.lines (io.arg 2))]
    [facts (table.lines (io.arg 1))]
    [ids (index.with-capacity 128)]
    [safety-by-row (strings.new)]
    [header (strings.get (& p) 0 "")]
    [columns (table.fields (& header))]
    [slots (index.with-capacity 32)]
    (for [i (iterator.range 0 (strings.len (& columns)))]
      (cost.charge!)
      (let
        [name (strings.get (& columns) i "")]
        (when
          (or (string.eq (& name) "") (>= (table.lookup (& slots) (& name)) 0))
          (io.panic "proof-ledger: invalid policy header"))
        (index.insert-ref! (&mut slots) name i)))
    (let
      [id-col (table.lookup (& slots) "id")]
      [safety-col (table.lookup (& slots) "safety")]
      (when
        (or
          (< id-col 0)
          (< safety-col 0)
          (< (table.lookup (& slots) "ordinary_source") 0)
          (< (table.lookup (& slots) "availability") 0)
          (< (table.lookup (& slots) "owner") 0))
        (io.panic "proof-ledger: missing authority column"))
      (io.print "authority-columns\t{}\n" header)
      ;; Keep the validated safety field at its authority row index.
      (strings.push-ref! (&mut safety-by-row) "")
      (for [i (iterator.range 1 (strings.len (& p)))]
        (cost.charge!)
        (let
          [line (strings.get (& p) i "")]
          [fields (table.fields (& line))]
          [id (strings.get (& fields) id-col "")]
          [safety (strings.get (& fields) safety-col "")]
          (unless
            (and
              (= (strings.len (& fields)) (strings.len (& columns)))
              (< (table.lookup (& ids) (& id)) 0)
              (or
                (string.eq (& safety) "unsafe")
                (string.eq (& safety) "safe")
                (string.eq (& safety) "conditional")
                (string.eq (& safety) "unassessed")))
            (io.eprint "invalid policy row {}\n" id)
            (return 1))
          (index.insert-ref! (&mut ids) id i)
          (strings.push-ref! (&mut safety-by-row) safety)))
      (for [i (iterator.range 0 (strings.len (& facts)))]
        (cost.charge!)
        (let
          [line (strings.get (& facts) i "")]
          [fields (table.fields (& line))]
          [kind (strings.get (& fields) 0 "")]
          (when
            (or
              (string.eq (& kind) "reaches-operation")
              (string.eq (& kind) "operation"))
            (let
              [id (strings.get (& fields) 2 "")]
              [hit (table.lookup (& ids) (& id))]
              (if (< hit 0)
                (io.print "missing-policy\t{}\n" line)
                (let
                  [row (strings.get (& p) hit "")]
                  (io.print "authority\t{}\n" row)
                  (io.print
                    "{}\t{}\n"
                    line
                    (strings.get (& safety-by-row) hit ""))))))))
      (cost.report "policy" (* 96 1048576))
      0)))