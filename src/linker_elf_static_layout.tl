;; Layout and relocate the selected graph for TypeLisp's non-PIE syscall ABI.
(import linker_static_graph as graph)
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
  268435456)

(defstruct Range
  (start i64)
  (end i64)
  (alignment i64))

(defstruct Plan
  (ranges (Array Range 7))
  (headers i64)
  (entry i64))

(defenum ResultPlan
  (Ok Plan)
  (Err String))

(define (align [n : i64] [a : i64]) : i64
  (layout.compiler-object-layout-align-offset n a))

(define (plan! [g : (&mut g graph.Graph)] [entry : i64]) : ResultPlan
  (let
    [p : Plan (Plan (make-array Range 7) 6 0)]
    [order : (Array i64 6)
      (array
        input.rodata
        input.abort-rows
        input.code
        input.data
        input.bss
        input.tbss)]
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          s.live
          (when
            (= s.class 0)
            (return
              (Err
                (cat.str-cat
                  "live symbol in discarded or non-allocatable section: "
                  (string.copy (& s.name))))))
          (when
            (> s.alignment (array-ref p.ranges s.class).alignment)
            (set! (array-ref p.ranges s.class).alignment s.alignment)))))
    (when (> (array-ref p.ranges input.tbss).alignment 0) (+= p.headers 1))
    (let
      [cursor : i64 (+ 112 (* 56 p.headers))]
      (for [pos (iterator.range 0 6)]
        (let
          [class : i64 (array-ref order pos)]
          [a : i64 (array-ref p.ranges class).alignment]
          (when
            (or (= class input.code) (= class input.data))
            (set! cursor (align cursor page)))
          (set! cursor (align cursor a))
          (set! (array-ref p.ranges class).start cursor)
          (for [i (iterator.range 0 g.sections.len)]
            (when
              (and
                (array-ref g.sections.slots i).live
                (= (array-ref g.sections.slots i).class class))
              (set!
                cursor
                (align cursor (array-ref g.sections.slots i).alignment))
              (set! (array-ref g.sections.slots i).offset cursor)
              (+= cursor (array-ref g.sections.slots i).size)
              (when
                (> cursor max-image)
                (return
                  (Err
                    (graph.capacity! g "static ELF image exceeds layout limit"))))))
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