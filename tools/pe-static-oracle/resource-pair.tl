;; Build this reader at O2 independently of the compiler running the gate.
;; The first ID's payload must survive the second hidden-result call.
(import linker_pe_manifest as manifest)
(import linker_pe_resources as resources)
(import stdlib.byte_le as le)
(import stdlib.vector)
(import (vector.vector resources.Leaf core) as leaves)

(define (main) : i64
  (let
    [bytes (manifest.res (& (manifest.default)) false)]
    [ls (leaves.new)]
    [work : i64 0]
    ;; RCDATA 7, language 2057. Both IDs differ from the built-in manifest.
    (le.set-u16! (&mut bytes) 42 10)
    (le.set-u16! (&mut bytes) 46 7)
    (le.set-u16! (&mut bytes) 54 2057)
    (match (resources.res! (& bytes) (&mut ls) (&mut work) 1)
      [(Err _) 1]
      [(Ok)
        (if (and
          (= ls.len 1)
          (= (array-ref ls.slots 0).type.number 10)
          (= (array-ref ls.slots 0).name.number 7)
          (= (array-ref ls.slots 0).language 2057))
          0
          2)])))