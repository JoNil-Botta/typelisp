;; Layout and relocate the selected graph for TypeLisp's non-PIE syscall ABI.
(import linker_static_graph as graph)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_input as input)
(import compiler_object_layout as layout)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)

(define image-base : i64
  4194304)
(define page : i64
  4096)
(define max-image : i64
  build_id.max-image)

;; PT_GNU_EH_FRAME follows the optional PT_TLS as the last program header.
(define gnu-eh-frame : i64
  1685382480)

(defstruct Range
  (start i64)
  (end i64)
  (alignment i64))

(defstruct DebugSection
  (slot i64)
  (bytes (__tl_dyn-array u8)))

(defstruct Plan
  (ranges (Array Range 11))
  (headers i64)
  (entry i64)
  (debug (__tl_dyn-array DebugSection)))

(defenum ResultPlan
  (Ok Plan)
  (Err String))

(define (last-class [p : (& Plan)]) : i64
  (cond
    [(> (array-ref p.ranges input.unwind-index).alignment 0) input.unwind-index]
    [(> (array-ref p.ranges input.unwind).alignment 0) input.unwind]
    [(> (array-ref p.ranges input.backtrace-map).alignment 0)
      input.backtrace-strings]
    [else input.tbss]))

(define (boundary-class [section : i64]) : i64
  (cond
    [(or (= section input.first-row) (= section input.past-rows))
      input.abort-rows]
    [(or (= section input.first-map) (= section input.past-map))
      input.backtrace-map]
    [(or (= section input.first-string) (= section input.past-string))
      input.backtrace-strings]
    [else 0]))

(define (boundary-address [p : (& Plan)] [section : i64]) : i64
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

(define (place-class! [g : (&mut graph.Graph)] [class : i64] [start : i64]) : Placement
  (let
    [cursor : i64 start]
    (for [i (iterator.range 0 g.sections.len)]
      (when
        (and (graph.live? g i) (= (array-ref g.sections.slots i).class class))
        (set! cursor (align cursor (array-ref g.sections.slots i).alignment))
        (set! (array-ref g.sections.slots i).offset cursor)
        (+= cursor (array-ref g.sections.slots i).size)
        (when
          (> cursor max-image)
          (return
            (Err (graph.capacity! g "static ELF image exceeds layout limit"))))))
    (Ok cursor)))

(define (plan! [g : (&mut g graph.Graph)] [entry : i64]) : ResultPlan
  (let
    [p : Plan (Plan (make-array Range 11) 6 0 (__tl_make-array DebugSection 0))]
    [order : (Array i64 10)
      (array
        input.rodata
        input.backtrace-map
        input.backtrace-strings
        input.unwind
        input.unwind-index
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
    (let
      [cursor : i64 (+ 112 (* 56 p.headers))]
      (for [pos (iterator.range 0 10)]
        (let
          [class : i64 (array-ref order pos)]
          [a : i64 (array-ref p.ranges class).alignment]
          (when
            (or (= class input.code) (= class input.data))
            (set! cursor (align cursor page)))
          (set! cursor (align cursor a))
          (set! (array-ref p.ranges class).start cursor)
          (when (> a 0) (set! cursor (try (place-class! g class cursor))))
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