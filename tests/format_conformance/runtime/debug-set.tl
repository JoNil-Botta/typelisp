;; Generated Set Debug orders elements by their rendered bytes in the active
;; mode, so insertion and removal history never changes the output. Rust leaves
;; HashSet order unspecified; these inputs render in BTreeSet order.
(import stdlib.format)
(import stdlib.io)
(import stdlib.set)
(import (set.set i64) as int-set)
(import (set.set String) as text-set)

(define (main) : unit
  (let
    [ints : int-set.Set (int-set.with-capacity 4)]
    [churned : int-set.Set (int-set.with-capacity 4)]
    [texts : text-set.Set (text-set.with-capacity 4)]
    [empty : int-set.Set (int-set.new)]
    (int-set.insert! ints 9)
    (int-set.insert! ints 5)
    (int-set.insert! churned 5)
    (int-set.insert! churned 1)
    (int-set.insert! churned 9)
    (int-set.remove! churned 1)
    (text-set.insert! texts "i")
    (text-set.insert! texts "a")
    (text-set.insert! texts "e")
    (io.println
      "{}"
      (format.format
        "{0:?}|{1:?}|{0:x?}|{0:X?}|{2:?}|{3:?}|{3:#?}\n{0:#?}"
        ints
        churned
        texts
        empty))))