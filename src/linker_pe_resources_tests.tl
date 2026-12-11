;; The Windows resource readers, merge and serializer over checked-in llvm-rc
;; and llvm-cvtres inputs (`tests/fixtures/pe-resources`) and crafted trees.
(import linker_gc_core as gc)
(import linker_pe_imports as imp)
(import linker_pe_input as input)
(import linker_pe_resolve as resolve)
(import linker_pe_resources as resources)
(import linker_static_graph as graph)
(import stdlib.byte_le as le)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector resources.Leaf core) as leaves)

(include-bin app-res "../tests/fixtures/pe-resources/app.res.in")

(include-bin tree-res "../tests/fixtures/pe-resources/tree.res.in")

(include-bin tree-obj "../tests/fixtures/pe-resources/tree.obj.in")

(define (owned [data : (& d (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (array-length data))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref out i) (array-ref data i)))
    out))

(define (none) : (__tl_dyn-array u8)
  (__tl_make-array u8 0))

(define (base-graph) : graph.Graph
  (let
    [g (graph.new)]
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (graph.discard! (&mut g) 0 (gc.NotAllocated))
    g))

(define (mark! [g : (&mut graph.Graph)]) : unit
  (match (graph.mark! g)
    [(Ok) unit]
    [(Err why) (test.assert-true false why)]))

;; `a.res` and `b.res` when non-empty, then `object` as the primary input.
(define (inputs
  [a : (__tl_dyn-array u8)]
  [b : (__tl_dyn-array u8)]
  [object : (__tl_dyn-array u8)]) : graph.Graph
  (let
    [g (base-graph)]
    [libs (resolve.new)]
    [inspect (resolve.inspection false)]
    (when (> (array-length a) 0) (resources.admit-res! (&mut g) "dir/a.res" a))
    (when (> (array-length b) 0) (resources.admit-res! (&mut g) "dir/b.res" b))
    (when
      (> (array-length object) 0)
      (match (resolve.admit!
        (&mut g)
        (&mut libs.policy)
        (&mut inspect)
        (input.primary)
        object)
        [(Ok) unit]
        [(Err why) (test.assert-true false why)]))
    (mark! (&mut g))
    g))

(define (merged [g : (&mut graph.Graph)]) : String
  (match (resources.merge! g)
    [(Ok) ""]
    [(Err why) why]))

;; The merged `.rsrc` bytes; its data entries still hold section offsets.
(define (output [g : (&mut g graph.Graph)]) : (__tl_dyn-array u8)
  (test.assert-string-eq (merged g) "" "merge")
  (let
    [s : (& g graph.LinkSection)
      (& (array-ref g.sections.slots (- g.sections.len 1)))]
    (test.assert-string-eq (string.copy (& s.name)) ".rsrc" "merged section")
    (test.assert-true (= s.class input.resource) "merged class")
    (owned (& s.bytes))))

(define (same-bytes?
  [a : (& (__tl_dyn-array u8))]
  [b : (& (__tl_dyn-array u8))]) : bool
  (and
    (= (array-length a) (array-length b))
    (all? [i (iterator.range 0 (array-length a))]
      (= (array-ref a i) (array-ref b i)))))

(test
  pe-resources-merge-inputs
  (let
    [g (inputs (owned (& app-res)) (none) (owned (& tree-obj)))]
    [tree (output (&mut g))]
    [split
      (output (&mut (inputs (owned (& app-res)) (owned (& tree-res)) (none))))]
    [reversed
      (output (&mut (inputs (owned (& tree-res)) (owned (& app-res)) (none))))]
    ;; Named types ASM and CUSTOM; IDs 3, 6, 10, 14, 16 and 24.
    (test.assert-true (= (le.read-u16 (& tree) 12) 2) "named types")
    (test.assert-true (= (le.read-u16 (& tree) 14) 6) "ID types")
    (test.assert-string-eq
      (resources.image-fault (& tree) 0 0 (array-length tree))
      ""
      "merged tree reads back")
    (test.assert-true (same-bytes? (& tree) (& split)) "tree object as .res")
    (test.assert-true (same-bytes? (& tree) (& reversed)) "input order")
    (for [i (iterator.range 1 4)]
      (test.assert-true
        (or
          (!= (array-ref g.sections.slots i).class input.resource)
          (= (gc.reason (& g.gc) (graph.node g i)) gc.merged-id))
        "inputs retired into the merged section"))))

(test
  pe-resources-duplicates
  (test.assert-string-eq
    (merged
      (&mut
        (inputs (owned (& tree-res)) (owned (& tree-res)) (owned (& tree-obj)))))
    "duplicate resource \"ASM\"/5/1033 in a.res: \".res\" at +0x20; b.res: \".res\" at +0x20; primary object: \".rsrc$01\" at +0x80"
    "every source of a duplicate"))

(define (res-fault [bytes : (& (__tl_dyn-array u8))]) : String
  (let
    [ls (leaves.new)]
    [work : i64 0]
    (match (resources.res! bytes (&mut ls) (&mut work) 1)
      [(Ok) ""]
      [(Err f) (format.format "+{:#x}: {}" f.at (string.copy (& f.why)))])))

(define (res-count [bytes : (& (__tl_dyn-array u8))]) : i64
  (let
    [ls (leaves.new)]
    [work : i64 0]
    (match (resources.res! bytes (&mut ls) (&mut work) 1)
      [(Ok) ls.len]
      [(Err _) -1])))

(define (prefix [data : (& d (__tl_dyn-array u8))] [n : i64]) : (__tl_dyn-array
    u8)
  (let
    [out (__tl_make-array u8 n)]
    (for [i (iterator.range 0 n)]
      (set! (array-ref out i) (array-ref data i)))
    out))

;; Truncation inside any record fails. A cut at a record boundary reads with
;; fewer resources; only the last record's padding may go.
(test
  pe-resources-res-truncation
  (let
    [n (array-length app-res)]
    [failed : i64 0]
    (test.assert-true
      (= (res-count (& (owned (& app-res)))) 8)
      "eight resources")
    (for [cut (iterator.range 0 n)]
      (let
        [count (res-count (& (prefix (& app-res) cut)))]
        (if (< count 0)
          (+= failed 1)
          (test.assert-true
            (or (< count 8) (> cut (- n 4)))
            "a truncated file loses a resource"))))
    (test.assert-true (> failed (- n 40)) "truncations fail")))

;; A `.res` of the empty header and one record of the given parts.
(define (record
  [data-size : i64]
  [header-size : i64]
  [type : i64]
  [name : i64]
  [records : i64]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (+ 32 (* records 36)))]
    (le.set-u32! (&mut out) 4 32)
    (le.set-u32! (&mut out) 8 0xffff)
    (le.set-u32! (&mut out) 12 0xffff)
    (for [r (iterator.range 0 records)]
      (let
        [at (+ 32 (* r 36))]
        (le.set-u32! (&mut out) at data-size)
        (le.set-u32! (&mut out) (+ at 4) header-size)
        (le.set-u32! (&mut out) (+ at 8) type)
        (le.set-u32! (&mut out) (+ at 12) name)))
    out))

(test
  pe-resources-res-records
  (let
    [ok (record 4 32 0x000affff 0x0007ffff 1)]
    [unnamed (record 0 32 0x0041 0 1)]
    [surrogate (record 0 32 0xd800 0 1)]
    (test.assert-string-eq (res-fault (& ok)) "" "one RCDATA record")
    (le.set-u32! (&mut ok) 0 0)
    (le.set-u32! (&mut ok) 4 0)
    (test.assert-string-eq
      (res-fault (& ok))
      "+0x0: resource record out of range"
      "header size")
    (test.assert-string-eq
      (res-fault (& (record 4 32 0xffff 0x0007ffff 1)))
      "+0x20: resource type 0"
      "type 0")
    (test.assert-string-eq
      (res-fault (& (record 0 36 0x000affff 0x0007ffff 1)))
      "+0x20: resource header size mismatch"
      "header size mismatch")
    (test.assert-string-eq
      (res-fault (& (record 0x7fffffff 32 0x000affff 0x0007ffff 1)))
      "+0x20: resource record out of range"
      "payload size")
    (test.assert-string-eq
      (res-fault (& unnamed))
      "+0x2c: resource name length out of range"
      "unterminated name")
    (test.assert-string-eq
      (res-fault (& surrogate))
      "+0x28: invalid UTF-16 resource name"
      "lone surrogate")
    (test.assert-string-eq
      (res-fault (& (record 4 32 0x000affff 0x0007ffff 65537)))
      "+0x240020: too many resource entries"
      "resource count")
    (le.set-u32! (&mut unnamed) 0 4)
    (test.assert-string-eq
      (res-fault (& unnamed))
      "+0x0: missing empty .res header"
      "empty header")))

;; A crafted tree of one resource, 10/7/1033, with a spare entry after each
;; table's first: root 0, type table 32, name table 64, data entry 96, payload
;; 112, strings from 120. `edits` are (offset, u32) pairs.
(define (crafted [edits : (& (Slice i64))]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 128)]
    [words : (Array i64 10)
      (array 12 0x10000 16 10 20 0x80000020 44 0x10000 48 7)]
    (for [i (iterator.range 0 5)]
      (le.set-u32!
        (&mut out)
        (array-ref words (* 2 i))
        (array-ref words (+ (* 2 i) 1))))
    (le.set-u32! (&mut out) 52 0x80000040)
    (le.set-u32! (&mut out) 76 0x10000)
    (le.set-u32! (&mut out) 80 1033)
    (le.set-u32! (&mut out) 84 96)
    (le.set-u32! (&mut out) 96 112)
    (le.set-u32! (&mut out) 100 4)
    (for [i (iterator.range 0 (/ (length edits) 2))]
      (le.set-u32!
        (&mut out)
        (array-ref edits (* 2 i))
        (array-ref edits (+ (* 2 i) 1))))
    out))

(define (tree-fault [edits : (& (Slice i64))]) : String
  (let
    [out (crafted edits)]
    (resources.image-fault (& out) 0 0 128)))

(test
  pe-resources-crafted-trees
  (let
    [none : (Array i64 0) (array)]
    [cycle : (Array i64 2) (array 52 0x80000000)]
    [shared : (Array i64 6) (array 12 0x20000 24 11 28 0x80000020)]
    [duplicate : (Array i64 6) (array 12 0x20000 24 10 28 0x80000020)]
    [far : (Array i64 2) (array 20 0x80001000)]
    [misaligned : (Array i64 2) (array 20 0x80000022)]
    [count : (Array i64 2) (array 12 0xffff0000)]
    [deep : (Array i64 2) (array 84 0x80000060)]
    [shallow : (Array i64 2) (array 20 32)]
    [data-in-table : (Array i64 2) (array 84 64)]
    [named-language : (Array i64 4) (array 76 1 80 0x80000078)]
    [order : (Array i64 2) (array 16 0x80000078)]
    [big-id : (Array i64 2) (array 16 0x10000)]
    [empty-name : (Array i64 4) (array 12 1 16 0x80000078)]
    [long-name : (Array i64 6) (array 12 1 16 0x80000078 120 300)]
    [lone : (Array i64 6) (array 12 1 16 0x80000078 120 0xdc000001)]
    [reserved : (Array i64 2) (array 108 1)]
    [shared-name : (Array i64 10)
      (array 12 2 16 0x80000078 24 0x80000078 28 0x80000020 120 0x410001)]
    [outside : (Array i64 2) (array 96 0x1000)]
    [overlap : (Array i64 2) (array 96 100)]
    [cases : (Array String 20)
      (array
        ""
        "at +0x0: resource directory table out of range or shared"
        "at +0x20: resource directory table out of range or shared"
        "at +0x18: resource entries unsorted or duplicated"
        "at +0x1000: resource directory table out of range or shared"
        "at +0x22: resource directory table out of range or shared"
        "at +0x0: resource directory entries out of range or shared"
        "at +0x50: resource tree is not three levels deep"
        "at +0x10: resource tree is not three levels deep"
        "at +0x50: resource data entry out of range or shared"
        "at +0x50: named resource language"
        "at +0x10: resource entry out of named-before-ID order"
        "at +0x10: resource ID out of range"
        "at +0x7a: resource name length out of range"
        "at +0x7a: resource name length out of range"
        "at +0x7a: invalid UTF-16 resource name"
        "at +0x60: reserved resource data entry field"
        "at +0x60: resource payload outside .rsrc or overlapping"
        "at +0x60: resource payload outside .rsrc or overlapping"
        "at +0x18: resource name shared")]
    [got : (Array String 20)
      (array
        (tree-fault (& none))
        (tree-fault (& cycle))
        (tree-fault (& shared))
        (tree-fault (& duplicate))
        (tree-fault (& far))
        (tree-fault (& misaligned))
        (tree-fault (& count))
        (tree-fault (& deep))
        (tree-fault (& shallow))
        (tree-fault (& data-in-table))
        (tree-fault (& named-language))
        (tree-fault (& order))
        (tree-fault (& big-id))
        (tree-fault (& empty-name))
        (tree-fault (& long-name))
        (tree-fault (& lone))
        (tree-fault (& reserved))
        (tree-fault (& outside))
        (tree-fault (& overlap))
        (tree-fault (& shared-name)))]
    (for [i (iterator.range 0 20)]
      (test.assert-string-eq
        (string.copy (& (array-ref got i)))
        (string.copy (& (array-ref cases i)))
        "crafted tree"))))

;; The cvtres tree truncated anywhere fails.
(test
  pe-resources-tree-truncation
  (let
    [g (inputs (none) (none) (owned (& tree-obj)))]
    [tree : i64 -1]
    (for [i (iterator.range 1 g.sections.len)]
      (when
        (string.eq (& (array-ref g.sections.slots i).name) ".rsrc$01")
        (set! tree i)))
    (test.assert-true (> tree 0) "cvtres tree section")
    (let
      [bytes (owned (& (array-ref g.sections.slots tree).bytes))]
      [n (array-length bytes)]
      (test.assert-string-eq
        (resources.image-fault (& bytes) 0 0 n)
        "at +0x80: resource payload outside .rsrc or overlapping"
        "object tree payloads lie in .rsrc$02")
      (for [cut (iterator.range 1 n)]
        (test.assert-false
          (string.eq (& (resources.image-fault (& bytes) 0 0 cut)) "")
          "truncated tree")))))

;; Sections 1 `.rsrc$01` (the crafted tree), 2 `.rsrc$02` (its payload) and
;; 3 `.text`; symbol 0 names the payload. `edge` is the data entry's
;; relocation kind, or 0 for none; `stray` adds a second relocation at `at`
;; of section `from`.
(define (object-fault
  [kind : i64]
  [target : i64]
  [from : i64]
  [at : i64]
  [extra? : bool]) : String
  (let
    [g (base-graph)]
    [none : (Array i64 2) (array 96 0)]
    (graph.add-section!
      (&mut g)
      (graph.LinkSection
        ".rsrc$01"
        input.resource
        4
        128
        (crafted (& none))
        -1
        -1
        0))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection
        ".rsrc$02"
        input.resource
        8
        4
        (__tl_make-array u8 4)
        -1
        -1
        0))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".text" input.code 16 4 (__tl_make-array u8 4) -1 -1 0))
    (when
      extra?
      (graph.add-section!
        (&mut g)
        (graph.LinkSection
          ".rsrc$03"
          input.resource
          8
          4
          (__tl_make-array u8 4)
          -1
          -1
          0)))
    (match (imp.symbol! (&mut g) "payload" target 0 false)
      [(Ok) unit]
      [(Err why) (test.assert-true false why)])
    (when
      (> kind 0)
      (graph.add-edge! (&mut g) 1 (graph.LinkEdge 0 96 kind 0 -1)))
    (when
      (> from 0)
      (graph.add-edge! (&mut g) from (graph.LinkEdge 0 at 3 0 -1)))
    (for [i (iterator.range 1 g.sections.len)]
      (graph.root! (&mut g) i (gc.Forced)))
    (mark! (&mut g))
    (merged (&mut g))))

(test
  pe-resources-object-trees
  (let
    [cases : (Array String 8)
      (array
        ""
        "linker-generated input: \".rsrc$01\" at +0x60: duplicate relocation at a resource field"
        "linker-generated input: \".rsrc$01\" at +0x60: resource data entry without relocation"
        "linker-generated input: \".rsrc$01\" at +0x60: resource data entry relocation is not ADDR32NB to a payload"
        "linker-generated input: \".rsrc$01\" at +0x60: resource data entry relocation is not ADDR32NB to a payload"
        "linker-generated input: \".rsrc$01\" at +0x0: relocation outside resource data entries"
        "linker-generated input: \".rsrc$02\" at +0x0: relocation in a resource payload section"
        "linker-generated input: \".rsrc$03\" at +0x0: resource payload section no tree references")]
    [got : (Array String 8)
      (array
        (object-fault 3 2 0 0 false)
        (object-fault 3 2 1 96 false)
        (object-fault 0 2 0 0 false)
        (object-fault 1 2 0 0 false)
        (object-fault 3 3 0 0 false)
        (object-fault 3 2 1 0 false)
        (object-fault 3 2 2 0 false)
        (object-fault 3 2 0 0 true))]
    (for [i (iterator.range 0 8)]
      (test.assert-string-eq
        (string.copy (& (array-ref got i)))
        (string.copy (& (array-ref cases i)))
        "object tree"))))

;; Every directory entry counts against one cap: 40000 types, each with one
;; name over an empty language table, stop at the 65537th entry.
(test
  pe-resources-entry-cap
  (let
    [types : i64 40000]
    [first-type (+ 16 (* 8 types))]
    [first-name (+ first-type (* 24 types))]
    [out (__tl_make-array u8 (+ first-name (* 16 types)))]
    (le.set-u32! (&mut out) 12 (* types 65536))
    (for [t (iterator.range 0 types)]
      (let
        [type-table (+ first-type (* 24 t))]
        (le.set-u32! (&mut out) (+ 16 (* 8 t)) (+ t 1))
        (le.set-u32! (&mut out) (+ 20 (* 8 t)) (bit-or 0x80000000 type-table))
        (le.set-u32! (&mut out) (+ type-table 12) 65536)
        (le.set-u32! (&mut out) (+ type-table 16) 1)
        (le.set-u32!
          (&mut out)
          (+ type-table 20)
          (bit-or 0x80000000 (+ first-name (* 16 t))))))
    (test.assert-string-eq
      (resources.image-fault (& out) 0 0 (array-length out))
      (format.format
        "at +{:#x}: too many resource entries"
        (+ first-type (* 24 (- 65536 types))))
      "entry cap")))

;; A duplicate names its first sources and counts the rest.
(test
  pe-resources-duplicate-bound
  (let
    [places : String ""]
    (for [i (iterator.range 0 8)]
      (set!
        places
        (cat.str-cat
          places
          (if (= i 0)
            ""
            "; ")
          (format.format "a.res: \".res\" at +{:#x}" (+ 32 (* 36 i))))))
    (test.assert-string-eq
      (merged
        (&mut (inputs (record 4 32 0x000affff 0x0007ffff 20) (none) (none))))
      (cat.str-cat "duplicate resource 10/7/0 in " places "; +12 more")
      "bounded duplicate diagnostic")))