;; Layout and relocate the selected graph for TypeLisp's non-PIE syscall ABI.
(import linker_static_graph as graph)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_input as input)
(import compiler_object_layout as layout)
(import linker_gc_core as gc)
(import stdlib.iterator)
(import stdlib.sort)
(import (sort.vec i64) as array_sort)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as name_vec)

(define image-base : i64
  4194304)
(define page : i64
  4096)
(define max-image : i64
  build_id.max-image)

;; PT_GNU_EH_FRAME follows the optional PT_TLS, and PT_GNU_SFRAME follows
;; both as the last program header.
(define gnu-eh-frame : i64
  1685382480)
(define gnu-sframe : i64
  1685382484)

(defstruct Range
  (start i64)
  (end i64)
  (alignment i64))

(defstruct DebugSection
  (slot i64)
  (bytes (__tl_dyn-array u8)))

(defstruct Plan
  (ranges (Array Range 12))
  ;; The preinit, init and fini arrays inside the `.data` range.
  (arrays (Array Range 3))
  (headers i64)
  (entry i64)
  (debug (__tl_dyn-array DebugSection)))

(defenum ResultPlan
  (Ok Plan)
  (Err String))

(define (last-class [p : (& Plan)]) : i64
  (cond
    [(> (array-ref p.ranges input.sframe).alignment 0) input.sframe]
    [(> (array-ref p.ranges input.unwind-index).alignment 0) input.unwind-index]
    [(> (array-ref p.ranges input.unwind).alignment 0) input.unwind]
    [(> (array-ref p.ranges input.backtrace-map).alignment 0)
      input.backtrace-strings]
    [else input.tbss]))

;; Ranges and graph offsets are always relative virtual addresses. When RW
;; precedes text it occupies no file pages. Only text needs a file translation.
(define (zero-rw? [p : (& Plan)]) : bool
  (<
    (array-ref p.ranges input.data).start
    (array-ref p.ranges input.code).start))

(define (file-offset [p : (& Plan)] [class : i64] [offset : i64]) : i64
  (if (and (= class input.code) (zero-rw? p))
    (+
      (array-ref p.ranges input.data).start
      (- offset (array-ref p.ranges input.code).start))
    offset))

(define (file-end [p : (& Plan)]) : i64
  (if (zero-rw? p)
    (file-offset p input.code (array-ref p.ranges input.code).end)
    (array-ref p.ranges input.data).end))

(define (section-offset [p : (& p Plan)] [class : i64] [a : i64]) : i64
  (let
    [data : (& p Range) (& (array-ref p.ranges input.data))]
    (if (or (= class input.bss) (= class input.tbss))
      (if (zero-rw? p)
        data.start
        (align data.end a))
      (file-offset p class (array-ref p.ranges class).start))))

;; The ELF section type of an output class: NOBITS, SHT_GNU_SFRAME or PROGBITS.
(define (section-type [p : (& Plan)] [class : i64]) : i64
  (cond
    [(and (= class input.data) (zero-rw? p)) 8]
    [(or (= class input.bss) (= class input.tbss)) 8]
    [(= class input.sframe) 1879048180]
    [else 1]))

(define (boundary-class [section : i64]) : i64
  (cond
    [(or (= section input.first-row) (= section input.past-rows))
      input.abort-rows]
    [(or (= section input.first-map) (= section input.past-map))
      input.backtrace-map]
    [(or (= section input.first-string) (= section input.past-string))
      input.backtrace-strings]
    [(and (<= section input.first-array) (>= section input.last-array))
      input.data]
    [else 0]))

;; A constructor array boundary (`boundary-class` `input.data`) in `arrays`:
;; the even ids start each array, the odd ids end it.
(define (array-boundary [arrays : (& (Array Range 3))] [section : i64]) : i64
  (let
    [offset : i64 (- input.first-array section)]
    [r : Range (array-ref arrays (/ offset 2))]
    (if (= (% offset 2) 0)
      r.start
      r.end)))

(define (boundary-address [p : (& Plan)] [section : i64]) : i64
  (when
    (= (boundary-class section) input.data)
    (return (+ image-base (array-boundary (& p.arrays) section))))
  (let
    [r : Range (array-ref p.ranges (boundary-class section))]
    (+
      image-base
      (if (or
        (= section input.first-row)
        (= section input.first-map)
        (= section input.first-string))
        r.start
        r.end))))

(define (align [n : i64] [a : i64]) : i64
  (layout.compiler-object-layout-align-offset n a))

(defenum Placement
  (Ok i64)
  (Err String))

(define (place! [g : (&mut graph.Graph)] [i : i64] [start : i64]) : Placement
  (let
    [cursor : i64 (align start (array-ref g.sections.slots i).alignment)]
    (set! (array-ref g.sections.slots i).offset cursor)
    (+= cursor (array-ref g.sections.slots i).size)
    (if (> cursor max-image)
      (Err (graph.capacity! g "static ELF image exceeds layout limit"))
      (Ok cursor))))

;; Whether `name` is a C identifier, which gives its output section GNU's
;; `__start_<name>` and `__stop_<name>`.
(define (c-identifier? [name : (& str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    (and
      (> n 0)
      (all? [k (iterator.range 0 n)]
        (let
          [c : i64 (cast (string.char-at name k) : i64)]
          (or
            (= c 95)
            (and (>= c 65) (<= c 90))
            (and (>= c 97) (<= c 122))
            (and (> k 0) (>= c 48) (<= c 57))))))))

;; The output classes whose C-identifier sections get start/stop symbols.
(define (bounded-class? [class : i64]) : bool
  (or
    (= class input.code)
    (= class input.rodata)
    (= class input.data)
    (= class input.bss)))

;; Define the linker boundary `name` at `section` + `value` for a reference
;; to it: hidden, so never exported. An input definition conflicts, except
;; for the abort rows; only the backtrace tables define theirs unreferenced.
;; GNU's start/stop names, which an input may define, are provided only while
;; referenced (`provide-section-bounds!`).
(define (provide-boundary!
  [g : (&mut graph.Graph)]
  [name : String]
  [section : i64]
  [value : i64]) : graph.Status
  (let
    [prior : i64 (graph.global g (& name))]
    (when
      (and (>= prior 0) (!= (boundary-class section) input.abort-rows))
      (return
        (Err (cat.str-cat "conflicting linker boundary definition: " name))))
    (if (or
      (= prior graph.undefined)
      (= prior graph.weak-undefined)
      (and
        (= prior graph.absent)
        (or
          (= (boundary-class section) input.backtrace-map)
          (= (boundary-class section) input.backtrace-strings))))
      (graph.add-symbol!
        g
        (graph.LinkSymbol name section value true false false false 16 2 0))
      (Ok))))

;; `__<kind>_array_<suffix>` for constructor array `kind`.
(define (array-bound-name [kind : i64] [suffix : (& str)]) : String
  (cat.str-cat
    (match kind
      [0 "__preinit_array_"]
      [1 "__init_array_"]
      [_ "__fini_array_"])
    suffix))

;; `__{preinit,init,fini}_array_{start,end}`, equal when an array is empty.
(define (provide-array-bounds! [g : (&mut graph.Graph)]) : graph.Status
  (for [kind (iterator.range 0 3)]
    (try
      (provide-boundary!
        g
        (array-bound-name kind "start")
        (input.array-first kind)
        0))
    (try
      (provide-boundary!
        g
        (array-bound-name kind "end")
        (- (input.array-first kind) 1)
        0)))
  (Ok))

;; The distinct names `X`, C identifiers, whose `__start_X` or `__stop_X` an
;; input references: the few GNU start/stop runs a link can define.
(define (bound-names [g : (& r graph.Graph)]) : name_vec.Vec
  (let
    [out : name_vec.Vec (name_vec.new)]
    (for [i (iterator.range 0 g.symbols.len)]
      (let
        [sym : (& r graph.LinkSymbol) (& (array-ref g.symbols.slots i))]
        [prefix : i64
          (cond
            [(not (and sym.global (= sym.section graph.undefined))) 0]
            [(string.is-string-prefix-at (& sym.name) "__start_" 0) 8]
            [(string.is-string-prefix-at (& sym.name) "__stop_" 0) 7]
            [else 0])]
        (when
          (and (> prefix 0) (referenced? g (& sym.name)))
          (let
            [name : String
              (string.substring
                (& sym.name)
                prefix
                (- (string.string-length (& sym.name)) prefix))]
            (when
              (and (c-identifier? (& name)) (not (named? (& out) (& name))))
              (name_vec.push-ref! (&mut out) name))))))
    out))

(define (named? [names : (& r name_vec.Vec)] [name : (& str)]) : bool
  (any? [entry (name_vec.view names)]
    (string.eq entry name)))

;; Whether section `i` is in a bounded class and named in `names`.
(define (bounded-in?
  [g : (& r graph.Graph)]
  [names : (& n name_vec.Vec)]
  [i : i64]) : bool
  (and
    (bounded-class? (array-ref g.sections.slots i).class)
    (named? names (& (array-ref g.sections.slots i).name))))

;; The live sections of `name` in a bounded class: the first, the last and
;; their class, or a first of -1 when there is none and a class of -1 when
;; they span classes.
(defstruct Run
  (first i64)
  (last i64)
  (class i64))

(define (run-of [g : (& r graph.Graph)] [name : (& str)]) : Run
  (let
    [run : Run (Run -1 -1 0)]
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [s : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (and
            (graph.live? g i)
            (bounded-class? s.class)
            (string.eq (& s.name) name))
          (cond
            [(< run.first 0) (set! run (Run i i s.class))]
            [(!= s.class run.class) (set! run (Run run.first i -1))]
            [else (set! run.last i)]))))
    run))

;; GNU's `__start_<name>`/`__stop_<name>` for each referenced name of live
;; sections: the start of the run of its sections (`place-sections!`) and the
;; end of the last. As with GNU ld, an input's own definition wins and only a
;; referenced name is defined. A name whose sections span output classes has
;; no single run and fails closed.
(define (provide-section-bounds! [g : (&mut graph.Graph)]) : graph.Status
  (let
    [names : name_vec.Vec (bound-names g)]
    (for [name (name_vec.view (& names))]
      (let
        [run : Run (run-of g name)]
        [start : String (cat.str-cat "__start_" (string.copy name))]
        [stop : String (cat.str-cat "__stop_" (string.copy name))]
        (when
          (and (>= run.first 0) (< run.class 0))
          (return
            (Err
              (cat.str-cat
                "sections named "
                (string.copy name)
                " span output classes; "
                start
                " has no single range"))))
        (when
          (>= run.first 0)
          (when
            (referenced? g (& start))
            (try (provide-boundary! g start run.first 0)))
          (when
            (referenced? g (& stop))
            (try
              (provide-boundary!
                g
                stop
                run.last
                (array-ref g.sections.slots run.last).size)))))))
  (Ok))

;; The linker boundaries of a C-class link: the constructor arrays' and every
;; referenced C-identifier section's.
(define (provide-boundaries! [g : (&mut graph.Graph)]) : graph.Status
  (try (provide-array-bounds! g))
  (provide-section-bounds! g))

;; Section GC keeps every section named `X` when an input references
;; `__start_X` or `__stop_X`, as GNU ld does without -z start-stop-gc.
(define (retain-bounded! [g : (&mut graph.Graph)]) : unit
  (let
    [names : name_vec.Vec (bound-names g)]
    (when
      (> names.len 0)
      (for [i (iterator.range 0 g.sections.len)]
        (when (bounded-in? g (& names) i) (graph.root! g i (gc.Retain)))))))

(define (referenced? [g : (& graph.Graph)] [name : (& str)]) : bool
  (let
    [at : i64 (graph.global g name)]
    (or (= at graph.undefined) (= at graph.weak-undefined))))

;; The names `provide-boundaries!` may define, for provider selection to
;; treat as defined by the output: the arrays' and those of each referenced
;; start/stop name that names a section.
(define (boundary-names [g : (& r graph.Graph)]) : (__tl_dyn-array String)
  (let
    [names : name_vec.Vec (bound-names g)]
    [out : name_vec.Vec (name_vec.new)]
    (for [kind (iterator.range 0 3)]
      (name_vec.push-ref! (&mut out) (array-bound-name kind "start"))
      (name_vec.push-ref! (&mut out) (array-bound-name kind "end")))
    (for [name (name_vec.view (& names))]
      (when
        (any? [i (iterator.range 0 g.sections.len)]
          (and
            (bounded-class? (array-ref g.sections.slots i).class)
            (string.eq (& (array-ref g.sections.slots i).name) name)))
        (name_vec.push-ref!
          (&mut out)
          (cat.str-cat "__start_" (string.copy name)))
        (name_vec.push-ref!
          (&mut out)
          (cat.str-cat "__stop_" (string.copy name)))))
    (let
      [result : (__tl_dyn-array String) (__tl_make-array String out.len)]
      [k : i64 0]
      (for [name (name_vec.view (& out))]
        (set! (array-ref result k) (string.copy name))
        (+= k 1))
      result)))

;; The static profile emits no SHT_*_ARRAY output sections: its start code
;; walks each array through `__<kind>_array_start/end`, so the arrays are runs
;; at the start of `.data` and the class and section-header tables stay as
;; they are. `placed` marks the sections the runs took.
(define (place-arrays!
  [g : (&mut graph.Graph)]
  [p : (&mut Plan)]
  [placed : (&mut (__tl_dyn-array bool))]
  [start : i64]) : Placement
  ;; Numeric priorities ascend whatever their digit count, unprioritized
  ;; entries follow, and input order breaks ties; see `graph.add-init-array!`.
  (array_sort.sort! (&mut g.init-arrays))
  (let
    [cursor : i64 start]
    (for [kind (iterator.range 0 3)]
      (let
        [empty : bool true]
        (for [i (iterator.range 0 g.init-arrays.len)]
          (let
            [key : i64 (array-ref g.init-arrays.slots i)]
            [section : i64 (graph.array-key-section key)]
            (when
              (and (= (graph.array-key-kind key) kind) (graph.live? g section))
              (set! cursor (try (place! g section cursor)))
              (when
                empty
                (set!
                  (array-ref p.arrays kind).start
                  (array-ref g.sections.slots section).offset)
                (set! empty false))
              (set! (array-ref placed section) true))))
        (when empty (set! (array-ref p.arrays kind).start cursor))
        (set! (array-ref p.arrays kind).end cursor)))
    (Ok cursor)))

(define (placeable?
  [g : (& graph.Graph)]
  [class : i64]
  [placed : (& (__tl_dyn-array bool))]
  [i : i64]) : bool
  (and
    (graph.live? g i)
    (= (array-ref g.sections.slots i).class class)
    (not (and (< i (array-length placed)) (array-ref placed i)))))

;; Input order, except that the sections named after a C identifier follow
;; the first of their name, as GNU ld's output sections do, so
;; `__start_<name>` and `__stop_<name>` bound one run (`provide-section-bounds!`).
(define (place-sections!
  [g : (&mut graph.Graph)]
  [class : i64]
  [placed : (& (__tl_dyn-array bool))]
  [start : i64]) : Placement
  (let
    [cursor : i64 start]
    [grouped : (__tl_dyn-array bool) (__tl_make-array bool g.sections.len)]
    (for [i (iterator.range 0 g.sections.len)]
      (when
        (and (placeable? g class placed i) (not (array-ref grouped i)))
        (set! cursor (try (place! g i cursor)))
        (when
          (c-identifier? (& (array-ref g.sections.slots i).name))
          (for [j (iterator.range (+ i 1) g.sections.len)]
            (when
              (and
                (placeable? g class placed j)
                (string.eq
                  (& (array-ref g.sections.slots j).name)
                  (& (array-ref g.sections.slots i).name)))
              (set! (array-ref grouped j) true)
              (set! cursor (try (place! g j cursor))))))))
    (Ok cursor)))

;; Text in a dynamic image starts with the `.init` run, then the `.fini` run,
;; each in input order as GNU ld's output sections are: crti's `_init` and
;; `_fini` prologues fall through into crtn's epilogues. The image fills
;; alignment gaps with zeros, not GNU ld's NOPs, so a gap inside a run, which
;; a prologue would fall into, fails closed.
(define (place-text! [g : (&mut graph.Graph)] [start : i64]) : Placement
  (let
    [placed : (__tl_dyn-array bool) (__tl_make-array bool g.sections.len)]
    [runs : (Array String 2) (array ".init" ".fini")]
    [cursor : i64 start]
    (for [k (iterator.range 0 2)]
      (let
        [first : bool true]
        (for [i (iterator.range 0 g.sections.len)]
          (when
            (and
              (placeable? g input.code (& placed) i)
              (string.eq
                (& (array-ref g.sections.slots i).name)
                (& (array-ref runs k))))
            (let
              [end : i64 (try (place! g i cursor))]
              (when
                (and
                  (not first)
                  (!= (array-ref g.sections.slots i).offset cursor))
                (return
                  (Err
                    (cat.str-cat
                      "alignment gap inside the "
                      (string.copy (& (array-ref runs k)))
                      " run: its code would fall into padding"))))
              (set! first false)
              (set! cursor end))
            (set! (array-ref placed i) true)))))
    (place-sections! g input.code (& placed) cursor)))

(define (place-class! [g : (&mut graph.Graph)] [class : i64] [start : i64]) : Placement
  (place-sections! g class (& (__tl_make-array bool 0)) start))

;; `.data` starts with the constructor array runs.
(define (place-data! [g : (&mut graph.Graph)] [p : (&mut Plan)] [start : i64]) : Placement
  (let
    [placed : (__tl_dyn-array bool) (__tl_make-array bool g.sections.len)]
    [cursor : i64 (try (place-arrays! g p (&mut placed) start))]
    (place-sections! g input.data (& placed) cursor)))

(define (plan! [g : (&mut g graph.Graph)] [entry : i64]) : ResultPlan
  (let
    [p : Plan
      (Plan
        (make-array Range 12)
        (make-array Range 3)
        6
        0
        (__tl_make-array DebugSection 0))]
    [order : (Array i64 11)
      (array
        input.rodata
        input.backtrace-map
        input.backtrace-strings
        input.unwind
        input.unwind-index
        input.sframe
        input.abort-rows
        input.code
        input.data
        input.bss
        input.tbss)]
    [zeroed? (= g.init-arrays.len 0)]
    [rw-sizes : i64 0]
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (graph.section-live? g s)
          (when
            (= s.class input.tdata)
            (return
              (Err
                (cat.str-cat
                  "initialized TLS is not written into a static image: "
                  (string.copy (& s.name))))))
          (when
            (or (<= s.class 0) (>= s.class (array-length p.ranges)))
            (return
              (Err
                (cat.str-cat
                  "live symbol in discarded or non-allocatable section: "
                  (string.copy (& s.name))))))
          (when
            (and zeroed? (or (= s.class input.data) (= s.class input.bss)))
            (set! rw-sizes (bit-or rw-sizes s.size))
            ;; Zero RELA placeholders can become nonzero during relocation.
            (when
              (= s.class input.data)
              (set!
                zeroed?
                (and
                  (< s.first-edge 0)
                  (= (array-length s.bytes) s.size)
                  (all? [k (iterator.range 0 s.size)]
                    (= (array-ref s.bytes k) (cast 0 : u8)))))))
          (when
            (> s.alignment (array-ref p.ranges s.class).alignment)
            (set! (array-ref p.ranges s.class).alignment s.alignment)))))
    ;; GNU strip ends RW at the last non-TLS byte. From a page boundary,
    ;; power-of-two alignments preserve TLS alignment if every size does.
    ;; Their bitwise union tests this in any placement order.
    (when
      (and
        zeroed?
        (> rw-sizes 0)
        (= rw-sizes (align rw-sizes (array-ref p.ranges input.tbss).alignment)))
      (set! (array-ref order 7) input.data)
      (set! (array-ref order 8) input.bss)
      (set! (array-ref order 9) input.tbss)
      (set! (array-ref order 10) input.code))
    (when (> (array-ref p.ranges input.tbss).alignment 0) (+= p.headers 1))
    (when
      (> (array-ref p.ranges input.unwind-index).alignment 0)
      (+= p.headers 1))
    (when (> (array-ref p.ranges input.sframe).alignment 0) (+= p.headers 1))
    (let
      [cursor : i64 (+ 112 (* 56 p.headers))]
      (for [pos (iterator.range 0 11)]
        (let
          [class : i64 (array-ref order pos)]
          [a : i64 (array-ref p.ranges class).alignment]
          (when
            (or (= class input.code) (= class input.data))
            (set! cursor (align cursor page)))
          (set! cursor (align cursor a))
          (set! (array-ref p.ranges class).start cursor)
          ;; Empty arrays still have equal start and end boundaries.
          (when
            (= class input.data)
            (for [kind (iterator.range 0 3)]
              (set! (array-ref p.arrays kind) (Range cursor cursor 0))))
          (when
            (> a 0)
            (set!
              cursor
              (try
                (if (= class input.data)
                  (place-data! g (&mut p) cursor)
                  (place-class! g class cursor)))))
          (set! (array-ref p.ranges class).end cursor))))
    (let
      [s : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots entry))]
      [sec : (& g graph.LinkSection) (& (array-ref g.sections.slots s.section))]
      (unless
        (and (= sec.class input.code) (< s.value sec.size))
        (return (Err "_tl_start outside executable section")))
      (set! p.entry (+ image-base (+ sec.offset s.value))))
    (let
      [tls : Range (array-ref p.ranges input.tbss)]
      (when
        (or
          (> tls.alignment 16)
          (> (align (- tls.end tls.start) tls.alignment) 4080))
        (return (Err "TLS exceeds freestanding thread block"))))
    (Ok p)))

(cfg test (import stdlib.test))
(cfg test (import stdlib.vector))
(cfg test (import (vector.vector i64) as keys))
(cfg test (import stdlib.test))

;; Priorities compare as numbers, so `.init_array.5` (5) precedes
;; `.init_array.00010` (10) and the largest accepted priority still precedes
;; unprioritized entries; equal keys keep input order within each kind.
(cfg
  test
  (test
    init-array-order
    (let
      [entries : keys.Vec (keys.new)]
      [rows : (Array (Array i64 2) 12)
        (array
          (array 1 -1)
          (array 1 10)
          (array 1 5)
          (array 1 200)
          (array 1 -1)
          (array 1 200)
          (array 1 65535)
          (array 0 -1)
          (array 2 101)
          (array 2 -1)
          (array 2 101)
          (array 1 (- graph.array-priority-limit 1)))]
      (for [row rows]
        (keys.push-ref!
          (&mut entries)
          (graph.array-key entries.len (array-ref row 0) (array-ref row 1))))
      (array_sort.sort! (&mut entries))
      (let
        [want : (Array i64 12) (array 7 2 1 3 5 6 11 0 4 8 10 9)]
        (for [i (iterator.range 0 12)]
          (test.assert-i64-eq
            (graph.array-key-section (array-ref entries.slots i))
            (array-ref want i)
            "constructor array order"))))))

(cfg
  test
  (define (bounds-section!
    [g : (&mut graph.Graph)]
    [name : (& str)]
    [class : i64]) : i64
    (let
      [index : i64 g.sections.len]
      (graph.add-section!
        g
        (graph.LinkSection
          (string.copy name)
          class
          8
          8
          (__tl_make-array u8 8)
          -1
          -1
          0))
      index)))

(cfg
  test
  (define (bounds-ref! [g : (&mut graph.Graph)] [name : (& str)]) : unit
    (match (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        graph.undefined
        0
        true
        false
        false
        false
        16
        0
        0))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add reference")])))

;; GNU's start/stop names: C identifiers only. A referenced name's sections
;; are retained and run together around other sections; one whose sections
;; span output classes fails closed.
(cfg
  test
  (test
    c-identifier-section-bounds
    (test.assert-true (c-identifier? "my_sec1") "identifier")
    (test.assert-false (c-identifier? ".data") "dotted")
    (test.assert-false (c-identifier? "1sec") "leading digit")
    (test.assert-false (c-identifier? "") "empty")
    (let
      [g : graph.Graph (graph.new)]
      [a : i64 (bounds-section! (&mut g) "mysec" input.data)]
      [other : i64 (bounds-section! (&mut g) "other" input.data)]
      [b : i64 (bounds-section! (&mut g) "mysec" input.data)]
      (bounds-ref! (&mut g) "__start_mysec")
      (bounds-ref! (&mut g) "__stop_mysec")
      (graph.resolve-winners! (&mut g))
      (retain-bounded! (&mut g))
      (match (graph.mark! (&mut g))
        [(Ok) unit]
        [(Err why) (test.assert-owned-string-eq why "" "mark")])
      (test.assert-true (graph.live? (& g) b) "a referenced run is retained")
      (test.assert-false (graph.live? (& g) other) "others are collected")
      (match (place-sections!
        (&mut g)
        input.data
        (& (__tl_make-array bool 0))
        0)
        [(Ok end) (test.assert-i64-eq end 16 "the run is contiguous")]
        [(Err why) (test.assert-owned-string-eq why "" "place")])
      (match (provide-section-bounds! (&mut g))
        [(Ok) unit]
        [(Err why) (test.assert-owned-string-eq why "" "provide")])
      (graph.resolve-winners! (&mut g))
      (let
        [start : i64 (graph.global (& g) "__start_mysec")]
        [stop : i64 (graph.global (& g) "__stop_mysec")]
        (test.assert-i64-eq
          (array-ref g.symbols.slots start).section
          a
          "__start_mysec at the first")
        (test.assert-i64-eq
          (array-ref g.symbols.slots stop).section
          b
          "__stop_mysec at the last")
        (test.assert-i64-eq
          (array-ref g.symbols.slots stop).value
          8
          "past its end")))
    (let
      [g : graph.Graph (graph.new)]
      [_a : i64 (bounds-section! (&mut g) "mysec" input.data)]
      [_b : i64 (bounds-section! (&mut g) "mysec" input.rodata)]
      (bounds-ref! (&mut g) "__start_mysec")
      (graph.resolve-winners! (&mut g))
      (retain-bounded! (&mut g))
      (match (graph.mark! (&mut g))
        [(Ok) unit]
        [(Err why) (test.assert-owned-string-eq why "" "mark")])
      (match (provide-section-bounds! (&mut g))
        [(Ok) (test.assert-true false "a run across classes was bounded")]
        [(Err why)
          (test.assert-true (string.contains (& why) "span output classes") why)]))))

;; crti's `.init` (22 bytes) runs straight into crtn's; a later 4-aligned
;; piece would leave a gap the prologue falls into, which fails closed.
(cfg
  test
  (test
    init-run-gap
    (let
      [g : graph.Graph (graph.new)]
      [prologue : i64 g.sections.len]
      (graph.add-section!
        (&mut g)
        (graph.LinkSection
          ".init"
          input.code
          4
          22
          (__tl_make-array u8 22)
          -1
          -1
          0))
      (graph.add-section!
        (&mut g)
        (graph.LinkSection
          ".init"
          input.code
          1
          5
          (__tl_make-array u8 5)
          -1
          -1
          0))
      (graph.root! (&mut g) prologue (gc.Entry))
      (graph.root! (&mut g) (+ prologue 1) (gc.Entry))
      (match (graph.mark! (&mut g))
        [(Ok) unit]
        [(Err why) (test.assert-owned-string-eq why "" "mark")])
      (match (place-text! (&mut g) 0)
        [(Ok end) (test.assert-i64-eq end 27 "a contiguous run")]
        [(Err why) (test.assert-owned-string-eq why "" "contiguous run")])
      (set! (array-ref g.sections.slots (+ prologue 1)).alignment 4)
      (match (place-text! (&mut g) 0)
        [(Ok _) (test.assert-true false "a run with a gap was placed")]
        [(Err why)
          (test.assert-true
            (string.contains (& why) "alignment gap inside the .init run")
            why)]))))

;; An input's own `__start_mysec` wins over the linker's, as with GNU ld; the
;; still-referenced `__stop_mysec` is defined and keeps `mysec` live.
(cfg
  test
  (test
    input-defined-section-bound
    (let
      [g : graph.Graph (graph.new)]
      [a : i64 (bounds-section! (&mut g) "mysec" input.data)]
      (match (graph.add-symbol!
        (&mut g)
        (graph.LinkSymbol "__start_mysec" a 4 true false false false 16 0 0))
        [(Ok) unit]
        [(Err why) (test.assert-owned-string-eq why "" "add definition")])
      (bounds-ref! (&mut g) "__start_mysec")
      (bounds-ref! (&mut g) "__stop_mysec")
      (graph.resolve-winners! (&mut g))
      (retain-bounded! (&mut g))
      (match (graph.mark! (&mut g))
        [(Ok) unit]
        [(Err why) (test.assert-owned-string-eq why "" "mark")])
      (test.assert-true (graph.live? (& g) a) "__stop_mysec retains mysec")
      (match (provide-section-bounds! (&mut g))
        [(Ok) unit]
        [(Err why) (test.assert-owned-string-eq why "" "provide")])
      (graph.resolve-winners! (&mut g))
      (let
        [start : i64 (graph.global (& g) "__start_mysec")]
        [stop : i64 (graph.global (& g) "__stop_mysec")]
        (test.assert-i64-eq
          (array-ref g.symbols.slots start).value
          4
          "the input's __start_mysec")
        (test.assert-i64-eq
          (array-ref g.symbols.slots stop).value
          8
          "__stop_mysec past mysec")))))