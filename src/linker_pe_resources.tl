;; Windows resources. Compiled `.res` files and the COFF `.rsrc` trees of live
;; objects are read into one typed Type -> Name -> Language graph, merged, and
;; serialized as the image's only `.rsrc` contribution in the layout of the PE
;; format's resource section. No resource compiler, converter or other linker
;; runs. Readers are bounded: every offset and count is range-checked against
;; its input, each table, entry and payload claims its bytes once (so a shared
;; or cyclic tree overlaps itself), and `max-entries` caps the work.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_explain as explain)
(import linker_pe_input as input)
(import stdlib.byte_reader as reader)
(import stdlib.byte_le as le)
(import stdlib.byte_buf as buf)
(import stdlib.clone)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.str_cat_runtime as cat)
(import stdlib.vector)
(import (vector.vector Leaf core) as leaves)

;; Directory entries and `.res` records read across every input of a link.
(define max-entries : i64
  65536)

;; UTF-16 code units in one string identifier.
(define max-name : i64
  256)

;; A numeric identifier, or `number` -1 and the UTF-16LE `units` of a name.
(defstruct Id
  (number i64)
  (units (__tl_dyn-array u8)))

(clone.gen-clone Id)

;; One resource. `source` and `at` locate its record (a `.res` header or a
;; tree's data entry); its payload is `size` bytes at `offset` of section
;; `data`.
(defstruct Leaf
  (type Id)
  (name Id)
  (language i64)
  (code-page i64)
  (source i64)
  (at i64)
  (data i64)
  (offset i64)
  (size i64))

;; Why an input is rejected, at an offset of its section.
(defstruct Fault
  (at i64)
  (why String))

(defenum Read
  (Ok)
  (Err Fault))

(defenum ResultId
  (Ok Id)
  (Err Fault))

(define (bad [at : i64] [why : (& str)]) : Read
  (Err (Fault at (string.copy why))))

(define (number [n : i64]) : Id
  (Id n (__tl_make-array u8 0)))

;; Claim `count` bytes at `at` of a `length`-byte input whose bits start at
;; `start` of `used`. False when out of range, misaligned or already claimed.
(define (claim!
  [used : (&mut (__tl_dyn-array u8))]
  [start : i64]
  [length : i64]
  [at : i64]
  [count : i64]
  [align : i64]) : bool
  (unless
    (and (= (% at align) 0) (reader.range-present? length at count))
    (return false))
  (for [k (iterator.range (+ start at) (+ start at count))]
    (let
      [mask (cast (shl 1 (% k 8)) : u8)]
      (when
        (!= (bit-and (array-ref (deref used) (/ k 8)) mask) (cast 0 : u8))
        (return false))
      (set!
        (array-ref (deref used) (/ k 8))
        (bit-or (array-ref (deref used) (/ k 8)) mask))))
  true)

;; The UTF-16 name of `count` units at `at`: non-empty, bounded, without NUL,
;; and with every surrogate paired.
(define (name-at
  [bytes : (& (__tl_dyn-array u8))]
  [base : i64]
  [length : i64]
  [at : i64]
  [count : i64]) : ResultId
  (unless
    (and
      (> count 0)
      (<= count max-name)
      (reader.range-present? length at (* 2 count)))
    (return (Err (Fault at "resource name length out of range"))))
  (let
    [units (__tl_make-array u8 (* 2 count))]
    [high? false]
    (for [i (iterator.range 0 count)]
      (let
        [u (le.read-u16 bytes (+ base at (* 2 i)))]
        [low? (and (>= u 0xdc00) (<= u 0xdfff))]
        (when
          (or (= u 0) (!= high? low?))
          (return (Err (Fault at "invalid UTF-16 resource name"))))
        (set! high? (and (>= u 0xd800) (< u 0xdc00)))
        (set! (array-ref units (* 2 i)) (cast (bit-and u 0xff) : u8))
        (set! (array-ref units (+ (* 2 i) 1)) (cast (shr u 8) : u8))))
    (when high? (return (Err (Fault at "invalid UTF-16 resource name"))))
    (Ok (Id -1 units))))

;; Directory order, as a negative, zero or positive difference: names before
;; IDs, names by UTF-16 code unit with a prefix first, IDs ascending.
(define (id-compare [a : (& Id)] [b : (& Id)]) : i64
  (cond
    [(and (>= a.number 0) (>= b.number 0)) (- a.number b.number)]
    [(>= a.number 0) 1]
    [(>= b.number 0) -1]
    [else
      (let
        [n (array-length a.units)]
        [m (array-length b.units)]
        (for [i
          (iterator.range
            0
            (/
              (if (< n m)
                n
                m)
              2))]
          (let
            [d
              (-
                (le.read-u16 (& a.units) (* 2 i))
                (le.read-u16 (& b.units) (* 2 i)))]
            (when (!= d 0) (return d))))
        (- n m))]))

(define (leaf-compare [a : (& Leaf)] [b : (& Leaf)]) : i64
  (let
    [t (id-compare (& a.type) (& b.type))]
    [n (id-compare (& a.name) (& b.name))]
    (cond [(!= t 0) t] [(!= n 0) n] [else (- a.language b.language)])))

(define (id-text [id : (& Id)]) : String
  (if (>= id.number 0)
    (string.int->string id.number)
    (let
      [out : String ""]
      [i : i64 0]
      [n (/ (array-length id.units) 2)]
      (while (< i n)
        (let
          [u (le.read-u16 (& id.units) (* 2 i))]
          [scalar
            (if (and (>= u 0xd800) (< u 0xdc00))
              (begin
                (+= i 1)
                (+
                  0x10000
                  (shl (- u 0xd800) 10)
                  (- (le.read-u16 (& id.units) (* 2 i)) 0xdc00)))
              u)]
          (match (utf8.encode-scalar scalar)
            [(Encoded s) (set! out (cat.str-cat out s))]
            [(EncodeError _) unit])
          (+= i 1)))
      (explain.quoted (& out)))))

(define (leaf-text [l : (& ls Leaf)]) : String
  (cat.str-cat
    (id-text (& l.type))
    "/"
    (id-text (& l.name))
    "/"
    (string.int->string l.language)))

;; Walk the directory table at `at` of a tree of `length` bytes at `base` of
;; `bytes`, appending its leaves. Level 0 holds types, 1 names, 2 languages.
(define (walk!
  [bytes : (& (__tl_dyn-array u8))]
  [base : i64]
  [length : i64]
  [used : (&mut (__tl_dyn-array u8))]
  [start : i64]
  [out : (&mut leaves.Vec)]
  [work : (&mut i64)]
  [source : i64]
  [at : i64]
  [level : i64]
  [type : Id]
  [name : Id]) : Read
  (unless
    (claim! used start length at 16 4)
    (return (bad at "resource directory table out of range or shared")))
  (let
    [named (le.read-u16 bytes (+ base at 12))]
    [count (+ named (le.read-u16 bytes (+ base at 14)))]
    [prior : Id (number 0)]
    (unless
      (claim! used start length (+ at 16) (* 8 count) 4)
      (return (bad at "resource directory entries out of range or shared")))
    (+= (deref work) count)
    (when
      (> (deref work) max-entries)
      (return (bad at "too many resource entries")))
    (for [i (iterator.range 0 count)]
      (let
        [e (+ at 16 (* 8 i))]
        [raw (le.read-u32 bytes (+ base e))]
        [link (le.read-u32 bytes (+ base e 4))]
        [target (bit-and link 0x7fffffff)]
        [string? (!= (bit-and raw 0x80000000) 0)]
        [id : Id
          (cond
            [(!= string? (< i named))
              (return (bad e "resource entry out of named-before-ID order"))]
            [(and string? (= level 2))
              (return (bad e "named resource language"))]
            [string?
              (let
                [s (bit-and raw 0x7fffffff)]
                (unless
                  (reader.range-present? length s 2)
                  (return (bad e "resource name out of range")))
                (let
                  [units (le.read-u16 bytes (+ base s))]
                  [name (try (name-at bytes base length (+ s 2) units))]
                  (unless
                    (claim! used start length s (+ 2 (* 2 units)) 2)
                    (return (bad e "resource name shared")))
                  name))]
            [(> raw 0xffff) (return (bad e "resource ID out of range"))]
            [else (number raw)])]
        (unless
          (or (= i 0) (< (id-compare (& prior) (& id)) 0))
          (return (bad e "resource entries unsorted or duplicated")))
        (set! prior (clone-id (& id)))
        (unless
          (= (!= target link) (< level 2))
          (return (bad e "resource tree is not three levels deep")))
        (if (< level 2)
          (try
            (walk!
              bytes
              base
              length
              used
              start
              out
              work
              source
              target
              (+ level 1)
              (if (= level 0)
                (clone-id (& id))
                (clone-id (& type)))
              (if (= level 1)
                (clone-id (& id))
                (clone-id (& name)))))
          (begin
            (unless
              (claim! used start length target 16 4)
              (return (bad e "resource data entry out of range or shared")))
            (unless
              (= (le.read-u32 bytes (+ base target 12)) 0)
              (return (bad target "reserved resource data entry field")))
            (leaves.push-ref!
              out
              (Leaf
                (clone-id (& type))
                (clone-id (& name))
                raw
                (le.read-u32 bytes (+ base target 8))
                source
                target
                -1
                0
                (le.read-u32 bytes (+ base target 4))))))))
    (Ok)))

;; A `.res` type or name at `at`, ending by `limit`: 0xFFFF and an ID, or a
;; NUL-terminated UTF-16 name; and the offset after it.
(defenum ResultField
  (Ok Id i64)
  (Err Fault))

(define (res-id [bytes : (& (__tl_dyn-array u8))] [at : i64] [limit : i64]) : ResultField
  (unless
    (reader.range-present? limit at 4)
    (return (Err (Fault at "truncated resource header"))))
  (when
    (= (le.read-u16 bytes at) 0xffff)
    (return (Ok (number (le.read-u16 bytes (+ at 2))) (+ at 4))))
  (let
    [count : i64 0]
    (while (and
      (<= count max-name)
      (reader.range-present? limit (+ at (* 2 count)) 2)
      (!= (le.read-u16 bytes (+ at (* 2 count))) 0))
      (+= count 1))
    (match (name-at
      bytes
      0
      limit
      at
      (if (reader.range-present? limit (+ at (* 2 count)) 2)
        count
        0))
      [(Ok id) (Ok id (+ at (* 2 (+ count 1))))]
      [(Err f) (Err f)])))

;; The records of a compiled `.res` file: the empty header, then one header
;; and DWORD-padded payload per resource.
(define (res!
  [bytes : (& (__tl_dyn-array u8))]
  [out : (&mut leaves.Vec)]
  [work : (&mut i64)]
  [source : i64]) : Read
  (let
    [length (array-length bytes)]
    [at : i64 0]
    (while (< at length)
      (unless
        (reader.range-present? length at 8)
        (return (bad at "truncated resource header")))
      (let
        [data-size (le.read-u32 bytes at)]
        [header-size (le.read-u32 bytes (+ at 4))]
        [limit (+ at header-size)]
        (unless
          (and
            (>= header-size 32)
            (= (% header-size 4) 0)
            (reader.range-present? length at header-size)
            (reader.range-present? length limit data-size))
          (return (bad at "resource record out of range")))
        (match (res-id bytes (+ at 8) limit)
          [(Err f) (return (Err f))]
          [(Ok type next)
            (match (res-id bytes next limit)
              [(Err f) (return (Err f))]
              [(Ok name after)
                (let
                  [p (+ at (bit-and (+ (- after at) 3) -4))]
                  [empty?
                    (and (= data-size 0) (= type.number 0) (= name.number 0))]
                  (cond
                    [(!= (+ p 16) limit)
                      (return (bad at "resource header size mismatch"))]
                    [(= at 0)
                      (unless
                        empty?
                        (return (bad at "missing empty .res header")))]
                    [(= type.number 0) (return (bad at "resource type 0"))]
                    [(>= (deref work) max-entries)
                      (return (bad at "too many resource entries"))]
                    [else
                      (+= (deref work) 1)
                      (leaves.push-ref!
                        out
                        (Leaf
                          type
                          name
                          (le.read-u16 bytes (+ p 6))
                          0
                          source
                          at
                          source
                          limit
                          data-size))]))])])
        (set! at (bit-and (+ limit data-size 3) -4))))
    (Ok)))

;; Whether `contents` begin with the empty header of a compiled `.res` file.
(define (res? [contents : (& buf.ByteBuf)]) : bool
  (let
    [header : (Array u8 16) (array 0 0 0 0 32 0 0 0 255 255 0 0 255 255 0 0)]
    (and
      (>= (buf.len contents) 32)
      (all? [i (iterator.range 0 16)]
        (= (buf.get contents i (cast 1 : u8)) (array-ref header i))))))

;; Admit the compiled `.res` file at `path`: one rooted resource section named
;; `.res`, its own input in the ledger.
(define (admit-res!
  [g : (&mut graph.Graph)]
  [path : (& str)]
  [bytes : (__tl_dyn-array u8)]) : unit
  (let
    [first g.sections.len]
    [size (array-length bytes)]
    [file (explain.file! (&mut g.explain) path)]
    (explain.open-input! (&mut g.explain) file -1 "" first)
    (graph.add-section!
      g
      (graph.LinkSection ".res" input.resource 4 size bytes -1 -1 0))
    (graph.root! g first (gc.Forced))
    (explain.close-input! (&mut g.explain) g.sections.len)))

(define (where [g : (& g graph.Graph)] [section : i64] [at : i64]) : String
  (cat.str-cat
    (explain.section-input-label (& g.explain) section)
    ": "
    (explain.quoted (& (array-ref g.sections.slots section).name))
    (format.format " at +{:#x}" at)))

(define (fault-text [g : (& g graph.Graph)] [section : i64] [f : (& Fault)]) : String
  (cat.str-cat (where g section f.at) ": " (string.copy (& f.why))))

;; A compiled tree is `.rsrc` or `.rsrc$01`; `.res` is a standalone file; any
;; other resource section only holds payloads.
(define (tree? [s : (& g graph.LinkSection)]) : bool
  (or (string.eq (& s.name) ".rsrc") (string.eq (& s.name) ".rsrc$01")))

;; Bind the leaves [first, len) of tree `section` to their payloads through
;; the one ADDR32NB relocation at each data entry's RVA field; the field holds
;; its addend. A relocation anywhere else is an unknown form.
(define (payloads!
  [g : (& g graph.Graph)]
  [ls : (&mut ls leaves.Vec)]
  [first : i64]
  [section : i64]
  [used : (&mut (__tl_dyn-array u8))]
  [starts : (& (__tl_dyn-array i64))]
  [referenced : (&mut (__tl_dyn-array u8))]) : Read
  (let
    [s : (& g graph.LinkSection) (& (array-ref g.sections.slots section))]
    [sites (__tl_make-array i32 (+ (/ s.size 4) 1))]
    [edge s.first-edge]
    (for [i (iterator.range 0 (array-length sites))]
      (set! (array-ref sites i) (cast -1 : i32)))
    (while (>= edge 0)
      (let
        [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        (unless
          (= (% e.offset 4) 0)
          (return (bad e.offset "relocation outside resource data entries")))
        (when
          (>= (cast (array-ref sites (/ e.offset 4)) : i64) 0)
          (return (bad e.offset "duplicate relocation at a resource field")))
        (set! (array-ref sites (/ e.offset 4)) (cast edge : i32))
        (set! edge e.next)))
    (for [k (iterator.range first ls.len)]
      (let
        [l : (&mut ls Leaf) (&mut (array-ref ls.slots k))]
        [site (cast (array-ref sites (/ l.at 4)) : i64)]
        (when
          (< site 0)
          (return (bad l.at "resource data entry without relocation")))
        (set! (array-ref sites (/ l.at 4)) (cast -2 : i32))
        (let
          [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots site))]
          [id (graph.winner g e.symbol)]
          [target
            (if (< id 0)
              -1
              (array-ref g.symbols.slots id).section)]
          (unless
            (and
              (= e.kind 3)
              (>= target 0)
              (>= (array-ref (deref starts) target) 0)
              (or
                (= target section)
                (not (tree? (& (array-ref g.sections.slots target))))))
            (return
              (bad
                l.at
                "resource data entry relocation is not ADDR32NB to a payload")))
          (let
            [t : (& g graph.LinkSection)
              (& (array-ref g.sections.slots target))]
            [offset
              (+
                (array-ref g.symbols.slots id).value
                (le.read-u32 (& s.bytes) l.at))]
            (unless
              (and
                (not (string.eq (& t.name) ".res"))
                (claim!
                  used
                  (array-ref (deref starts) target)
                  t.size
                  offset
                  l.size
                  1))
              (return (bad l.at "resource payload out of range or overlapping")))
            (set! (array-ref (deref referenced) target) (cast 1 : u8))
            (set! l.data target)
            (set! l.offset offset)))))
    (for [i (iterator.range 0 (array-length sites))]
      (when
        (>= (cast (array-ref sites i) : i64) 0)
        (return (bad (* 4 i) "relocation outside resource data entries"))))
    (Ok)))

;; Every live resource input, as one leaf list in input order.
(define (inputs! [g : (& g graph.Graph)] [ls : (&mut ls leaves.Vec)]) : graph.Status
  (let
    [n g.sections.len]
    [starts (__tl_make-array i64 n)]
    [referenced (__tl_make-array u8 n)]
    [total : i64 0]
    [work : i64 0]
    (for [i (iterator.range 0 n)]
      (let
        [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        (set! (array-ref starts i) -1)
        (when
          (and (> i 0) (graph.section-live? g s) (= s.class input.resource))
          (set! (array-ref starts i) total)
          (+= total s.size))))
    (let
      [used (__tl_make-array u8 (+ (/ total 8) 1))]
      (for [i (iterator.range 1 n)]
        (let
          [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
          [first ls.len]
          [read : Read
            (cond
              [(< (array-ref starts i) 0) (Read.Ok)]
              [(string.eq (& s.name) ".res")
                (res! (& s.bytes) ls (&mut work) i)]
              [(tree? s)
                (match (walk!
                  (& s.bytes)
                  0
                  s.size
                  (&mut used)
                  (array-ref starts i)
                  ls
                  (&mut work)
                  i
                  0
                  0
                  (number 0)
                  (number 0))
                  [(Ok)
                    (payloads!
                      g
                      ls
                      first
                      i
                      (&mut used)
                      (& starts)
                      (&mut referenced))]
                  [(Err f) (Err f)])]
              [(>= s.first-edge 0)
                (bad
                  (array-ref g.edges.slots s.first-edge).offset
                  "relocation in a resource payload section")]
              [else (Read.Ok)])]
          (match read
            [(Err f) (return (Err (fault-text g i (& f))))]
            [(Ok) unit])))
      (for [i (iterator.range 1 n)]
        (let
          [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
          (when
            (and
              (>= (array-ref starts i) 0)
              (> s.size 0)
              (not (tree? s))
              (not (string.eq (& s.name) ".res"))
              (= (array-ref referenced i) (cast 0 : u8)))
            (return
              (Err
                (fault-text
                  g
                  i
                  (& (Fault 0 "resource payload section no tree references"))))))))
      (Ok))))

;; The leaves in directory order, by a stable merge sort. Equal keys are a
;; conflict that names its sources; no input takes precedence over another.
(define (order [ls : (& ls leaves.Vec)]) : (__tl_dyn-array i64)
  (let
    [n ls.len]
    [rows (__tl_make-array i64 n)]
    [scratch (__tl_make-array i64 n)]
    [width : i64 1]
    (for [i (iterator.range 0 n)]
      (set! (array-ref rows i) i))
    (while (< width n)
      (let
        [a : i64 0]
        (while (< a n)
          (let
            [mid
              (if (< (+ a width) n)
                (+ a width)
                n)]
            [end
              (if (< (+ mid width) n)
                (+ mid width)
                n)]
            [left a]
            [right mid]
            (for [i (iterator.range a end)]
              (if (and
                (< right end)
                (or
                  (= left mid)
                  (<
                    (leaf-compare
                      (& (array-ref ls.slots (array-ref rows right)))
                      (& (array-ref ls.slots (array-ref rows left))))
                    0)))
                (begin
                  (set! (array-ref scratch i) (array-ref rows right))
                  (+= right 1))
                (begin
                  (set! (array-ref scratch i) (array-ref rows left))
                  (+= left 1))))
            (set! a end)))
        (set! scratch (replace! rows scratch))
        (set! width (* 2 width))))
    rows))

;; The sources a duplicate diagnostic names before counting the rest.
(define max-named-sources : i64
  8)

(define (conflict
  [g : (& g graph.Graph)]
  [ls : (& ls leaves.Vec)]
  [rows : (& (__tl_dyn-array i64))]) : String
  (let
    [k : i64 0]
    (while (< k ls.len)
      (let
        [l : (& ls Leaf) (& (array-ref ls.slots (array-ref (deref rows) k)))]
        [end (+ k 1)]
        (while (and
          (< end ls.len)
          (=
            (leaf-compare
              l
              (& (array-ref ls.slots (array-ref (deref rows) end))))
            0))
          (+= end 1))
        (when
          (> end (+ k 1))
          (let
            [shown
              (if (< (- end k) max-named-sources)
                end
                (+ k max-named-sources))]
            [text : String
              (cat.str-cat "duplicate resource " (leaf-text l) " in ")]
            (for [i (iterator.range k shown)]
              (let
                [row (array-ref (deref rows) i)]
                [place : String
                  (where
                    g
                    (array-ref ls.slots row).source
                    (array-ref ls.slots row).at)]
                (set!
                  text
                  (if (= i k)
                    (cat.str-cat text place)
                    (cat.str-cat text "; " place)))))
            (return
              (if (< shown end)
                (cat.str-cat
                  text
                  "; +"
                  (string.int->string (- end shown))
                  " more")
                text))))
        (set! k end)))
    ""))

(define (align8 [n : i64]) : i64
  (bit-and (+ n 7) -8))

;; The serialized tree: directory tables breadth first, data entries, strings,
;; then 8-aligned payloads. Each data entry at `entries` holds its payload's
;; offset until the ADDR32NB relocation adds the section RVA. Timestamps,
;; versions and characteristics are zero.
(defstruct Tree
  (bytes (__tl_dyn-array u8))
  (entries i64))

(defenum ResultTree
  (Ok Tree)
  (Err String))

(define (entry!
  [out : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [id : (& Id)]
  [text : i64]
  [target : i64]) : unit
  (le.set-u32!
    out
    at
    (if (>= id.number 0)
      id.number
      (bit-or 0x80000000 text)))
  (le.set-u32! out (+ at 4) target))

;; A table header at `at`, then the string of a named `id` at `text`; the
;; offset after that string.
(define (table!
  [out : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [named : i64]
  [ids : i64]
  [id : (& Id)]
  [text : i64]) : i64
  (le.set-u16! out (+ at 12) named)
  (le.set-u16! out (+ at 14) ids)
  (if (>= id.number 0)
    text
    (let
      [n (array-length id.units)]
      (le.set-u16! out text (/ n 2))
      (for [i (iterator.range 0 n)]
        (set! (array-ref (deref out) (+ text 2 i)) (array-ref id.units i)))
      (+ text 2 n))))

(define (serialize
  [g : (& g graph.Graph)]
  [ls : (& ls leaves.Vec)]
  [rows : (& (__tl_dyn-array i64))]) : ResultTree
  (let
    [n ls.len]
    [starts (__tl_make-array i64 n)]
    [named (__tl_make-array i64 (+ n 1))]
    [ids (__tl_make-array i64 (+ n 1))]
    [langs (__tl_make-array i64 (+ n 1))]
    [types : i64 0]
    [names : i64 0]
    [root-named : i64 0]
    [text : i64 0]
    (for [k (iterator.range 0 n)]
      (let
        [l : (& ls Leaf) (& (array-ref ls.slots (array-ref (deref rows) k)))]
        [p : (& ls Leaf)
          (&
            (array-ref
              ls.slots
              (array-ref
                (deref rows)
                (if (> k 0)
                  (- k 1)
                  0))))]
        [type? (or (= k 0) (!= (id-compare (& l.type) (& p.type)) 0))]
        [name? (or type? (!= (id-compare (& l.name) (& p.name)) 0))]
        (when
          type?
          (set! (array-ref starts k) 1)
          (+= types 1)
          (when
            (< l.type.number 0)
            (+= root-named 1)
            (+= text (+ 2 (array-length l.type.units)))))
        (when
          name?
          (+= (array-ref starts k) 2)
          (+= names 1)
          (if (< l.name.number 0)
            (begin
              (+= (array-ref named types) 1)
              (+= text (+ 2 (array-length l.name.units))))
            (+= (array-ref ids types) 1)))
        (+= (array-ref langs names) 1)))
    (let
      [offsets (__tl_make-array i64 (+ types names 1))]
      [at (+ 16 (* 8 types))]
      (for [t (iterator.range 1 (+ types 1))]
        (set! (array-ref offsets t) at)
        (+= at (+ 16 (* 8 (+ (array-ref named t) (array-ref ids t))))))
      (for [j (iterator.range 1 (+ names 1))]
        (set! (array-ref offsets (+ types j)) at)
        (+= at (+ 16 (* 8 (array-ref langs j)))))
      (let
        [entries at]
        [strings (+ entries (* 16 n))]
        [size (align8 (+ strings text))]
        (for [k (iterator.range 0 n)]
          (+=
            size
            (align8 (array-ref ls.slots (array-ref (deref rows) k)).size))
          (when
            (> size input.max-bytes)
            (return (Err "resource section exceeds size limit"))))
        (let
          [out (__tl_make-array u8 size)]
          [data (align8 (+ strings text))]
          [t : i64 0]
          [j : i64 0]
          [ti : i64 0]
          [li : i64 0]
          (set! text strings)
          (le.set-u16! (&mut out) 12 root-named)
          (le.set-u16! (&mut out) 14 (- types root-named))
          (for [k (iterator.range 0 n)]
            (let
              [l : (& ls Leaf)
                (& (array-ref ls.slots (array-ref (deref rows) k)))]
              [d (+ entries (* 16 k))]
              (when
                (!= (bit-and (array-ref starts k) 1) 0)
                (+= t 1)
                (set! ti 0)
                (entry!
                  (&mut out)
                  (+ 16 (* 8 (- t 1)))
                  (& l.type)
                  text
                  (bit-or 0x80000000 (array-ref offsets t)))
                (set!
                  text
                  (table!
                    (&mut out)
                    (array-ref offsets t)
                    (array-ref named t)
                    (array-ref ids t)
                    (& l.type)
                    text)))
              (when
                (!= (bit-and (array-ref starts k) 2) 0)
                (+= j 1)
                (set! li 0)
                (entry!
                  (&mut out)
                  (+ (array-ref offsets t) 16 (* 8 ti))
                  (& l.name)
                  text
                  (bit-or 0x80000000 (array-ref offsets (+ types j))))
                (+= ti 1)
                (set!
                  text
                  (table!
                    (&mut out)
                    (array-ref offsets (+ types j))
                    0
                    (array-ref langs j)
                    (& l.name)
                    text)))
              (entry!
                (&mut out)
                (+ (array-ref offsets (+ types j)) 16 (* 8 li))
                (& (number l.language))
                0
                d)
              (+= li 1)
              (le.set-u32! (&mut out) d data)
              (le.set-u32! (&mut out) (+ d 4) l.size)
              (le.set-u32! (&mut out) (+ d 8) l.code-page)
              (let
                [from : (& g (__tl_dyn-array u8))
                  (& (array-ref g.sections.slots l.data).bytes)]
                (for [i (iterator.range 0 l.size)]
                  (set!
                    (array-ref out (+ data i))
                    (array-ref (deref from) (+ l.offset i)))))
              (set! data (align8 (+ data l.size)))))
          (Ok (Tree out entries)))))))

;; Replace every live resource input with one linker-built `.rsrc` section
;; holding the merged tree; each input is retired into it.
(define (merge! [g : (&mut graph.Graph)]) : graph.Status
  (let
    [inputs : i64 0]
    [ls (leaves.new)]
    (for [i (iterator.range 1 g.sections.len)]
      (when
        (and
          (graph.section-live? g (& (array-ref g.sections.slots i)))
          (= (array-ref g.sections.slots i).class input.resource))
        (+= inputs 1)))
    (when (= inputs 0) (return (Ok)))
    (try (inputs! g (&mut ls)))
    (let
      [rows (order (& ls))]
      [why (conflict g (& ls) (& rows))]
      (unless (string.eq (& why) "") (return (Err why)))
      (let
        [tree (try (serialize g (& ls) (& rows)))]
        [id g.sections.len]
        [symbol g.symbols.len]
        [size (array-length tree.bytes)]
        (graph.add-synthetic-section!
          g
          (graph.LinkSection ".rsrc" input.resource 8 size tree.bytes -1 -1 0)
          (gc.Forced))
        (try
          (graph.add-symbol!
            g
            (graph.LinkSymbol "" id 0 false false false false 0 0 0)))
        (for [k (iterator.range 0 ls.len)]
          (graph.add-edge!
            g
            id
            (graph.LinkEdge symbol (+ tree.entries (* 16 k)) 3 0 -1)))
        (for [i (iterator.range 1 id)]
          (when
            (and
              (graph.section-live? g (& (array-ref g.sections.slots i)))
              (= (array-ref g.sections.slots i).class input.resource))
            (try
              (graph.gc-status
                (gc.merge! (&mut g.gc) (graph.node g i) (graph.node g id))))))
        (Ok)))))

;; Why the image's resource directory, `size` bytes at file offset `file` and
;; `rva`, is malformed, or "": the tree reader's rules, and every payload
;; inside the section without overlap.
(define (image-fault
  [out : (& (__tl_dyn-array u8))]
  [file : i64]
  [rva : i64]
  [size : i64]) : String
  (when (= size 0) (return ""))
  (let
    [used (__tl_make-array u8 (+ (/ size 8) 1))]
    [ls (leaves.new)]
    [work : i64 0]
    [read : Read
      (match (walk!
        out
        file
        size
        (&mut used)
        0
        (&mut ls)
        (&mut work)
        -1
        0
        0
        (number 0)
        (number 0))
        [(Ok)
          (let
            [fault : Read (Read.Ok)]
            (for [k (iterator.range 0 ls.len)]
              (let
                [l (& (array-ref ls.slots k))]
                (unless
                  (claim!
                    (&mut used)
                    0
                    size
                    (- (le.read-u32 out (+ file l.at)) rva)
                    l.size
                    1)
                  (set!
                    fault
                    (bad l.at "resource payload outside .rsrc or overlapping"))
                  (break))))
            fault)]
        [(Err f) (Err f)])]
    (match read
      [(Ok) ""]
      [(Err f) (format.format "at +{:#x}: {}" f.at (string.copy (& f.why)))])))