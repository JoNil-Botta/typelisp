;; Read back the serialized headers before granting the caller executable bytes.
(import linker_elf_static_layout as layout)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import stdlib.byte_reader as reader)
(import stdlib.byte_le as le)
(import stdlib.crypto_sha256 as sha)
(import stdlib.iterator)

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
        (= (le.read-u16 image 60) 10)
        (= (le.read-u16 image 62) 9))
      (return (Err "invalid static ELF header")))
    (let
      [sh : i64 (le.read-u64 image 40)]
      [note : i64 (+ 64 (* p.headers 56))]
      [last-end : i64 0]
      [kinds : (Array i64 7) (array 6 1 1 1 1685382481 4 7)]
      [permissions : (Array i64 7) (array 4 4 5 6 6 4 4)]
      (unless
        (and
          (or (= p.headers 6) (= p.headers 7))
          (reader.range-present? n note 48)
          (= sh (- n 640))
          (>= sh (+ note 48))
          (= (% sh 8) 0))
        (return (Err "invalid static ELF header table span")))
      (for [i (iterator.range 0 p.headers)]
        (let
          [at : i64 (+ 64 (* i 56))]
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
                  (= file 48)
                  (= mem 48))
                (return (Err "invalid build ID note segment")))]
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
      (for [i (iterator.range 1 7)]
        (let
          [at : i64 (+ sh (* i 64))]
          [r : (& p layout.Range) (& (array-ref p.ranges i))]
          [a : i64
            (if (> r.alignment 0)
              r.alignment
              1)]
          [file-backed : bool (< i input.bss)]
          [perms : (Array i64 7) (array 0 6 2 2 3 3 1027)]
          (unless
            (and
              (=
                (le.read-u32 image (+ at 4))
                (if file-backed
                  1
                  8))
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
              (cond [(= i input.code) 2] [(>= i input.data) 3] [else 1])]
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
        [at : i64 (+ sh (* 7 64))]
        (unless
          (and
            (= (le.read-u32 image (+ at 4)) 7)
            (= (le.read-u64 image (+ at 8)) 2)
            (= (le.read-u64 image (+ at 16)) (+ layout.image-base note))
            (= (le.read-u64 image (+ at 24)) note)
            (= (le.read-u64 image (+ at 32)) 48)
            (= (le.read-u32 image note) 4)
            (= (le.read-u32 image (+ note 4)) 32)
            (= (le.read-u32 image (+ note 8)) 3)
            (= (le.read-u32 image (+ note 12)) 5590599))
          (return (Err "invalid GNU build ID note"))))
      (let
        [sym : i64 (+ sh 512)]
        [str : i64 (+ sh 576)]
        [so : i64 (le.read-u64 image (+ sym 24))]
        [sz : i64 (le.read-u64 image (+ sym 32))]
        [st : i64 (le.read-u64 image (+ str 24))]
        [ss : i64 (le.read-u64 image (+ str 32))]
        (unless
          (and
            (= (le.read-u32 image (+ sym 4)) 2)
            (= (le.read-u32 image (+ sym 40)) 9)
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
                [(and (>= index 1) (<= index 6))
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

(define (seal! [image : (&mut (__tl_dyn-array u8))] [p : (& layout.Plan)]) : graph.Status
  (try (structure image p))
  ;; The allocated note has an all-zero descriptor until the complete file,
  ;; including its symbol and section tables, has been serialized.
  (let
    [state : sha.Sha256State (sha.new)]
    [descriptor : i64 (+ 80 (* p.headers 56))]
    (match (unsafe
      (sha.update-from-pointer!
        (&mut state)
        (ptr-cast (__tl_array-data (deref image)) : (Ptr u8))
        (array-length image)))
      [(Sha256UpdateErr _) (return (Err "cannot hash ELF image"))]
      [(Sha256UpdateOk) unit])
    (match (sha.finalize! (&mut state))
      [(Sha256FinalizeErr _) (Err "cannot finalize ELF build ID")]
      [(Sha256FinalizeOk digest)
        (for [i (iterator.range 0 32)]
          (set!
            (array-ref image (+ descriptor i))
            (sha.digest-byte (& digest) i)))
        (Ok)])))