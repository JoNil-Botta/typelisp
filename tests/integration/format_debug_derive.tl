(import stdlib.debug)
(import stdlib.format)
(import stdlib.string)
(import stdlib.option)
(import stdlib.result)
(import (stdlib.option.option i64) as opt)
(import (stdlib.result.result i64 String) as res)

(defenum Tree
  (Nil)
  (Leaf i64)
  (Branch i64 (Box Tree) (Box Tree)))

(defstruct Aggregate
  (arr (Array i64 2))
  (pair (Tuple i64 bool))
  (label String)
  (boxed (Box i64))
  (option opt.Option)
  (result res.Result)
  (tree Tree))

(import (stdlib.debug.derive Aggregate) as first)
(import (stdlib.debug.derive Aggregate) as again)

(define (main) : i64
  (let
    [a
      (Aggregate
        (array 10 11)
        (tuple 12 true)
        "str"
        (box 13)
        (opt.Some 14)
        (res.Err "err")
        (Tree.Branch 15 (box Tree.Nil) (box (Tree.Leaf 16))))]
    (if (and
      (string.eq
        (format.format "{:?}" a)
        "Aggregate { arr: [10, 11], pair: (12, true), label: \"str\", boxed: 13, option: Some(14), result: Err(\"err\"), tree: Branch(15, Nil, Leaf(16)) }")
      (string.eq
        (format.format "{:#?}" a)
        "Aggregate {\n    arr: [\n        10,\n        11,\n    ],\n    pair: (\n        12,\n        true,\n    ),\n    label: \"str\",\n    boxed: 13,\n    option: Some(\n        14,\n    ),\n    result: Err(\n        \"err\",\n    ),\n    tree: Branch(\n        15,\n        Nil,\n        Leaf(\n            16,\n        ),\n    ),\n}")
      (string.eq
        (format.format "{:X?}" a)
        "Aggregate { arr: [A, B], pair: (C, true), label: \"str\", boxed: D, option: Some(E), result: Err(\"err\"), tree: Branch(F, Nil, Leaf(10)) }")
      (string.eq
        (format.format "{:x?}" a)
        "Aggregate { arr: [a, b], pair: (c, true), label: \"str\", boxed: d, option: Some(e), result: Err(\"err\"), tree: Branch(f, Nil, Leaf(10)) }"))
      42
      1)))