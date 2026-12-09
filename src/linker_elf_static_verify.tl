;; Read back the serialized headers before granting the caller executable bytes.
(import linker_elf_static_dwarf_profile as dwarf)
(import linker_elf_static_layout as layout)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import stdlib.byte_reader as reader)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)

(define (load-span?
  [p : (& p layout.Plan)]
  [i : i64]
  [offset : i64]
  [file : i64]
  [memory : i64]) : bool
  (let
    [text : (& p layout.Range) (& (array-ref p.ranges input.code))]
    [data : (& p layout.Range) (& (array-ref p.ranges input.data))]
    (cond
      [(= i 1)
        (and
          (= offset 0)
          (= file (array-ref p.ranges input.abort-rows).end)
          (= memory file))]
      [(= i 2)
        (and
          (= offset text.start)
          (= file (- text.end text.start))
          (= memory file))]
      [else
        (and
          (= offset data.start)
          (= file (- data.end data.start))
          (= memory (- (array-ref p.ranges input.tbss).end data.start)))])))

(define (structure [image : (& i (__tl_dyn-array u8))] [p : (& p layout.Plan)]) : graph.Status
  (let
    [n : i64 (array-length image)]
    (unless
      (and
        (>= n 64)
        (= (le.read-u64 image 0) 282584257676671)
        (= (le.read-u64 image 8) 0)
        (= (le.read-u16 image 16) 2)
        (= (le.read-u16 image 18) 62)
        (= (le.read-u32 image 20) 1)
        (= (le.read-u64 image 24) p.entry)
        (= (le.read-u64 image 32) 64)
        (= (le.read-u16 image 52) 64)
        (= (le.read-u16 image 54) 56)
        (= (le.read-u16 image 56) p.headers)
        (= (le.read-u16 image 58) 64)
        (=
          (le.read-u16 image 60)
          (+ (+ (layout.last-class p) 4) (array-length p.debug)))
        (=
          (le.read-u16 image 62)
          (+ (+ (layout.last-class p) 3) (array-length p.debug))))
      (return (Err "invalid static ELF header")))
    (let
      [sh : i64 (le.read-u64 image 40)]
      [note : i64 (+ 64 (* p.headers 56))]
      [last-end : i64 0]
      [tls? : bool (> (array-ref p.ranges input.tbss).alignment 0)]
      [index? : bool (> (array-ref p.ranges input.unwind-index).alignment 0)]
      [sframe? : bool (> (array-ref p.ranges input.sframe).alignment 0)]
      [kinds : (Array i64 9)
        (array 6 1 1 1 1685382481 4 7 layout.gnu-eh-frame layout.gnu-sframe)]
      [permissions : (Array i64 9) (array 4 4 5 6 6 4 4 4 4)]
      (unless
        (and
          (=
            p.headers
            (+
              6
              (+
                (if tls?
                  1
                  0)
                (+
                  (if index?
                    1
                    0)
                  (if sframe?
                    1
                    0)))))
          (reader.range-present? n note build_id.note-size)
          (=
            sh
            (- n (* 64 (+ (+ (layout.last-class p) 4) (array-length p.debug)))))
          (>= sh (+ note build_id.note-size))
          (= (% sh 8) 0))
        (return (Err "invalid static ELF header table span")))
      (for [h (iterator.range 0 p.headers)]
        (let
          [at : i64 (+ 64 (* h 56))]
          ;; Role 7 is PT_GNU_EH_FRAME, written after the optional PT_TLS;
          ;; role 8 is PT_GNU_SFRAME, written last.
          [i : i64
            (cond
              [(and sframe? (= h (- p.headers 1))) 8]
              [(and
                  index?
                  (=
                    h
                    (-
                      p.headers
                      (if sframe?
                        2
                        1))))
                7]
              [else h])]
          [offset : i64 (le.read-u64 image (+ at 8))]
          [addr : i64 (le.read-u64 image (+ at 16))]
          [file : i64 (le.read-u64 image (+ at 32))]
          [mem : i64 (le.read-u64 image (+ at 40))]
          [a : i64 (le.read-u64 image (+ at 48))]
          (unless
            (and
              (= (le.read-u32 image at) (array-ref kinds i))
              (= (le.read-u32 image (+ at 4)) (array-ref permissions i))
              (= (le.read-u64 image (+ at 24)) addr)
              (>= mem file)
              (<= mem layout.max-image)
              (>= addr 0)
              (<= addr (+ layout.image-base layout.max-image))
              (reader.range-present? n offset file)
              (> a 0)
              (= (bit-and a (- a 1)) 0)
              (= (% addr a) (% offset a)))
            (return (Err "invalid static ELF program header")))
          (cond
            [(and (>= i 1) (<= i 3))
              (unless
                (and
                  (= a layout.page)
                  (= addr (+ layout.image-base offset))
                  (>= addr last-end))
                (return (Err "overlapping or misaligned ELF load segments")))
              (unless
                (load-span? p i offset file mem)
                (return (Err "ELF load extent differs from section plan")))
              (set! last-end (layout.align (+ addr mem) layout.page))
              (when
                (and (= i 2) (or (< p.entry addr) (>= p.entry (+ addr file))))
                (return (Err "entry outside executable load segment")))]
            [(= i 0)
              (unless
                (and
                  (= offset 64)
                  (= addr (+ layout.image-base 64))
                  (= file (* p.headers 56))
                  (= file mem))
                (return (Err "invalid PT_PHDR")))]
            [(= i 4)
              (unless
                (and (= addr 0) (= offset 0) (= mem 0))
                (return (Err "invalid PT_GNU_STACK")))]
            [(= i 5)
              (unless
                (and
                  (= offset note)
                  (= addr (+ layout.image-base note))
                  (= file build_id.note-size)
                  (= mem build_id.note-size))
                (return (Err "invalid build ID note segment")))]
            [(or (= i 7) (= i 8))
              (let
                [r : (& p layout.Range)
                  (&
                    (array-ref
                      p.ranges
                      (if (= i 7)
                        input.unwind-index
                        input.sframe)))]
                (unless
                  (and
                    (= offset r.start)
                    (= addr (+ layout.image-base r.start))
                    (= file (- r.end r.start))
                    (= mem file)
                    (= a r.alignment))
                  (return
                    (Err
                      (if (= i 7)
                        "invalid PT_GNU_EH_FRAME"
                        "invalid PT_GNU_SFRAME")))))]
            [else
              (let
                [tls : (& p layout.Range) (& (array-ref p.ranges input.tbss))]
                (unless
                  (and
                    (=
                      offset
                      (layout.align
                        (array-ref p.ranges input.data).end
                        tls.alignment))
                    (= addr (+ layout.image-base tls.start))
                    (= a tls.alignment)
                    (= file 0)
                    (= mem (- tls.end tls.start)))
                  (return (Err "invalid PT_TLS"))))])))
      (for [i (iterator.range 1 (+ (layout.last-class p) 1))]
        (let
          [at : i64 (+ sh (* i 64))]
          [r : (& p layout.Range) (& (array-ref p.ranges i))]
          [a : i64
            (if (> r.alignment 0)
              r.alignment
              1)]
          [file-backed : bool (and (!= i input.bss) (!= i input.tbss))]
          [perms : (Array i64 12) (array 0 6 2 2 3 3 1027 2 2 2 2 2)]
          (unless
            (and
              (= (le.read-u32 image (+ at 4)) (layout.section-type i))
              (= (le.read-u64 image (+ at 8)) (array-ref perms i))
              (= (le.read-u64 image (+ at 16)) (+ layout.image-base r.start))
              (=
                (le.read-u64 image (+ at 24))
                (if file-backed
                  r.start
                  (layout.align (array-ref p.ranges input.data).end a)))
              (= (le.read-u64 image (+ at 32)) (- r.end r.start))
              (= (le.read-u64 image (+ at 48)) a)
              (= (% r.start a) 0))
            (return (Err "invalid static ELF allocated section")))
          (let
            [segment : i64
              (cond
                [(= i input.code) 2]
                [(and (>= i input.data) (<= i input.tbss)) 3]
                [else 1])]
            [ph : i64 (+ 64 (* segment 56))]
            [base : i64 (- (le.read-u64 image (+ ph 16)) layout.image-base)]
            [size : i64
              (le.read-u64
                image
                (+
                  ph
                  (if file-backed
                    32
                    40)))]
            (unless
              (and (>= r.start base) (<= r.end (+ base size)))
              (return (Err "ELF section outside load segment"))))))
      (let
        [sym : i64
          (+ sh (* 64 (+ (+ (layout.last-class p) 2) (array-length p.debug))))]
        [str : i64 (+ sym 64)]
        [so : i64 (le.read-u64 image (+ sym 24))]
        [sz : i64 (le.read-u64 image (+ sym 32))]
        [st : i64 (le.read-u64 image (+ str 24))]
        [ss : i64 (le.read-u64 image (+ str 32))]
        (unless
          (and
            (= (le.read-u32 image (+ sym 4)) 2)
            (=
              (le.read-u32 image (+ sym 40))
              (+ (+ (layout.last-class p) 3) (array-length p.debug)))
            (= (le.read-u64 image (+ sym 56)) 24)
            (= (% sz 24) 0)
            (> sz 0)
            (= (le.read-u32 image (+ str 4)) 3)
            (>= so (array-ref p.ranges input.data).end)
            (reader.range-present? sh so sz)
            (= st (+ so sz))
            (reader.range-present? sh st ss)
            (> ss 0)
            (= (le.byte-le-at image st) 0)
            (= (le.byte-le-at image (- (+ st ss) 1)) 0))
          (return (Err "invalid static ELF symbol tables")))
        (let
          [cursor (array-ref p.ranges input.data).end]
          (for [i (iterator.range 0 (array-length p.debug))]
            (let
              [at (+ sh (* 64 (+ (+ (layout.last-class p) 2) i)))]
              [part : (& p layout.DebugSection) (& (array-ref p.debug i))]
              [size (array-length part.bytes)]
              [name (dwarf.name part.slot)]
              [key (le.read-u32 image at)]
              [len (string-length (& name))]
              (unless
                (and
                  (= (le.read-u32 image (+ at 4)) 1)
                  (= (le.read-u64 image (+ at 8)) 0)
                  (= (le.read-u64 image (+ at 16)) 0)
                  (= (le.read-u64 image (+ at 24)) cursor)
                  (= (le.read-u64 image (+ at 32)) size)
                  (= (le.read-u64 image (+ at 40)) 0)
                  (= (le.read-u64 image (+ at 48)) 1)
                  (= (le.read-u64 image (+ at 56)) 0)
                  (reader.range-present? so cursor size)
                  (reader.range-present? ss key (+ len 1))
                  (= (le.byte-le-at image (+ st (+ key len))) 0))
                (return (Err "invalid DWARF section header")))
              (for [j (iterator.range 0 len)]
                (unless
                  (=
                    (le.byte-le-at image (+ st (+ key j)))
                    (cast (string.char-at (& name) j) : i64))
                  (return (Err "invalid DWARF section name"))))
              (+= cursor size)))
          (unless
            (= so (layout.align cursor 8))
            (return (Err "invalid ELF metadata extent"))))
        (let
          [first : i64 (le.read-u32 image (+ sym 44))]
          (unless
            (and (>= first 1) (<= first (/ sz 24)))
            (return (Err "invalid static ELF local symbol count")))
          (for [i (iterator.range 0 (/ sz 24))]
            (let
              [at : i64 (+ so (* i 24))]
              [index : i64 (le.read-u16 image (+ at 6))]
              [value : i64 (le.read-u64 image (+ at 8))]
              [info : i64 (le.byte-le-at image (+ at 4))]
              (unless
                (and (< (le.read-u32 image at) ss) (= (< i first) (< info 16)))
                (return (Err "invalid static ELF symbol identity")))
              (cond
                [(= i 0)
                  (unless
                    (and (= index 0) (= value 0))
                    (return (Err "invalid ELF null symbol")))]
                [(= index 65521) unit]
                [(and (>= index 1) (<= index (layout.last-class p)))
                  (let
                    [r : (& p layout.Range) (& (array-ref p.ranges index))]
                    [base : i64
                      (if (= index input.tbss)
                        0
                        (+ layout.image-base r.start))]
                    (unless
                      (reader.range-present?
                        (- r.end r.start)
                        (- value base)
                        (le.read-u64 image (+ at 16)))
                      (return
                        (Err "static ELF symbol outside its output section"))))]
                [else (return (Err "invalid static ELF symbol section"))])))))
      (Ok))))