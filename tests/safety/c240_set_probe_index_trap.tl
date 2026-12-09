;; #10946: a public set probe given an index past the slot table traps on the checked slot read.
(import stdlib.set)
(import (set.set i64) as iset)

(define (main) : i64
  (let
    [s : iset.Set (iset.new)]
    (match (iset.probe-from (& s) 100000000 7 7 100000000 0 -1)
      [(iset.Probe.Found _) 1]
      [(iset.Probe.Absent _) 2]
      [iset.Probe.Full 3])))