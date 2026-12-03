;; In a closed executable the generated text is the last word on helper
;; dependencies. In particular, an IR BoundsCheck may disappear in emission,
;; while a located abort, a copy thunk, or an allocator slow path can introduce
;; a reference after the IR call census. Only explicitly nominated fragments
;; are eligible for removal. All other text and data are roots.
(import stdlib.arena)
(import stdlib.hashmap)
(import stdlib.vector)
(import stdlib.iterator)
(import stdlib.runtime)
(import stdlib.string)
(import compiler_str_cat as str_cat)
(import (hashmap.hashmap i64 i64) as label_map)

;; At -O2 every generated function entry starts on a 16-byte boundary, as
;; with GCC's -falign-functions: otherwise each entry lands wherever the
;; previous function's last byte left off, and a one-byte change anywhere earlier in
;; `.text` moves every later hot loop across fetch and uop-cache lines. The
;; backend puts this line before a function's `.globl`, so `.type S` stays
;; adjacent to `S:` and the padding lies outside the symbol, its size and its
;; COFF .pdata row. Text sections pad with multi-byte NOPs. Code folding
;; below reads through it as a unit separator.
(define (function-entry-align) : String
  "    .p2align 4\n")

(define optional-begin : String
  "# typelisp optional runtime begin\n")
(define optional-end : String
  "# typelisp optional runtime end\n")
(define bundle-begin : String
  "# typelisp runtime bundle begin\n")
(define bundle-end : String
  "# typelisp runtime bundle end\n")

(define (optional-fragment [body : String]) : String
  (str_cat.str-cat optional-begin body optional-end))

(define (optional-bundle [body : String]) : String
  (str_cat.str-cat bundle-begin body bundle-end))

(define (literal-begin) : String
  "# typelisp literal bundle begin\n")

(define (literal-end) : String
  "# typelisp literal bundle end\n")

(define (literal-unit-end) : String
  "# typelisp literal unit end\n")

;; A literal unit sets each label at an interior offset of its bytes.
(define set-prefix : String
  "    .set ")

(defstruct RuntimeFragment
  (start i64)
  (end i64))

(import (vector.vector RuntimeFragment core) as fragment_vec)
(import (vector.vector i64 core) as i64_vec)

(define (line-end [data : (Ptr u8)] [start : i64] [limit : i64]) : i64
  (let
    [end : i64 start]
    (unsafe
      (while (and (< end limit) (!= (ptr-read (ptr-offset data end)) 10))
        (+= end 1)))
    (if (< end limit)
      (+ end 1)
      limit)))

(define (has-prefix?
  [data : (Ptr u8)]
  [start : i64]
  [limit : i64]
  [prefix : (& str)]) : bool
  (let
    [length : i64 (string.string-length prefix)]
    (when (> length (- limit start)) (return false))
    (unsafe
      (let
        [bytes : (Ptr u8) (string-data prefix)]
        (for [i (iterator.range 0 length)]
          (when
            (!=
              (ptr-read (ptr-offset data (+ start i)))
              (ptr-read (ptr-offset bytes i)))
            (return false)))))
    true))

(define (fast-entry? [data : (Ptr u8)] [start : i64] [end : i64]) : bool
  (and
    (or (= (- end start) 14) (= (- end start) 15))
    (has-prefix? data start end ".L_tl_alloc")
    (unsafe
      (let
        [digit : u8 (ptr-read (ptr-offset data (- end 3)))]
        (and
          (>= digit 48)
          (<= digit 57)
          (= (ptr-read (ptr-offset data (- end 2))) 58))))))

;; Runtime bundles supply one self-contained function per .globl line.
;; Allocator fast entries are object-local functions. Other labels belong to
;; the current function, including cross-entry branch targets.
(define (bundle-entry? [data : (Ptr u8)] [start : i64] [end : i64]) : bool
  (or
    (has-prefix? data start end "    .globl ")
    (fast-entry? data start end)
    (has-prefix? data start end ".L_tl_alloc_win_commit_to:")))

;; A label definition: the whole line before its newline is one symbol and a
;; colon.
(define (label-line? [data : (Ptr u8)] [start : i64] [end : i64]) : bool
  (and
    (> (- end start) 2)
    (=
      (unsafe
        (ptr-read (ptr-offset data (- end 2))))
      58)
    (= (tuple-ref (symbol-token data start end) 1) (- end 2))))

(define (record-range!
  [ranges : (&mut fragment_vec.Vec)]
  [start : i64]
  [end : i64]) : unit
  (when
    (>= start 0)
    (fragment_vec.push-ref! ranges (RuntimeFragment start end))))

;; A literal bundle holds string data and {ptr,len} headers. Each entry starts
;; at a label. The labels, `.set` interior labels, and `.ascii` record of one
;; unit of shared bytes run on until its end marker, so a unit is kept or
;; dropped whole. A header is a label and two `.quad`s.
;; Returns false when a marker is left open; nothing is pruned then.
(define (find-ranges!
  [data : (Ptr u8)]
  [length : i64]
  [ranges : (&mut fragment_vec.Vec)]) : bool
  (let
    [pos : i64 0]
    [start : i64 -1]
    [bundle : bool false]
    [literal : bool false]
    [continued : bool false]
    (while (< pos length)
      (let
        [end : i64 (line-end data pos length)]
        (cond
          [(has-prefix? data pos end (& optional-begin)) (set! start pos)]
          [(has-prefix? data pos end (& optional-end))
            (record-range! ranges start end)
            (set! start -1)]
          [(has-prefix? data pos end (& bundle-begin)) (set! bundle true)]
          [(has-prefix? data pos end (& bundle-end))
            (record-range! ranges start end)
            (set! start -1)
            (set! bundle false)]
          [(has-prefix? data pos end (& (literal-begin)))
            (set! literal true)
            (set! continued false)]
          [(has-prefix? data pos end (& (literal-unit-end)))
            (record-range! ranges start end)
            (set! start -1)
            (set! continued false)]
          [(has-prefix? data pos end (& (literal-end)))
            (record-range! ranges start pos)
            (set! start -1)
            (set! literal false)]
          [(and bundle (bundle-entry? data pos end))
            (record-range! ranges start pos)
            (set! start pos)]
          [literal
            (let
              [label? : bool (label-line? data pos end)]
              (when
                (and label? (not continued))
                (record-range! ranges start pos)
                (set! start pos))
              (set!
                continued
                (or
                  label?
                  (has-prefix? data pos end (& set-prefix))
                  (has-prefix? data pos end "    .ascii "))))]
          [else unit])
        (set! pos end)))
    (not (or bundle literal (>= start 0)))))

(define (symbol-byte? [byte : u8]) : bool
  (or
    (and (>= byte 65) (<= byte 90))
    (and (>= byte 97) (<= byte 122))
    (and (>= byte 48) (<= byte 57))
    (= byte 95)
    (= byte 46)
    (= byte 36)))

;; Only generated symbols can name a fragment. Quoted GAS symbols, including
;; argument entries containing colons, hash verbatim between their quotes.
;; A collision retains every matching fragment, so it cannot lose an edge.
(define (symbol-token [data : (Ptr u8)] [start : i64] [limit : i64]) : (Tuple
    i64
    i64)
  (unsafe
    (let
      [quoted : bool (= (ptr-read (ptr-offset data start)) 34)]
      [pos : i64
        (if quoted
          (+ start 1)
          start)]
      [hash : i64 0]
      (while (and
        (< pos limit)
        (if quoted
          (!= (ptr-read (ptr-offset data pos)) 34)
          (symbol-byte? (ptr-read (ptr-offset data pos)))))
        (set!
          hash
          (+ (* hash 131) (cast (ptr-read (ptr-offset data pos)) : i64)))
        (+= pos 1))
      (tuple
        hash
        (if (and quoted (< pos limit))
          (+ pos 1)
          pos)))))

;; Label hash -> 1 + the first entry of its chain in `owners`/`next`. A
;; colliding hash chains every fragment that defines it.
(define (index-labels!
  [data : (Ptr u8)]
  [range : RuntimeFragment]
  [fragment : i64]
  [labels : (&mut label_map.Map)]
  [owners : (&mut i64_vec.Vec)]
  [next : (&mut i64_vec.Vec)]) : unit
  (let
    [pos : i64 range.start]
    (while (< pos range.end)
      (let
        [end : i64 (line-end data pos range.end)]
        (when
          (or
            (label-line? data pos end)
            (has-prefix? data pos end (& set-prefix)))
          (let
            [hash : i64
              (tuple-ref
                (symbol-token
                  data
                  (if (label-line? data pos end)
                    pos
                    (+ pos (string.string-length (& set-prefix))))
                  end)
                0)]
            (i64_vec.push-ref! owners fragment)
            (i64_vec.push-ref! next (label_map.get-value-or (& labels) hash 0))
            (label_map.insert-ref! labels hash (i64_vec.len (& owners)))))
        (set! pos end)))))

;; Marks every fragment that defines a symbol named in [start, limit) and
;; queues the newly live ones.
(define (mark-references!
  [data : (Ptr u8)]
  [start : i64]
  [limit : i64]
  [labels : (& label_map.Map)]
  [owners : (& i64_vec.Vec)]
  [next : (& i64_vec.Vec)]
  [live : (MutPtr u8)]
  [work : (&mut i64_vec.Vec)]) : unit
  (unsafe
    (let
      [pos : i64 start]
      (while (< pos limit)
        (let
          [end : i64 (line-end data pos limit)]
          [cursor : i64 pos]
          (while (and
            (< cursor end)
            (<= (ptr-read (ptr-offset data cursor)) 32))
            (+= cursor 1))
          ;; Abort rows record the uses of each handler in the .irp list.
          (unless
            (or
              (has-prefix? data cursor end ".extern ")
              (has-prefix? data cursor end ".globl ")
              (has-prefix? data cursor end ".type ")
              (has-prefix? data cursor end ".size ")
              (has-prefix? data cursor end ".irp "))
            (while (< cursor end)
              (let
                [byte : u8 (ptr-read (ptr-offset data cursor))]
                (cond
                  [(= byte 35) (set! cursor end)]
                  [(or (= byte 34) (and (!= byte 36) (symbol-byte? byte)))
                    (let
                      [token : (Tuple i64 i64) (symbol-token data cursor end)]
                      [entry : i64
                        (label_map.get-value-or labels (tuple-ref token 0) 0)]
                      (while (> entry 0)
                        (let
                          [fragment : i64 (i64_vec.get owners (- entry 1) 0)]
                          (when
                            (= (ptr-read (ptr-offset live fragment)) 0)
                            (ptr-write! (ptr-offset live fragment) 1)
                            (i64_vec.push-ref! work fragment))
                          (set! entry (i64_vec.get next (- entry 1) 0))))
                      (set! cursor (tuple-ref token 1)))]
                  [else (+= cursor 1)]))))
          (set! pos end))))))

;; Marks the fragments reachable from the text outside every fragment and
;; returns how many are live.
(define (reachable-fragments
  [data : (Ptr u8)]
  [length : i64]
  [ranges : (& fragment_vec.Vec)]
  [live : (MutPtr u8)]) : i64
  (let
    [count : i64 (fragment_vec.len ranges)]
    [labels : label_map.Map (label_map.with-capacity (* 2 count))]
    [owners : i64_vec.Vec (i64_vec.with-capacity count)]
    [next : i64_vec.Vec (i64_vec.with-capacity count)]
    [work : i64_vec.Vec (i64_vec.with-capacity count)]
    [cursor : i64 0]
    [kept : i64 0]
    (for [index (iterator.range 0 count)]
      (index-labels!
        data
        (array-ref (fragment_vec.slots ranges) index)
        index
        (&mut labels)
        (&mut owners)
        (&mut next)))
    (for [index (iterator.range 0 count)]
      (let
        [range : RuntimeFragment (array-ref (fragment_vec.slots ranges) index)]
        (mark-references!
          data
          cursor
          range.start
          (& labels)
          (& owners)
          (& next)
          live
          (&mut work))
        (set! cursor range.end)))
    (mark-references!
      data
      cursor
      length
      (& labels)
      (& owners)
      (& next)
      live
      (&mut work))
    (while (> (i64_vec.len (& work)) 0)
      (let
        [fragment : i64 (i64_vec.get (& work) (- (i64_vec.len (& work)) 1) 0)]
        [range : RuntimeFragment
          (array-ref (fragment_vec.slots ranges) fragment)]
        (set! work.len (- work.len 1))
        (+= kept 1)
        (mark-references!
          data
          range.start
          range.end
          (& labels)
          (& owners)
          (& next)
          live
          (&mut work))))
    kept))

(unsafe
  (extern (copy-range! [dst : (MutPtr u8)] [src : (Ptr u8)] [length : i64]) : unit (:symbol "tl_memcpy_fresh")))

(define (render-kept
  [data : (Ptr u8)]
  [length : i64]
  [ranges : (& fragment_vec.Vec)]
  [live : (MutPtr u8)]) : String
  (unsafe
    (let
      [count : i64 (fragment_vec.len ranges)]
      [kept-length : i64 length]
      [start : i64 0]
      [written : i64 0]
      (for [index (iterator.range 0 count)]
        (when
          (= (ptr-read (ptr-offset live index)) 0)
          (let
            [range : RuntimeFragment
              (array-ref (fragment_vec.slots ranges) index)]
            (-= kept-length (- range.end range.start)))))
      (let
        [out : (MutPtr u8) (runtime.runtime-alloc (+ kept-length 1))]
        (for [index (iterator.range 0 count)]
          (when
            (= (ptr-read (ptr-offset live index)) 0)
            (let
              [range : RuntimeFragment
                (array-ref (fragment_vec.slots ranges) index)]
              [span : i64 (- range.start start)]
              (copy-range!
                (ptr-offset out written)
                (ptr-offset data start)
                span)
              (+= written span)
              (set! start range.end))))
        (copy-range!
          (ptr-offset out written)
          (ptr-offset data start)
          (- length start))
        (ptr-write! (ptr-offset out kept-length) 0)
        (string-from-bytes (ptr-cast out : (Ptr u8)) kept-length)))))

(define (prune-skip-fragment?
  [ranges : (& fragment_vec.Vec)]
  [live : (MutPtr u8)]
  [f : i64]
  [pos : i64]) : bool
  (or
    (!=
      (unsafe
        (ptr-read (ptr-offset live f)))
      0)
    (let
      [frag : RuntimeFragment (array-ref (fragment_vec.slots ranges) f)]
      (<= frag.end pos))))

(define (prune-map-offset
  [ranges : (& fragment_vec.Vec)]
  [live : (MutPtr u8)]
  [count : i64]
  [f : i64]
  [removed : i64]
  [pos : i64]) : i64
  (if (and
    (< f count)
    (=
      (unsafe
        (ptr-read (ptr-offset live f)))
      0))
    (let
      [frag : RuntimeFragment (array-ref (fragment_vec.slots ranges) f)]
      (if (< frag.start pos)
        (- frag.start removed)
        (- pos removed)))
    (- pos removed)))

;; Updates sorted, non-overlapping [start, end) byte ranges in place for the
;; text produced by deleting every fragment in `ranges` whose `live` byte is 0.
;; Ranges completely contained inside deleted fragments collapse to [0, 0).
(define (remap-ranges-after-prune!
  [ranges : (& fragment_vec.Vec)]
  [live : (MutPtr u8)]
  [range-count : i64]
  [range-starts : (&mut (__tl_dyn-array i64))]
  [range-ends : (&mut (__tl_dyn-array i64))]) : unit
  (let
    [count : i64 (fragment_vec.len ranges)]
    [f : i64 0]
    [removed : i64 0]
    (for [r (iterator.range 0 range-count)]
      (let
        [rs : i64 (array-ref range-starts r)]
        [re : i64 (array-ref range-ends r)]
        (if (<= re rs)
          (begin
            (set! (array-ref range-starts r) 0)
            (set! (array-ref range-ends r) 0))
          (begin
            (while (and (< f count) (prune-skip-fragment? ranges live f rs))
              (when
                (=
                  (unsafe
                    (ptr-read (ptr-offset live f)))
                  0)
                (let
                  [frag : RuntimeFragment
                    (array-ref (fragment_vec.slots ranges) f)]
                  (+= removed (- frag.end frag.start))))
              (+= f 1))
            (let
              [new-rs : i64 (prune-map-offset ranges live count f removed rs)]
              (while (and (< f count) (prune-skip-fragment? ranges live f re))
                (when
                  (=
                    (unsafe
                      (ptr-read (ptr-offset live f)))
                    0)
                  (let
                    [frag : RuntimeFragment
                      (array-ref (fragment_vec.slots ranges) f)]
                    (+= removed (- frag.end frag.start))))
                (+= f 1))
              (let
                [new-re : i64 (prune-map-offset ranges live count f removed re)]
                (if (< new-rs new-re)
                  (begin
                    (set! (array-ref range-starts r) new-rs)
                    (set! (array-ref range-ends r) new-re))
                  (begin
                    (set! (array-ref range-starts r) 0)
                    (set! (array-ref range-ends r) 0)))))))))))

(define (prune-with-ranges!
  [asm : String]
  [range-count : i64]
  [range-starts : (&mut (__tl_dyn-array i64))]
  [range-ends : (&mut (__tl_dyn-array i64))]) : String
  (let
    [data : (Ptr u8)
      (unsafe
        (string-data (& asm)))]
    [length : i64 (string.string-length (& asm))]
    [ranges : fragment_vec.Vec (fragment_vec.with-capacity 64)]
    [closed : bool (find-ranges! data length (&mut ranges))]
    [count : i64 (fragment_vec.len (& ranges))]
    (if (or (not closed) (= count 0))
      asm
      (let
        [live : (MutPtr u8) (runtime.runtime-alloc count)]
        (for [index (iterator.range 0 count)]
          (unsafe
            (ptr-write! (ptr-offset live index) 0)))
        (let
          [kept : i64
            (with-arena
              scratch
              (reachable-fragments data length (& ranges) live))]
          (if (= kept count)
            asm
            (begin
              (when
                (> range-count 0)
                (remap-ranges-after-prune!
                  (& ranges)
                  live
                  range-count
                  range-starts
                  range-ends))
              (render-kept data length (& ranges) live))))))))

(define (prune [asm : String]) : String
  (let
    [empty-starts : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [empty-ends : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (prune-with-ranges! asm 0 (&mut empty-starts) (&mut empty-ends))))

;; -Os cross-function epilogue interning. A return tail is the run of
;; stack-releasing instructions (`addq $N, %rsp`, `popq %reg`, `leave`) that
;; ends in `ret`, with no label or directive inside: no branch enters it
;; part-way and its effect does not depend on where it sits. The first copy
;; of each tail gains a label and every later identical tail becomes a `jmp`
;; to it, so only a tail longer than the 5-byte `jmp` is shared. Unwind
;; tables would describe a shared copy with its first function's frame, so the
;; caller runs this only on ELF text without debug info. Crypto scrub
;; functions keep their own epilogues, whose reclaim intervals are audited in
;; the emitted text.
(define epilogue-label : String
  ".L_tl_epi_")

(define (line-is? [data : (Ptr u8)] [start : i64] [end : i64] [line : (& str)]) : bool
  (and
    (= (- end start) (string.string-length line))
    (has-prefix? data start end line)))

(define (digit-byte? [byte : u8]) : bool
  (and (>= byte 48) (<= byte 57)))

;; Encoded bytes of one return-tail instruction line, 0 for any other line.
(define (epilogue-size [data : (Ptr u8)] [start : i64] [end : i64]) : i64
  (unsafe
    (cond
      [(or
          (line-is? data start end "    ret\n")
          (line-is? data start end "    leave\n"))
        1]
      [(has-prefix? data start end "    popq %r")
        (let
          [reg : i64 (+ start 11)]
          [cursor : i64 reg]
          (while (and
            (< cursor end)
            (symbol-byte? (ptr-read (ptr-offset data cursor))))
            (+= cursor 1))
          (cond
            [(or
                (= cursor reg)
                (!= cursor (- end 1))
                (!= (ptr-read (ptr-offset data cursor)) 10))
              0]
            [(digit-byte? (ptr-read (ptr-offset data reg))) 2]
            [else 1]))]
      [(has-prefix? data start end "    addq $")
        (let
          [cursor : i64 (+ start 10)]
          [value : i64 0]
          (while (and
            (< cursor end)
            (digit-byte? (ptr-read (ptr-offset data cursor))))
            (set!
              value
              (+
                (* value 10)
                (- (cast (ptr-read (ptr-offset data cursor)) : i64) 48)))
            (+= cursor 1))
          (cond
            [(or
                (= cursor (+ start 10))
                (> value 2147483647)
                (not (line-is? data cursor end ", %rsp\n")))
              0]
            [(< value 128) 4]
            [else 7]))]
      [else 0])))

(define (crypto-function? [data : (Ptr u8)] [start : i64] [end : i64]) : bool
  (or
    (has-prefix? data start end "_tl_stdlib_crypto_")
    (has-prefix? data start end "_tl_crypto_")))

(define (range-hash [data : (Ptr u8)] [start : i64] [end : i64]) : i64
  (let
    [hash : i64 0]
    (unsafe
      (for [i (iterator.range start end)]
        (set! hash (+ (* hash 131) (cast (ptr-read (ptr-offset data i)) : i64)))))
    hash))

(define (same-range?
  [data : (Ptr u8)]
  [left : i64]
  [right : i64]
  [length : i64]) : bool
  (unsafe
    (let
      [same : bool true]
      [i : i64 0]
      (while (and same (< i length))
        (set!
          same
          (=
            (ptr-read (ptr-offset data (+ left i)))
            (ptr-read (ptr-offset data (+ right i)))))
        (+= i 1))
      same)))

;; Appends `length` bytes from `src` when writing; returns the new length.
(define (emit-bytes!
  [out : (MutPtr u8)]
  [write? : bool]
  [written : i64]
  [src : (Ptr u8)]
  [length : i64]) : i64
  (when
    write?
    (unsafe
      (copy-range! (ptr-offset out written) src length)))
  (+ written length))

(define (emit-text!
  [out : (MutPtr u8)]
  [write? : bool]
  [written : i64]
  [text : String]) : i64
  (emit-bytes!
    out
    write?
    written
    (unsafe
      (string-data (& text)))
    (string.string-length (& text))))

(define (epilogue-table-cap [count : i64]) : i64
  (let
    [cap : i64 64]
    (while (< cap (* count 2))
      (set! cap (* cap 2)))
    cap))

(define (epilogue-bucket-index [hash : i64] [mask : i64]) : i64
  (bit-and (bit-xor hash (shr hash 16)) mask))

(define (epilogue-group-find-or-insert!
  [data : (Ptr u8)]
  [start : i64]
  [end : i64]
  [buckets : (&mut (__tl_dyn-array i64))]
  [mask : i64]
  [g-starts : (&mut i64_vec.Vec)]
  [g-ends : (&mut i64_vec.Vec)]
  [g-nexts : (&mut i64_vec.Vec)]
  [g-counts : (&mut i64_vec.Vec)]
  [g-labels : (&mut i64_vec.Vec)]
  [insert? : bool]) : i64
  (let
    [len : i64 (- end start)]
    [bucket : i64 (epilogue-bucket-index (range-hash data start end) mask)]
    [cur : i64 (array-ref buckets bucket)]
    [found : i64 -1]
    (while (and (< found 0) (>= cur 0))
      (let
        [gs : i64 (i64_vec.get g-starts cur 0)]
        [ge : i64 (i64_vec.get g-ends cur 0)]
        (if (and (= (- ge gs) len) (same-range? data gs start len))
          (set! found cur)
          (set! cur (i64_vec.get g-nexts cur -1)))))
    (cond
      [(>= found 0)
        (when
          insert?
          (i64_vec.set-ref! g-counts found (+ (i64_vec.get g-counts found 0) 1)))
        found]
      [(not insert?) -1]
      [else
        (let
          [gid : i64 (i64_vec.len g-starts)]
          (i64_vec.push-ref! g-starts start)
          (i64_vec.push-ref! g-ends end)
          (i64_vec.push-ref! g-nexts (array-ref buckets bucket))
          (i64_vec.push-ref! g-counts 1)
          (i64_vec.push-ref! g-labels 0)
          (set! (array-ref buckets bucket) gid)
          gid)])))

(define (collect-cold-fn-hashes
  [asm : (& str)]
  [range-count : i64]
  [range-starts : (& (__tl_dyn-array i64))]
  [range-ends : (& (__tl_dyn-array i64))]
  [range-modes : (& (__tl_dyn-array i64))]) : label_map.Map
  (let
    [data : (Ptr u8)
      (unsafe
        (string-data asm))]
    [length : i64 (string.string-length asm)]
    [out : label_map.Map (label_map.with-capacity (+ (* range-count 2) 16))]
    (for [r (iterator.range 0 range-count)]
      (when
        (= (array-ref range-modes r) 2)
        (let
          [rs : i64 (array-ref range-starts r)]
          [re : i64 (array-ref range-ends r)]
          (when
            (and (>= rs 0) (< rs re) (<= re length))
            (let
              [pos : i64 rs]
              (while (< pos re)
                (let
                  [end : i64 (line-end data pos re)]
                  (when
                    (and
                      (label-line? data pos end)
                      (!=
                        (unsafe
                          (ptr-read (ptr-offset data pos)))
                        46)
                      (not (crypto-function? data pos end)))
                    (label_map.insert-ref!
                      (&mut out)
                      (range-hash data pos (- end 1))
                      1))
                  (set! pos end))))))))
    out))

(define (scan-epilogue-span!
  [data : (Ptr u8)]
  [span-start : i64]
  [span-end : i64]
  [use-filter? : bool]
  [allowed-hashes : (& label_map.Map)]
  [c-starts : (&mut i64_vec.Vec)]
  [c-pops : (&mut i64_vec.Vec)]
  [c-ends : (&mut i64_vec.Vec)]
  [c-pop-bytes : (&mut i64_vec.Vec)]) : unit
  (let
    [pos : i64 span-start]
    [run : i64 -1]
    [pop-start : i64 -1]
    [bytes : i64 0]
    [pbytes : i64 0]
    [skip : bool use-filter?]
    [in-alias-run? : bool false]
    (while (< pos span-end)
      (let
        [end : i64 (line-end data pos span-end)]
        [size : i64 (epilogue-size data pos end)]
        (if (= size 0)
          (begin
            (set! run -1)
            (set! pop-start -1)
            (set! bytes 0)
            (set! pbytes 0)
            (if (and
              (label-line? data pos end)
              (!=
                (unsafe
                  (ptr-read (ptr-offset data pos)))
                46))
              (let
                [disallowed? : bool
                  (or
                    (crypto-function? data pos end)
                    (and
                      use-filter?
                      (=
                        (label_map.get-value-or
                          allowed-hashes
                          (range-hash data pos (- end 1))
                          0)
                        0)))]
                ;; Consecutive non-dot labels are ICF aliases sharing one body:
                ;; skip the body if ANY alias is disallowed (warm or crypto).
                (if in-alias-run?
                  (when disallowed? (set! skip true))
                  (begin
                    (set! skip disallowed?)
                    (set! in-alias-run? true))))
              (set! in-alias-run? false)))
          (begin
            (set! in-alias-run? false)
            (if (has-prefix? data pos end "    addq $")
              (begin
                (set! run pos)
                (set! pop-start -1)
                (set! bytes size)
                (set! pbytes 0))
              (begin
                (when (< run 0) (set! run pos) (set! bytes 0))
                (when (< pop-start 0) (set! pop-start pos) (set! pbytes 0))
                (+= bytes size)
                (+= pbytes size)
                (when
                  (line-is? data pos end "    ret\n")
                  (when
                    (and (>= bytes 7) (not skip))
                    (i64_vec.push-ref! c-starts run)
                    (i64_vec.push-ref! c-pops pop-start)
                    (i64_vec.push-ref! c-ends end)
                    (i64_vec.push-ref! c-pop-bytes pbytes))
                  (set! run -1)
                  (set! pop-start -1)
                  (set! bytes 0)
                  (set! pbytes 0))))))
        (set! pos end)))))

;; Emits rewritten text for planned epilogue candidates.
(define (emit-interned-epilogues-into
  [data : (Ptr u8)]
  [length : i64]
  [out : (MutPtr u8)]
  [write? : bool]
  [c-starts : (& i64_vec.Vec)]
  [c-pops : (& i64_vec.Vec)]
  [c-ends : (& i64_vec.Vec)]
  [c-actions : (& (__tl_dyn-array i64))]
  [c-labels : (& (__tl_dyn-array i64))]
  [c-suf-labels : (& (__tl_dyn-array i64))]) : i64
  (let
    [count : i64 (i64_vec.len c-starts)]
    [copied : i64 0]
    [written : i64 0]
    (for [k (iterator.range 0 count)]
      (let
        [act : i64 (array-ref c-actions k)]
        (when
          (!= act 0)
          (let
            [cs : i64 (i64_vec.get c-starts k 0)]
            [cp : i64 (i64_vec.get c-pops k 0)]
            [ce : i64 (i64_vec.get c-ends k 0)]
            [cut : i64
              (if (or (= act 1) (= act 2))
                cs
                cp)]
            [lbl : i64 (array-ref c-labels k)]
            [slbl : i64 (array-ref c-suf-labels k)]
            (set!
              written
              (emit-bytes!
                out
                write?
                written
                (unsafe
                  (ptr-offset data copied))
                (- cut copied)))
            (cond
              [(= act 1)
                (set!
                  written
                  (emit-text!
                    out
                    write?
                    written
                    (str_cat.str-cat
                      epilogue-label
                      (string.int->string lbl)
                      ":\n")))
                (if (> slbl 0)
                  (begin
                    (set!
                      written
                      (emit-bytes!
                        out
                        write?
                        written
                        (unsafe
                          (ptr-offset data cs))
                        (- cp cs)))
                    (set!
                      written
                      (emit-text!
                        out
                        write?
                        written
                        (str_cat.str-cat
                          epilogue-label
                          (string.int->string slbl)
                          ":\n")))
                    (set! copied cp))
                  (set! copied cs))]
              [(= act 2)
                (set!
                  written
                  (emit-text!
                    out
                    write?
                    written
                    (str_cat.str-cat
                      "    jmp "
                      epilogue-label
                      (string.int->string lbl)
                      "\n")))
                (set! copied ce)]
              [(= act 3)
                (set!
                  written
                  (emit-text!
                    out
                    write?
                    written
                    (str_cat.str-cat
                      epilogue-label
                      (string.int->string lbl)
                      ":\n")))
                (set! copied cp)]
              [else
                (set!
                  written
                  (emit-text!
                    out
                    write?
                    written
                    (str_cat.str-cat
                      "    jmp "
                      epilogue-label
                      (string.int->string lbl)
                      "\n")))
                (set! copied ce)])))))
    (emit-bytes!
      out
      write?
      written
      (unsafe
        (ptr-offset data copied))
      (- length copied))))

(define (intern-epilogues-core
  [asm : String]
  [use-filter? : bool]
  [allowed-hashes : (& label_map.Map)]) : String
  (let
    [data : (Ptr u8)
      (unsafe
        (string-data (& asm)))]
    [length : i64 (string.string-length (& asm))]
    [home : arena.Arena (arena.current)]
    [scratch : arena.Arena (arena.make)]
    [out-ptr : (MutPtr u8)
      (unsafe
        (ptr-cast data : (MutPtr u8)))]
    [out-size : i64 -1]
    (in-arena
      scratch
      (let
        [c-starts : i64_vec.Vec (i64_vec.with-capacity 256)]
        [c-pops : i64_vec.Vec (i64_vec.with-capacity 256)]
        [c-ends : i64_vec.Vec (i64_vec.with-capacity 256)]
        [c-pop-bytes : i64_vec.Vec (i64_vec.with-capacity 256)]
        (scan-epilogue-span!
          data
          0
          length
          use-filter?
          allowed-hashes
          (&mut c-starts)
          (&mut c-pops)
          (&mut c-ends)
          (&mut c-pop-bytes))
        (let
          [count : i64 (i64_vec.len (& c-starts))]
          (when
            (>= count 2)
            (let
              [cap : i64 (epilogue-table-cap count)]
              [mask : i64 (- cap 1)]
              [buckets : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
              [g-starts : i64_vec.Vec (i64_vec.with-capacity count)]
              [g-ends : i64_vec.Vec (i64_vec.with-capacity count)]
              [g-nexts : i64_vec.Vec (i64_vec.with-capacity count)]
              [g-counts : i64_vec.Vec (i64_vec.with-capacity count)]
              [g-labels : i64_vec.Vec (i64_vec.with-capacity count)]
              [c-gid : (__tl_dyn-array i64) (__tl_make-array i64 count)]
              [c-actions : (__tl_dyn-array i64) (__tl_make-array i64 count)]
              [c-labels : (__tl_dyn-array i64) (__tl_make-array i64 count)]
              [c-suf-labels : (__tl_dyn-array i64) (__tl_make-array i64 count)]
              [next-label : i64 0]
              (for [b (iterator.range 0 cap)]
                (set! (array-ref buckets b) -1))
              (for [k (iterator.range 0 count)]
                (set!
                  (array-ref c-gid k)
                  (epilogue-group-find-or-insert!
                    data
                    (i64_vec.get (& c-starts) k 0)
                    (i64_vec.get (& c-ends) k 0)
                    (&mut buckets)
                    mask
                    (&mut g-starts)
                    (&mut g-ends)
                    (&mut g-nexts)
                    (&mut g-counts)
                    (&mut g-labels)
                    true)))
              (for [k (iterator.range 0 count)]
                (let
                  [gid : i64 (array-ref c-gid k)]
                  (when
                    (>= (i64_vec.get (& g-counts) gid 0) 2)
                    (let
                      [lbl : i64 (i64_vec.get (& g-labels) gid 0)]
                      (if (= lbl 0)
                        (begin
                          (+= next-label 1)
                          (i64_vec.set-ref! (&mut g-labels) gid next-label)
                          (set! (array-ref c-actions k) 1)
                          (set! (array-ref c-labels k) next-label))
                        (begin
                          (set! (array-ref c-actions k) 2)
                          (set! (array-ref c-labels k) lbl)))))))
              ;; Suffix sharing for remaining 1-site runs whose `popq...; ret`
              ;; suffix is >= 7 B.
              (let
                [sbuckets : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
                [s-starts : i64_vec.Vec (i64_vec.with-capacity count)]
                [s-ends : i64_vec.Vec (i64_vec.with-capacity count)]
                [s-nexts : i64_vec.Vec (i64_vec.with-capacity count)]
                [s-counts : i64_vec.Vec (i64_vec.with-capacity count)]
                [s-labels : i64_vec.Vec (i64_vec.with-capacity count)]
                [c-sgid : (__tl_dyn-array i64) (__tl_make-array i64 count)]
                (for [b (iterator.range 0 cap)]
                  (set! (array-ref sbuckets b) -1))
                (for [k (iterator.range 0 count)]
                  (set! (array-ref c-sgid k) -1)
                  (when
                    (and
                      (= (array-ref c-actions k) 0)
                      (>= (i64_vec.get (& c-pop-bytes) k 0) 7))
                    (set!
                      (array-ref c-sgid k)
                      (epilogue-group-find-or-insert!
                        data
                        (i64_vec.get (& c-pops) k 0)
                        (i64_vec.get (& c-ends) k 0)
                        (&mut sbuckets)
                        mask
                        (&mut s-starts)
                        (&mut s-ends)
                        (&mut s-nexts)
                        (&mut s-counts)
                        (&mut s-labels)
                        true))))
                (let
                  [scount : i64 (i64_vec.len (& s-starts))]
                  [s-host : (__tl_dyn-array i64) (__tl_make-array i64 scount)]
                  (for [sg (iterator.range 0 scount)]
                    (set! (array-ref s-host sg) -1))
                  (when
                    (> scount 0)
                    (for [k (iterator.range 0 count)]
                      (when
                        (and
                          (= (array-ref c-actions k) 1)
                          (>
                            (i64_vec.get (& c-pops) k 0)
                            (i64_vec.get (& c-starts) k 0))
                          (>= (i64_vec.get (& c-pop-bytes) k 0) 7))
                        (let
                          [sg : i64
                            (epilogue-group-find-or-insert!
                              data
                              (i64_vec.get (& c-pops) k 0)
                              (i64_vec.get (& c-ends) k 0)
                              (&mut sbuckets)
                              mask
                              (&mut s-starts)
                              (&mut s-ends)
                              (&mut s-nexts)
                              (&mut s-counts)
                              (&mut s-labels)
                              false)]
                          (when
                            (and (>= sg 0) (< (array-ref s-host sg) 0))
                            (set! (array-ref s-host sg) k)))))
                    (for [k (iterator.range 0 count)]
                      (let
                        [sg : i64 (array-ref c-sgid k)]
                        (when
                          (>= sg 0)
                          (let
                            [host : i64 (array-ref s-host sg)]
                            (cond
                              [(>= host 0)
                                (let
                                  [lbl : i64 (i64_vec.get (& s-labels) sg 0)]
                                  (when
                                    (= lbl 0)
                                    (+= next-label 1)
                                    (set! lbl next-label)
                                    (i64_vec.set-ref! (&mut s-labels) sg lbl)
                                    (set! (array-ref c-suf-labels host) lbl))
                                  (set! (array-ref c-actions k) 4)
                                  (set! (array-ref c-labels k) lbl))]
                              [(>= (i64_vec.get (& s-counts) sg 0) 2)
                                (let
                                  [lbl : i64 (i64_vec.get (& s-labels) sg 0)]
                                  (if (= lbl 0)
                                    (begin
                                      (+= next-label 1)
                                      (i64_vec.set-ref!
                                        (&mut s-labels)
                                        sg
                                        next-label)
                                      (set! (array-ref c-actions k) 3)
                                      (set! (array-ref c-labels k) next-label))
                                    (begin
                                      (set! (array-ref c-actions k) 4)
                                      (set! (array-ref c-labels k) lbl))))]
                              [else unit]))))))))
              (when
                (> next-label 0)
                (let
                  [probe : (MutPtr u8) (runtime.runtime-alloc 1)]
                  [size : i64
                    (emit-interned-epilogues-into
                      data
                      length
                      probe
                      false
                      (& c-starts)
                      (& c-pops)
                      (& c-ends)
                      (& c-actions)
                      (& c-labels)
                      (& c-suf-labels))]
                  [out : (MutPtr u8)
                    (unsafe
                      (in-arena
                        (arena.from-raw-handle (arena.raw-handle home))
                        (runtime.runtime-alloc (+ size 1))))]
                  (emit-interned-epilogues-into
                    data
                    length
                    out
                    true
                    (& c-starts)
                    (& c-pops)
                    (& c-ends)
                    (& c-actions)
                    (& c-labels)
                    (& c-suf-labels))
                  (unsafe
                    (ptr-write! (ptr-offset out size) 0))
                  (set! out-ptr out)
                  (set! out-size size))))))))
    (arena.destroy-safe! scratch)
    (if (>= out-size 0)
      (unsafe
        (string-from-bytes (ptr-cast out-ptr : (Ptr u8)) out-size))
      asm)))

(define (intern-epilogues [asm : String]) : String
  (let
    [empty : label_map.Map (label_map.with-capacity 0)]
    (intern-epilogues-core asm false (& empty))))

(define (intern-epilogues-cold [asm : String] [cold-hashes : (& label_map.Map)]) : String
  (if (= (label_map.len cold-hashes) 0)
    asm
    (intern-epilogues-core asm true cold-hashes)))

;; Identical code folding over the final text of a closed executable. Two
;; generated functions whose text is the same up to the names of the labels
;; each one defines -- typically vector and generic instantiations over types
;; of one layout -- keep one body. The other symbol, and every label its body
;; defined, become labels at the same place in the kept body, so each call,
;; branch and relocation still resolves.
;;
;; A unit is `.globl S` after a blank or closing directive line, ELF `.type S,@function` and
;; `S:`, and its body up to the `.size S` line (ELF) or the
;; SEH end label or a complete leaf ending before the next global (COFF).
;; Blank lines can occur before a tail jump. They are part of the body.
;;  * its body holds only instructions, local labels and comments: a
;;    located abort row (keyed by pc), a jump table, CFI or any other
;;    directive keeps it;
;;  * every mention of S outside its own unit is a direct call or jump, so no
;;    code or data can compare its address with another function's;
;;  * the image is closed, which is the caller's contract.
;; The folded COFF unit's .pdata row is dropped: the kept body's row covers its
;; code. Its out-of-line .xdata, which later rows may name, stays.
;; Bodies hash once with label and quoted names masked; only units whose masks
;; collide are compared exactly, each against the first unit of its group.
(define fold-stride : i64
  8)
(define fold-header : i64
  0)
(define fold-name : i64
  1)
(define fold-name-end : i64
  2)
(define fold-body : i64
  3)
(define fold-footer : i64
  4)
(define fold-end : i64
  5)
(define fold-shape : i64
  6)
(define fold-unwind : i64
  7)

(define (fold-field [units : (& units i64_vec.Vec)] [u : i64] [field : i64]) : i64
  (i64_vec.get units (+ (* u fold-stride) field) -1))

(define (fold-mix [hash : i64] [value : i64]) : i64
  (+ (* hash 131) value))

;; Per-unit slots of the fold table: the kept unit a folded unit names (-1
;; when kept), the kept unit's first and last folded twins, a twin's next
;; twin, and a twin's label cursor while its kept body renders.
(define fold-slots : i64
  5)
(define fold-canonical : i64
  0)
(define fold-first-twin : i64
  1)
(define fold-last-twin : i64
  2)
(define fold-next-twin : i64
  3)
(define fold-cursor : i64
  4)

(define (fold-get [table : (MutPtr i64)] [u : i64] [slot : i64]) : i64
  (unsafe
    (ptr-read (ptr-offset table (+ (* u fold-slots) slot)))))

(define (fold-put! [table : (MutPtr i64)] [u : i64] [slot : i64] [value : i64]) : unit
  (unsafe
    (ptr-write! (ptr-offset table (+ (* u fold-slots) slot)) value)))

;; The position after S at `pos`, or -1.
(define (fold-name-at
  [data : (Ptr u8)]
  [pos : i64]
  [limit : i64]
  [name : i64]
  [name-end : i64]) : i64
  (let
    [n : i64 (- name-end name)]
    (if (and (<= (+ pos n) limit) (same-range? data name pos n))
      (+ pos n)
      -1)))

;; Whether [start, end) is `prefix S middle S\n` (`twice`) or `prefix S middle`.
(define (fold-name-line?
  [data : (Ptr u8)]
  [start : i64]
  [end : i64]
  [prefix : (& str)]
  [name : i64]
  [name-end : i64]
  [middle : (& str)]
  [twice : bool]) : bool
  (and
    (has-prefix? data start end prefix)
    (let
      [after : i64
        (fold-name-at
          data
          (+ start (string.string-length prefix))
          end
          name
          name-end)]
      (and
        (>= after 0)
        (has-prefix? data after end middle)
        (if (not twice)
          (= (+ after (string.string-length middle)) end)
          (=
            (fold-name-at
              data
              (+ after (string.string-length middle))
              end
              name
              name-end)
            (- end 1)))))))

;; 1 for a label definition, 2 for an instruction or comment, 0 otherwise.
(define (fold-body-line [data : (Ptr u8)] [start : i64] [end : i64]) : i64
  (let
    [byte : u8
      (if (> (- end start) 4)
        (unsafe
          (ptr-read (ptr-offset data (+ start 4))))
        0)]
    (cond
      [(label-line? data start end) 1]
      [(not (has-prefix? data start end "    ")) 0]
      [(and (>= byte 97) (<= byte 122)) 2]
      [(has-prefix? data start end "    # ") 2]
      [else 0])))

;; Whether a symbol token starts at `pos`, after the byte `prev`.
(define (fold-token-start? [byte : u8] [prev : u8]) : bool
  (or (= byte 34) (and (symbol-byte? byte) (not (symbol-byte? prev)))))

;; Mixes [start, end) into `hash`, each `.L` or quoted name and the unit's
;; own name S masked.
(define (fold-shape-line
  [data : (Ptr u8)]
  [start : i64]
  [end : i64]
  [name : i64]
  [name-end : i64]
  [hash : i64]) : i64
  (unsafe
    (let
      [h : i64 hash]
      [pos : i64 start]
      [prev : u8 32]
      (while (< pos end)
        (let
          [byte : u8 (ptr-read (ptr-offset data pos))]
          (if (or
            (= byte 34)
            (and
              (not (symbol-byte? prev))
              (or
                (and
                  (= byte 46)
                  (< (+ pos 1) end)
                  (= (ptr-read (ptr-offset data (+ pos 1))) 76))
                (and
                  (= byte 95)
                  (=
                    (fold-name-at data pos end name name-end)
                    (tuple-ref (symbol-token data pos end) 1))))))
            (begin
              (set! pos (tuple-ref (symbol-token data pos end) 1))
              (set! h (fold-mix h 1))
              (set! prev 32))
            (begin
              (set! h (fold-mix h (cast byte : i64)))
              (set! prev byte)
              (+= pos 1)))))
      h)))

;; Read only the footer produced by compiler-backend-win64-unwind-close-text.
;; Preserve an interned .xdata definition at its original position. Its ID is
;; part of body equivalence. Associative COMDAT rows belong to their section.
(define (fold-unwind-footer
  [data : (Ptr u8)]
  [footer : i64]
  [limit : i64]
  [name : i64]
  [name-end : i64]) : (Tuple i64 i64)
  (let
    [end-label : i64 (line-end data footer limit)]
    [pos : i64 end-label]
    (when
      (has-prefix? data pos limit "    .pushsection .xdata,\"dr\"\n")
      (set! pos (line-end data pos limit))
      (while (and
        (< pos limit)
        (not (has-prefix? data pos limit "    .popsection\n")))
        (set! pos (line-end data pos limit)))
      (set! pos (line-end data pos limit)))
    (unless
      (has-prefix? data pos limit "    .pushsection .pdata,\"dr\"\n    .rva ")
      (return (tuple -1 -1)))
    (set!
      pos
      (fold-name-at data (+ (line-end data pos limit) 9) limit name name-end))
    (unless
      (and (>= pos 0) (has-prefix? data pos limit ", "))
      (return (tuple -1 -1)))
    (set! pos (fold-name-at data (+ pos 2) limit footer (- end-label 2)))
    (unless
      (and (>= pos 0) (has-prefix? data pos limit ", .L_tl_xdata_"))
      (return (tuple -1 -1)))
    (+= pos 14)
    (let
      [start : i64 pos]
      [id : i64 0]
      (unsafe
        (while (and
          (< pos limit)
          (>= (ptr-read (ptr-offset data pos)) 48)
          (<= (ptr-read (ptr-offset data pos)) 57))
          (set!
            id
            (+ (* id 10) (- (cast (ptr-read (ptr-offset data pos)) : i64) 48)))
          (+= pos 1)))
      (if (and (> pos start) (has-prefix? data pos limit "\n    .popsection\n"))
        (tuple (+ pos 17) id)
        (tuple -1 -1)))))

;; Records the unit whose `.globl` line starts at `start` and returns its end,
;; or returns -1 when no foldable unit starts there.
(define (fold-scan-unit!
  [data : (Ptr u8)]
  [start : i64]
  [length : i64]
  [coff : bool]
  [units : (&mut i64_vec.Vec)]) : i64
  (let
    [first-end : i64 (line-end data start length)]
    [name : i64 (+ start 7)]
    [name-end : i64 (tuple-ref (symbol-token data name first-end) 1)]
    [pos : i64 first-end]
    [body : i64 -1]
    [footer : i64 -1]
    [end-of-unit : i64 -1]
    [terminal : bool false]
    [unwind : i64 -1]
    [hash : i64 0]
    (when (!= name-end (- first-end 1)) (return -1))
    (when
      (not coff)
      (let
        [end : i64 (line-end data pos length)]
        (when
          (not
            (fold-name-line?
              data
              pos
              end
              "    .type "
              name
              name-end
              ",@function\n"
              false))
          (return -1))
        (set! pos end)))
    (when
      (!=
        (fold-name-at data pos length name name-end)
        (- (line-end data pos length) 2))
      (return -1))
    (set! body pos)
    (while (and (< footer 0) (< pos length))
      (let
        [end : i64 (line-end data pos length)]
        (cond
          [(and
            (not coff)
            (fold-name-line?
              data
              pos
              end
              "    .size "
              name
              name-end
              ", . - "
              true))
            (set! footer pos)
            (set! end-of-unit end)]
          [(and coff (line-is? data pos end "\n"))
            (if (and
              terminal
              (or
                (= end length)
                (has-prefix? data end length ".globl ")
                (has-prefix? data end length (& (function-entry-align)))))
              (begin
                (set! footer pos)
                (set! end-of-unit pos))
              (set! pos end))]
          [(and
            coff
            (label-line? data pos end)
            (has-prefix? data pos end ".L_tl_seh_end_"))
            (set! footer pos)
            (let
              [row (fold-unwind-footer data pos length name name-end)]
              (set! end-of-unit (tuple-ref row 0))
              (set! unwind (tuple-ref row 1)))
            (when (< end-of-unit 0) (return -1))]
          [else
            (let
              [kind : i64 (fold-body-line data pos end)]
              (cond
                [(= kind 0) (return -1)]
                [(= kind 1)
                  (unless
                    (or (= pos body) (has-prefix? data pos end ".Lf"))
                    (return -1))
                  (set! terminal false)
                  (set! hash (fold-mix hash 7))]
                [else
                  (set!
                    terminal
                    (or
                      (line-is? data pos end "    ret\n")
                      (has-prefix? data pos end "    jmp ")))
                  (set! hash (fold-shape-line data pos end name name-end hash))])
              (set! pos end))])))
    (when (< footer 0) (return -1))
    (i64_vec.push-ref! units start)
    (i64_vec.push-ref! units name)
    (i64_vec.push-ref! units name-end)
    (i64_vec.push-ref! units body)
    (i64_vec.push-ref! units footer)
    (i64_vec.push-ref! units end-of-unit)
    (i64_vec.push-ref! units (fold-mix hash unwind))
    (i64_vec.push-ref! units unwind)
    end-of-unit))

(define (fold-scan-units [data : (Ptr u8)] [length : i64] [coff : bool]) : i64_vec.Vec
  (let
    [units : i64_vec.Vec (i64_vec.with-capacity 4096)]
    [pos : i64 0]
    [blank : bool true]
    [text-section : bool false]
    [pushed : i64 0]
    (while (< pos length)
      (let
        [end : i64 (line-end data pos length)]
        [next : i64
          (if (and
            text-section
            (= pushed 0)
            blank
            (has-prefix? data pos end ".globl _tl_"))
            (fold-scan-unit! data pos length coff (&mut units))
            -1)]
        (if (>= next 0)
          (begin
            (set! blank false)
            (set! pos next))
          (begin
            ;; Only ordinary .text can share definitions across functions.
            (let
              [first : i64
                (if (has-prefix? data pos end "    ")
                  (+ pos 4)
                  pos)]
              (when
                (has-prefix? data first end ".")
                (cond
                  [(has-prefix? data first end ".pushsection ") (+= pushed 1)]
                  [(line-is? data first end ".popsection\n") (-= pushed 1)]
                  [(or
                      (line-is? data first end ".text\n")
                      (line-is? data first end ".section .text\n"))
                    (set! text-section (= pushed 0))]
                  [(or
                      (has-prefix? data first end ".section ")
                      (line-is? data first end ".data\n")
                      (line-is? data first end ".bss\n")
                      (has-prefix? data first end ".subsection ")
                      (line-is? data first end ".previous\n"))
                    (set! text-section false)]
                  [else unit])))
            (set!
              blank
              (or
                (and blank (line-is? data pos end (& (function-entry-align))))
                (line-is? data pos end "\n")
                (line-is? data pos end "    .endm\n")
                (line-is? data pos end "    .popsection\n")
                (line-is? data pos end "    .text\n")
                (line-is? data pos end ".text\n")
                (has-prefix? data pos end "    .size _tl_")))
            (set! pos end)))))
    units))

;; The token of a direct `call`/`jmp`/`jcc` line, whole to its newline.
(define (fold-direct-branch? [data : (Ptr u8)] [start : i64] [end : i64]) : bool
  (let
    [operand : i64
      (cond
        [(has-prefix? data start end "    call ") (+ start 9)]
        [(has-prefix? data start end "    j")
          (let
            [cursor : i64 (+ start 5)]
            (unsafe
              (while (and
                (< cursor end)
                (>= (ptr-read (ptr-offset data cursor)) 97)
                (<= (ptr-read (ptr-offset data cursor)) 122))
                (+= cursor 1))
              (if (and
                (< cursor end)
                (= (ptr-read (ptr-offset data cursor)) 32))
                (+ cursor 1)
                -1)))]
        [else -1])]
    (and
      (>= operand 0)
      (< operand (- end 1))
      (= (tuple-ref (symbol-token data operand end) 1) (- end 1)))))

;; Entry and block addresses can both escape. Record every non-branch use
;; outside the candidate's recognized symbol and unwind metadata. A hash
;; collision keeps a body. The immediate prefix '$' can precede a symbol.
(define (fold-taken-names
  [data : (Ptr u8)]
  [length : i64]
  [units : (& units i64_vec.Vec)]) : label_map.Map
  (let
    [taken : label_map.Map (label_map.with-capacity 1024)]
    [count : i64 (/ (i64_vec.len units) fold-stride)]
    [u : i64 0]
    [pos : i64 0]
    (while (< pos length)
      (cond
        [(and (< u count) (= pos (fold-field units u fold-header)))
          (set! pos (fold-field units u fold-body))]
        [(and (< u count) (= pos (fold-field units u fold-footer)))
          (set! pos (fold-field units u fold-end))
          (+= u 1)]
        [else
          (let
            [end : i64 (line-end data pos length)]
            (unless
              (or (label-line? data pos end) (fold-direct-branch? data pos end))
              (let
                [cursor : i64 pos]
                (unsafe
                  (while (< cursor end)
                    (let
                      [byte : u8 (ptr-read (ptr-offset data cursor))]
                      (if (or
                        (and (= byte 95) (has-prefix? data cursor end "_tl_"))
                        (and (= byte 46) (has-prefix? data cursor end ".Lf")))
                        (let
                          [token (symbol-token data cursor end)]
                          (label_map.insert-ref!
                            (&mut taken)
                            (tuple-ref token 0)
                            1)
                          (set! cursor (tuple-ref token 1)))
                        (+= cursor 1)))))))
            (set! pos end))]))
    taken))

;; Indexes the labels a unit body defines: name hash -> 1 + position in
;; `starts` (each a label line start).
(define (fold-unit-labels!
  [data : (Ptr u8)]
  [units : (& units i64_vec.Vec)]
  [u : i64]
  [labels : (&mut label_map.Map)]
  [starts : (&mut i64_vec.Vec)]) : unit
  (let
    [pos : i64 (fold-field units u fold-body)]
    [footer : i64 (fold-field units u fold-footer)]
    (label_map.clear-ref! labels)
    (set! starts.len 0)
    (while (< pos footer)
      (let
        [end : i64 (line-end data pos footer)]
        (when
          (label-line? data pos end)
          (i64_vec.push-ref! starts pos)
          (label_map.insert-ref!
            labels
            (tuple-ref (symbol-token data pos end) 0)
            (i64_vec.len starts)))
        (set! pos end)))))

;; The ordinal of the body label named by [start, end), or -1.
(define (fold-label-ordinal
  [data : (Ptr u8)]
  [start : i64]
  [end : i64]
  [labels : (& labels label_map.Map)]
  [starts : (& starts i64_vec.Vec)]) : i64
  (let
    [entry : i64
      (label_map.get-value-or
        labels
        (tuple-ref (symbol-token data start end) 0)
        0)]
    [n : i64 (- end start)]
    [at : i64 (i64_vec.get starts (- entry 1) 0)]
    (if (and
      (> entry 0)
      (same-range? data at start n)
      (=
        (unsafe
          (ptr-read (ptr-offset data (+ at n))))
        58))
      (- entry 1)
      -1)))

;; Hash of a unit body with each label it defines replaced by its ordinal.
(define (fold-exact-hash
  [data : (Ptr u8)]
  [start : i64]
  [footer : i64]
  [labels : (& labels label_map.Map)]
  [starts : (& starts i64_vec.Vec)]) : i64
  (unsafe
    (let
      [h : i64 0]
      [pos : i64 start]
      [prev : u8 10]
      (while (< pos footer)
        (let
          [byte : u8 (ptr-read (ptr-offset data pos))]
          (if (fold-token-start? byte prev)
            (let
              [end : i64 (tuple-ref (symbol-token data pos footer) 1)]
              [ordinal : i64 (fold-label-ordinal data pos end labels starts)]
              (if (>= ordinal 0)
                (set! h (fold-mix (fold-mix h 2) ordinal))
                (set! h (fold-mix h (range-hash data pos end))))
              (set! prev (ptr-read (ptr-offset data (- end 1))))
              (set! pos end))
            (begin
              (set! h (fold-mix h (cast byte : i64)))
              (set! prev byte)
              (+= pos 1)))))
      h)))

;; Whether two unit bodies are the same up to the labels each one defines.
(define (fold-same-body?
  [data : (Ptr u8)]
  [a : i64]
  [a-footer : i64]
  [a-labels : (& a-labels label_map.Map)]
  [a-starts : (& a-starts i64_vec.Vec)]
  [b : i64]
  [b-footer : i64]
  [b-labels : (& b-labels label_map.Map)]
  [b-starts : (& b-starts i64_vec.Vec)]) : bool
  (unsafe
    (let
      [pa : i64 a]
      [pb : i64 b]
      [prev : u8 10]
      (while (and (< pa a-footer) (< pb b-footer))
        (let
          [byte : u8 (ptr-read (ptr-offset data pa))]
          [other : u8 (ptr-read (ptr-offset data pb))]
          (if (fold-token-start? byte prev)
            (let
              [ea : i64 (tuple-ref (symbol-token data pa a-footer) 1)]
              [eb : i64 (tuple-ref (symbol-token data pb b-footer) 1)]
              [oa : i64 (fold-label-ordinal data pa ea a-labels a-starts)]
              [ob : i64 (fold-label-ordinal data pb eb b-labels b-starts)]
              (when (not (fold-token-start? other prev)) (return false))
              (when
                (if (or (>= oa 0) (>= ob 0))
                  (!= oa ob)
                  (or
                    (!= (- ea pa) (- eb pb))
                    (not (same-range? data pa pb (- ea pa)))))
                (return false))
              (set! prev (ptr-read (ptr-offset data (- ea 1))))
              (set! pa ea)
              (set! pb eb))
            (begin
              (when (!= byte other) (return false))
              (set! prev byte)
              (+= pa 1)
              (+= pb 1)))))
      (and (= pa a-footer) (= pb b-footer)))))

;; Advances twin `u`'s label cursor past its next label line, appending that
;; line when writing; returns the new length.
(define (fold-emit-next-label!
  [data : (Ptr u8)]
  [units : (& units i64_vec.Vec)]
  [table : (MutPtr i64)]
  [u : i64]
  [out : (MutPtr u8)]
  [write? : bool]
  [written : i64]) : i64
  (let
    [pos : i64 (fold-get table u fold-cursor)]
    [limit : i64 (fold-field units u fold-footer)]
    [result : i64 written]
    [found : bool false]
    (while (and (not found) (< pos limit))
      (let
        [end : i64 (line-end data pos limit)]
        (when
          (label-line? data pos end)
          (set!
            result
            (emit-bytes!
              out
              write?
              written
              (unsafe
                (ptr-offset data pos))
              (- end pos)))
          (set! found true))
        (set! pos end)))
    (fold-put! table u fold-cursor pos)
    result))

;; Appends `prefix S middle [S] suffix` for unit `u` when writing.
(define (fold-emit-name-line!
  [data : (Ptr u8)]
  [units : (& units i64_vec.Vec)]
  [u : i64]
  [prefix : String]
  [middle : String]
  [twice : bool]
  [out : (MutPtr u8)]
  [write? : bool]
  [written : i64]) : i64
  (let
    [name : (Ptr u8)
      (unsafe
        (ptr-offset data (fold-field units u fold-name)))]
    [n : i64
      (- (fold-field units u fold-name-end) (fold-field units u fold-name))]
    [w : i64
      (emit-bytes! out write? (emit-text! out write? written prefix) name n)]
    (set! w (emit-text! out write? w middle))
    (when
      twice
      (set! w (emit-text! out write? (emit-bytes! out write? w name n) "\n")))
    w))

;; Writes the folded text: a folded unit is left out (but for its COFF
;; .xdata); a kept unit with folded twins gains their symbols at its entry,
;; their labels after each of its own, and (ELF) their `.size` lines.
(define (fold-render-into
  [data : (Ptr u8)]
  [length : i64]
  [coff : bool]
  [units : (& units i64_vec.Vec)]
  [table : (MutPtr i64)]
  [out : (MutPtr u8)]) : i64
  (let
    [count : i64 (/ (i64_vec.len units) fold-stride)]
    [written : i64 0]
    [copied : i64 0]
    (for [index (iterator.range 0 count)]
      (let
        [body : i64 (fold-field units index fold-body)]
        [footer : i64 (fold-field units index fold-footer)]
        [end-of-unit : i64 (fold-field units index fold-end)]
        [first : i64 (fold-get table index fold-first-twin)]
        (cond
          [(>= (fold-get table index fold-canonical) 0)
            (set!
              written
              (emit-bytes!
                out
                true
                written
                (unsafe
                  (ptr-offset data copied))
                (- (fold-field units index fold-header) copied)))
            (when
              coff
              (let
                [pos : i64 (line-end data footer end-of-unit)]
                [keep : bool false]
                (while (< pos end-of-unit)
                  (let
                    [end : i64 (line-end data pos end-of-unit)]
                    (when
                      (has-prefix? data pos end "    .pushsection ")
                      (set!
                        keep
                        (has-prefix? data pos end "    .pushsection .xdata")))
                    (when
                      keep
                      (set!
                        written
                        (emit-bytes!
                          out
                          true
                          written
                          (unsafe
                            (ptr-offset data pos))
                          (- end pos))))
                    (set! pos end)))))
            (set! copied end-of-unit)]
          [(>= first 0)
            (set!
              written
              (emit-bytes!
                out
                true
                written
                (unsafe
                  (ptr-offset data copied))
                (- body copied)))
            (let
              [twin : i64 first]
              (while (>= twin 0)
                (set!
                  written
                  (fold-emit-name-line!
                    data
                    units
                    twin
                    ".globl "
                    "\n"
                    false
                    out
                    true
                    written))
                (when
                  (not coff)
                  (set!
                    written
                    (fold-emit-name-line!
                      data
                      units
                      twin
                      "    .type "
                      ",@function\n"
                      false
                      out
                      true
                      written)))
                (fold-put!
                  table
                  twin
                  fold-cursor
                  (fold-field units twin fold-body))
                (set! twin (fold-get table twin fold-next-twin))))
            (let
              [pos : i64 body]
              (while (< pos footer)
                (let
                  [end : i64 (line-end data pos footer)]
                  [twin : i64
                    (if (label-line? data pos end)
                      first
                      -1)]
                  (set!
                    written
                    (emit-bytes!
                      out
                      true
                      written
                      (unsafe
                        (ptr-offset data pos))
                      (- end pos)))
                  (while (>= twin 0)
                    (set!
                      written
                      (fold-emit-next-label!
                        data
                        units
                        table
                        twin
                        out
                        true
                        written))
                    (set! twin (fold-get table twin fold-next-twin)))
                  (set! pos end))))
            (set!
              written
              (emit-bytes!
                out
                true
                written
                (unsafe
                  (ptr-offset data footer))
                (- end-of-unit footer)))
            (let
              [twin : i64
                (if coff
                  -1
                  first)]
              (while (>= twin 0)
                (set!
                  written
                  (fold-emit-name-line!
                    data
                    units
                    twin
                    "    .size "
                    ", . - "
                    true
                    out
                    true
                    written))
                (set! twin (fold-get table twin fold-next-twin))))
            (set! copied end-of-unit)]
          [else unit])))
    (emit-bytes!
      out
      true
      written
      (unsafe
        (ptr-offset data copied))
      (- length copied))))

(define (fold-symbol-hash [symbol : (& str)]) : i64
  (tuple-ref
    (symbol-token
      (unsafe
        (string-data symbol))
      0
      (string.string-length symbol))
    0))

;; See the comment above `fold-stride`.
(define (fold-identical-functions
  [asm : String]
  [export-hashes : (& (__tl_dyn-array i64))]
  [coff : bool]) : String
  (let
    [data : (Ptr u8)
      (unsafe
        (string-data (& asm)))]
    [length : i64 (string.string-length (& asm))]
    [units : i64_vec.Vec (fold-scan-units data length coff)]
    [count : i64 (/ (i64_vec.len (& units)) fold-stride)]
    [shapes : label_map.Map (label_map.with-capacity (* 2 count))]
    [taken : label_map.Map (fold-taken-names data length (& units))]
    [exact : label_map.Map (label_map.with-capacity 1024)]
    [labels : label_map.Map (label_map.with-capacity 64)]
    [starts : i64_vec.Vec (i64_vec.with-capacity 64)]
    [kept-labels : label_map.Map (label_map.with-capacity 64)]
    [kept-starts : i64_vec.Vec (i64_vec.with-capacity 64)]
    [indexed-kept : i64 -1]
    [table : (MutPtr i64)
      (unsafe
        (ptr-cast
          (runtime.runtime-alloc (* (+ (* count fold-slots) 1) 8))
          : (MutPtr i64)))]
    [folded : i64 0]
    (for [i (iterator.range 0 (array-length export-hashes))]
      (label_map.insert-ref! (&mut taken) (array-ref export-hashes i) 1))
    (for [index (iterator.range 0 count)]
      (let
        [shape : i64 (fold-field (& units) index fold-shape)]
        (label_map.insert-ref!
          (&mut shapes)
          shape
          (+ (label_map.get-value-or (& shapes) shape 0) 1))
        (for [slot (iterator.range 0 fold-slots)]
          (fold-put! table index slot -1))))
    (for [index (iterator.range 0 count)]
      (when
        (>
          (label_map.get-value-or
            (& shapes)
            (fold-field (& units) index fold-shape)
            0)
          1)
        (fold-unit-labels! data (& units) index (&mut labels) (&mut starts))
        (unless
          (any? [at (& starts)]
            (!=
              (label_map.get-value-or
                (& taken)
                (tuple-ref
                  (symbol-token
                    data
                    (deref at)
                    (fold-field (& units) index fold-footer))
                  0)
                0)
              0))
          (let
            [hash : i64
              (fold-exact-hash
                data
                (fold-field (& units) index fold-body)
                (fold-field (& units) index fold-footer)
                (& labels)
                (& starts))]
            [kept : i64 (- (label_map.get-value-or (& exact) hash 0) 1)]
            (when
              (and (>= kept 0) (!= indexed-kept kept))
              (fold-unit-labels!
                data
                (& units)
                kept
                (&mut kept-labels)
                (&mut kept-starts))
              (set! indexed-kept kept))
            (cond
              [(< kept 0) (label_map.insert-ref! (&mut exact) hash (+ index 1))]
              [(and
                (=
                  (fold-field (& units) kept fold-unwind)
                  (fold-field (& units) index fold-unwind))
                (fold-same-body?
                  data
                  (fold-field (& units) kept fold-body)
                  (fold-field (& units) kept fold-footer)
                  (& kept-labels)
                  (& kept-starts)
                  (fold-field (& units) index fold-body)
                  (fold-field (& units) index fold-footer)
                  (& labels)
                  (& starts)))
                ;; Twins chain in text order behind the kept unit.
                (let
                  [tail : i64 (fold-get table kept fold-last-twin)]
                  (if (< tail 0)
                    (fold-put! table kept fold-first-twin index)
                    (fold-put! table tail fold-next-twin index))
                  (fold-put! table kept fold-last-twin index))
                (fold-put! table index fold-canonical kept)
                (+= folded 1)]
              [else unit])))))
    (if (= folded 0)
      asm
      ;; Folding only removes text, so the input length bounds the output.
      (let
        [out : (MutPtr u8) (runtime.runtime-alloc (+ length 1))]
        [size : i64 (fold-render-into data length coff (& units) table out)]
        (unsafe
          (ptr-write! (ptr-offset out size) 0)
          (string-from-bytes (ptr-cast out : (Ptr u8)) size))))))