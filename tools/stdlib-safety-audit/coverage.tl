(import cost)
(import table)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as index)
(import (vector.vector String) as strings)

(define (module-key [target : (& target str)] [path : (& path str)]) : String
  (cat.str-cat (string.copy target) "\t" (string.copy path)))

(define (module-count
  [counts : (& counts index.Map)]
  [target : (& target str)]
  [path : (& path str)]) : i64
  (let
    [key (module-key target path)]
    (index.lookup-value-or (index.get-borrowed counts (& key)) 0)))

(define (main) : i64
  (unless
    (= (io.arg-count) 3)
    (io.panic "usage: coverage SOURCE-PATHS DECLARATIONS"))
  (cost.start! 65536)
  (let
    [paths (table.lines (io.arg 1))]
    [declarations (table.lines (io.arg 2))]
    [counts (index.with-capacity 256)]
    [missing? : bool false]
    ;; The driver deduplicates (target, path, owner, generator) across roots.
    (for [line (& declarations)]
      (cost.charge!)
      (let
        [fields (table.fields (& line))]
        (unless
          (and
            (= (strings.len (& fields)) 11)
            (string.eq (strings.get (& fields) 1 "") "decl"))
          (io.panic "proof-ledger: invalid coverage declaration"))
        (when
          (string.eq (strings.get (& fields) 8 "") "-")
          (let
            [key
              (module-key
                (& (strings.get (& fields) 0 ""))
                (& (strings.get (& fields) 4 "")))]
            [count
              (index.lookup-value-or (index.get-borrowed (& counts) (& key)) 0)]
            (index.insert-ref! (&mut counts) key (+ count 1))))))
    (for [path (& paths)]
      (cost.charge!)
      (let
        [linux (module-count (& counts) "linux" (& path))]
        [windows (module-count (& counts) "windows" (& path))]
        (when
          (and (= linux 0) (= windows 0))
          (io.eprint
            "proof-ledger: no checked source declaration for {}\n"
            path)
          (set! missing? true))
        (io.print
          "module\t{}\t{}\t{}\t{}\t{}\n"
          path
          (module-count (& counts) "baseline-linux" (& path))
          (module-count (& counts) "baseline-windows" (& path))
          linux
          windows)))
    (when missing? (return 1))
    (cost.report "coverage" (* 96 1048576))
    0))