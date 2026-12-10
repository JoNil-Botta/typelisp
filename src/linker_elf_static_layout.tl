;; Layout and relocate the selected graph for TypeLisp's non-PIE syscall ABI.
(import linker_static_graph as graph)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_input as input)
(import compiler_object_layout as layout)
(import stdlib.iterator)
(import stdlib.sort)
(import (sort.vec i64) as array_sort)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)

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

;; The ELF section type of an output class: NOBITS, SHT_GNU_SFRAME or PROGBITS.
(define (section-type [class : i64]) : i64
  (cond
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

(define (boundary-address [p : (& Plan)] [section : i64]) : i64
  (when
    (= (boundary-class section) input.data)
    (let
      [offset : i64 (- input.first-array section)]
      [r : Range (array-ref p.arrays (/ offset 2))]
      (return
        (+
          image-base
          (if (= (% offset 2) 0)
            r.start
            r.end)))))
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

(define (place-sections!
  [g : (&mut graph.Graph)]
  [class : i64]
  [placed : (& (__tl_dyn-array bool))]
  [start : i64]) : Placement
  (let
    [cursor : i64 start]
    (for [i (iterator.range 0 g.sections.len)]
      (when
        (and
          (graph.live? g i)
          (= (array-ref g.sections.slots i).class class)
          (not (and (< i (array-length placed)) (array-ref placed i))))
        (set! cursor (try (place! g i cursor)))))
    (Ok cursor)))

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
            (> s.alignment (array-ref p.ranges s.class).alignment)
            (set! (array-ref p.ranges s.class).alignment s.alignment)))))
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