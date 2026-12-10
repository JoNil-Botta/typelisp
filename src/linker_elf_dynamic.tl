;; Pure ELF64 dynamic-symbol codec for #8296, shared with the DSO reader:
;; dynamic tags, the .dynamic array, .dynsym/.dynstr, SysV .hash and GNU
;; .gnu.hash. Values are wire values, independent of host loader or linker
;; state. Decoders read caller-supplied byte views and report absolute offsets
;; into them; every encoder validates its output with the same decoder.
(import linker_elf_object_reader as elf)
(import linker_elf_version_codec as versions)
(import stdlib.iterator)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as bytes)
(import stdlib.string)
(import stdlib.math)

(define dt-null : i64
  0)
(define dt-needed : i64
  1)
(define dt-pltrelsz : i64
  2)
(define dt-pltgot : i64
  3)
(define dt-hash : i64
  4)
(define dt-strtab : i64
  5)
(define dt-symtab : i64
  6)
(define dt-rela : i64
  7)
(define dt-relasz : i64
  8)
(define dt-relaent : i64
  9)
(define dt-strsz : i64
  10)
(define dt-syment : i64
  11)
(define dt-init : i64
  12)
(define dt-fini : i64
  13)
(define dt-soname : i64
  14)
(define dt-rpath : i64
  15)
(define dt-rel : i64
  17)
(define dt-debug : i64
  21)
(define dt-pltrel : i64
  20)
(define dt-jmprel : i64
  23)
(define dt-init-array : i64
  25)
(define dt-fini-array : i64
  26)
(define dt-init-arraysz : i64
  27)
(define dt-fini-arraysz : i64
  28)
(define dt-runpath : i64
  29)
(define dt-flags : i64
  30)
(define dt-preinit-array : i64
  32)
(define dt-preinit-arraysz : i64
  33)
(define dt-relr : i64
  36)
(define dt-gnu-hash : i64
  1879047925)
(define dt-versym : i64
  1879048176)
(define dt-relacount : i64
  1879048185)
(define dt-flags-1 : i64
  1879048187)
(define dt-verdef : i64
  1879048188)
(define dt-verdefnum : i64
  1879048189)
(define dt-verneed : i64
  1879048190)
(define dt-verneednum : i64
  1879048191)

;; DT_FLAGS and DT_FLAGS_1 bits.
(define df-bind-now : u64
  (cast 8 : u64))
(define df-static-tls : u64
  (cast 16 : u64))
(define df-1-now : u64
  (cast 1 : u64))
(define df-1-pie : u64
  (cast 134217728 : u64))

(define (gnu-hash [data : (& b (__tl_dyn-array u8))] [start : i64] [end : i64]) : i64
  (let
    [hash : i64 5381]
    [at : i64 start]
    (while (< at end)
      (set! hash (bit-and (+ (* hash 33) (le.byte-le-at data at)) 4294967295))
      (set! at (+ at 1)))
    hash))

;; The caller proves the span present. SysV uses the version codec's hash.
(define (name-hash
  [strings : (& b (__tl_dyn-array u8))]
  [name : (& n elf.ElfSpan)]
  [gnu : bool]) : i64
  (if gnu
    (gnu-hash strings name.offset (+ name.offset name.size))
    (versions.elf-hash strings name.offset (+ name.offset name.size))))

;; ELFCLASS64 bloom word index and the two bits one name sets in that word.
(define (gnu-bloom-word [name-hash : i64] [bloom-size : i64]) : i64
  (% (/ name-hash 64) bloom-size))

(define (gnu-bloom-mask [name-hash : i64] [bloom-shift : i64]) : u64
  (bit-or
    (shl (cast 1 : u64) (% name-hash 64))
    (shl (cast 1 : u64) (% (shr name-hash bloom-shift) 64))))

(define (string-tag? [tag : i64]) : bool
  (or (= tag dt-needed) (= tag dt-soname) (= tag dt-rpath) (= tag dt-runpath)))

(define (singleton-tag? [tag : i64]) : bool
  (or
    (= tag dt-hash)
    (= tag dt-gnu-hash)
    (= tag dt-strtab)
    (= tag dt-symtab)
    (= tag dt-strsz)
    (= tag dt-syment)
    (= tag dt-soname)
    (= tag dt-rpath)
    (= tag dt-runpath)
    (= tag dt-flags)
    (= tag dt-flags-1)
    (= tag dt-versym)
    (= tag dt-verdef)
    (= tag dt-verdefnum)
    (= tag dt-verneed)
    (= tag dt-verneednum)))

(define (pointer-field [tag : i64]) : String
  (cond
    [(= tag dt-pltgot) "DT_PLTGOT"]
    [(= tag dt-hash) "DT_HASH"]
    [(= tag dt-strtab) "DT_STRTAB"]
    [(= tag dt-symtab) "DT_SYMTAB"]
    [(= tag dt-rela) "DT_RELA"]
    [(= tag dt-init) "DT_INIT"]
    [(= tag dt-fini) "DT_FINI"]
    [(= tag dt-rel) "DT_REL"]
    [(= tag dt-jmprel) "DT_JMPREL"]
    [(= tag dt-init-array) "DT_INIT_ARRAY"]
    [(= tag dt-fini-array) "DT_FINI_ARRAY"]
    [(= tag dt-preinit-array) "DT_PREINIT_ARRAY"]
    [(= tag dt-relr) "DT_RELR"]
    [(= tag dt-gnu-hash) "DT_GNU_HASH"]
    [(= tag dt-versym) "DT_VERSYM"]
    [(= tag dt-verdef) "DT_VERDEF"]
    [(= tag dt-verneed) "DT_VERNEED"]
    [else "DT-pointer"]))

(define (pointer-tag? [tag : i64]) : bool
  (or
    (= tag dt-pltgot)
    (= tag dt-hash)
    (= tag dt-strtab)
    (= tag dt-symtab)
    (= tag dt-rela)
    (= tag dt-init)
    (= tag dt-fini)
    (= tag dt-rel)
    (= tag dt-jmprel)
    (= tag dt-init-array)
    (= tag dt-fini-array)
    (= tag dt-preinit-array)
    (= tag dt-relr)
    (= tag dt-gnu-hash)
    (= tag dt-versym)
    (= tag dt-verdef)
    (= tag dt-verneed)))

(defenum DynamicErrorKind
  (Truncated)
  (Unterminated)
  (DuplicateTag)
  (BadString)
  (BadSymbol)
  (BadHeader)
  (BadBucket)
  (BadChain)
  (BadBloom)
  (BadOrder)
  (ResourceLimit))

;; Field names are fixed literals; hostile input cannot allocate diagnostics.
(defstruct DynamicError
  (kind DynamicErrorKind)
  (field String)
  (offset i64))

(defstruct DynamicLimits
  (max-entries i64)
  (max-symbols i64)
  (max-work i64))

(define (default-limits) : DynamicLimits
  (DynamicLimits 65536 1048576 536870912))

(defstruct DynamicCheck
  (ok bool)
  (error DynamicError)
  (left i64)
  (limits DynamicLimits))

(define (fail!
  [check : (&mut c DynamicCheck)]
  [valid : bool]
  [kind : DynamicErrorKind]
  [field : (& f str)]
  [at : i64]) : unit
  (when
    (and check.ok (not valid))
    (set! check.ok false)
    (set! check.error (DynamicError kind (string.copy field) at)))
  unit)

(define (charge! [check : (&mut c DynamicCheck)] [amount : i64] [at : i64]) : unit
  (fail!
    check
    (and (>= amount 0) (<= amount check.left))
    (ResourceLimit)
    "work-limit"
    at)
  (when check.ok (-= check.left amount))
  unit)

(define (new-check [limits : (& l DynamicLimits)]) : DynamicCheck
  (let
    [check : DynamicCheck
      (DynamicCheck
        true
        (DynamicError (ResourceLimit) "" 0)
        limits.max-work
        (DynamicLimits limits.max-entries limits.max-symbols limits.max-work))]
    (fail!
      (&mut check)
      (and
        (>= limits.max-entries 0)
        (>= limits.max-symbols 0)
        (>= limits.max-work 0))
      (ResourceLimit)
      "limits"
      0)
    check))

(define (view!
  [check : (&mut c DynamicCheck)]
  [data : (& b (__tl_dyn-array u8))]
  [offset : i64]
  [size : i64]
  [field : (& f str)]) : unit
  (fail!
    check
    (and
      (>= offset 0)
      (>= size 0)
      (bytes.range-present? (array-length data) offset size))
    (Truncated)
    field
    offset))

;; One (tag, value) row. Encoders append DT_NULL; decoders stop at it and
;; omit it, so (decode (encode rows)) returns rows.
(defstruct DynamicEntry
  (tag i64)
  (value u64))

(define (decode-dynamic
  [data : (& b (__tl_dyn-array u8))]
  [offset : i64]
  [size : i64]
  [check : (&mut c DynamicCheck)]) : (__tl_dyn-array DynamicEntry)
  (view! check data offset size "dynamic-range")
  (fail! check (= (% size 16) 0) (BadHeader) "dynamic-size" offset)
  (let
    [count : i64 0]
    [found : bool false]
    (while (and check.ok (not found) (< count (/ size 16)))
      (fail!
        check
        (< count check.limits.max-entries)
        (ResourceLimit)
        "dynamic-limit"
        (+ offset (* count 16)))
      (charge! check 16 (+ offset (* count 16)))
      (when
        check.ok
        (set! found (= (le.read-u64 data (+ offset (* count 16))) dt-null))
        (+= count 1)))
    (fail! check found (Unterminated) "DT_NULL" (+ offset size))
    (unless check.ok (return (__tl_make-array DynamicEntry 0)))
    (let
      [out : (__tl_dyn-array DynamicEntry)
        (__tl_make-array DynamicEntry (- count 1))]
      [i : i64 0]
      (while (and check.ok (< i (- count 1)))
        (let
          [at : i64 (+ offset (* i 16))]
          [tag : i64 (le.read-u64 data at)]
          [j : i64 0]
          (when
            (singleton-tag? tag)
            (while (and check.ok (< j i))
              (charge! check 1 at)
              (fail!
                check
                (!= (array-ref out j).tag tag)
                (DuplicateTag)
                "duplicate-DT-tag"
                at)
              (+= j 1)))
          (set! (array-ref out i) (DynamicEntry tag (elf.word data (+ at 8)))))
        (+= i 1))
      (if check.ok
        out
        (__tl_make-array DynamicEntry 0)))))

(define (encode-dynamic
  [entries : (& e (__tl_dyn-array DynamicEntry))]
  [check : (&mut c DynamicCheck)]) : (__tl_dyn-array u8)
  (let
    [count : i64 (array-length entries)]
    (fail!
      check
      (< count check.limits.max-entries)
      (ResourceLimit)
      "dynamic-limit"
      0)
    (charge! check (* (+ count 1) 16) 0)
    (unless check.ok (return (__tl_make-array u8 0)))
    (let
      [out : (__tl_dyn-array u8) (__tl_make-array u8 (* (+ count 1) 16))]
      (for [i (iterator.range 0 count)]
        (let
          [entry : (& e DynamicEntry) (& (array-ref entries i))]
          (fail! check (!= entry.tag dt-null) (Unterminated) "DT_NULL" (* i 16))
          (le.set-u64! (&mut out) (* i 16) entry.tag)
          (le.set-u64! (&mut out) (+ (* i 16) 8) (cast entry.value : i64))))
      (let
        [_rows : (__tl_dyn-array DynamicEntry)
          (decode-dynamic (& out) 0 (array-length out) check)]
        (if check.ok
          out
          (__tl_make-array u8 0))))))

;; An Elf64_Sym row. `name` indexes .dynstr; callers resolve it there.
(defstruct DynamicSymbol
  (name i64)
  (info i64)
  (other i64)
  (section i64)
  (value u64)
  (size u64))

(define (symbol-at [data : (& b (__tl_dyn-array u8))] [at : i64]) : DynamicSymbol
  (DynamicSymbol
    (le.read-u32 data at)
    (le.byte-le-at data (+ at 4))
    (le.byte-le-at data (+ at 5))
    (le.read-u16 data (+ at 6))
    (elf.word data (+ at 8))
    (elf.word data (+ at 16))))

;; Row zero is the null symbol, and every STB_LOCAL row precedes the others.
(define (check-dynsym!
  [data : (& b (__tl_dyn-array u8))]
  [offset : i64]
  [count : i64]
  [check : (&mut c DynamicCheck)]) : unit
  (fail! check (> count 0) (BadSymbol) "dynsym-zero" offset)
  (fail!
    check
    (<= count check.limits.max-symbols)
    (ResourceLimit)
    "symbol-limit"
    offset)
  (fail!
    check
    (<= count (/ (array-length data) 24))
    (Truncated)
    "DT_SYMTAB"
    offset)
  (when check.ok (view! check data offset (* count 24) "DT_SYMTAB"))
  (charge! check count offset)
  (let
    [global-seen : bool false]
    [i : i64 0]
    (while (and check.ok (< i count))
      (let
        [at : i64 (+ offset (* i 24))]
        [binding : i64 (shr (le.byte-le-at data (+ at 4)) 4)]
        (if (= binding 0)
          (fail!
            check
            (not global-seen)
            (BadSymbol)
            "dynsym-local-order"
            (+ at 4))
          (set! global-seen true))
        (when
          (= i 0)
          (let
            [zero : DynamicSymbol (symbol-at data at)]
            (fail!
              check
              (and
                (= zero.name 0)
                (= zero.info 0)
                (= zero.other 0)
                (= zero.section 0)
                (= zero.value (cast 0 : u64))
                (= zero.size (cast 0 : u64)))
              (BadSymbol)
              "dynsym-zero"
              at))))
      (+= i 1)))
  unit)

(define (decode-dynsym
  [data : (& b (__tl_dyn-array u8))]
  [offset : i64]
  [count : i64]
  [check : (&mut c DynamicCheck)]) : (__tl_dyn-array DynamicSymbol)
  (check-dynsym! data offset count check)
  (unless check.ok (return (__tl_make-array DynamicSymbol 0)))
  (let
    [out : (__tl_dyn-array DynamicSymbol) (__tl_make-array DynamicSymbol count)]
    (for [i (iterator.range 0 count)]
      (set! (array-ref out i) (symbol-at data (+ offset (* i 24)))))
    out))

(define (encode-dynsym
  [symbols : (& s (__tl_dyn-array DynamicSymbol))]
  [check : (&mut c DynamicCheck)]) : (__tl_dyn-array u8)
  (let
    [count : i64 (array-length symbols)]
    (fail!
      check
      (<= count check.limits.max-symbols)
      (ResourceLimit)
      "symbol-limit"
      0)
    (charge! check (* count 24) 0)
    (unless check.ok (return (__tl_make-array u8 0)))
    (let
      [out : (__tl_dyn-array u8) (__tl_make-array u8 (* count 24))]
      (for [i (iterator.range 0 count)]
        (let
          [symbol : (& s DynamicSymbol) (& (array-ref symbols i))]
          [at : i64 (* i 24)]
          (fail!
            check
            (and
              (>= symbol.name 0)
              (<= symbol.name 4294967295)
              (>= symbol.info 0)
              (<= symbol.info 255)
              (>= symbol.other 0)
              (<= symbol.other 255)
              (>= symbol.section 0)
              (<= symbol.section 65535))
            (BadSymbol)
            "dynsym-field"
            at)
          (le.set-u32! (&mut out) at symbol.name)
          (set! (array-ref out (+ at 4)) (cast symbol.info : u8))
          (set! (array-ref out (+ at 5)) (cast symbol.other : u8))
          (le.set-u16! (&mut out) (+ at 6) symbol.section)
          (le.set-u64! (&mut out) (+ at 8) (cast symbol.value : i64))
          (le.set-u64! (&mut out) (+ at 16) (cast symbol.size : i64))))
      (when check.ok (check-dynsym! (& out) 0 count check))
      (if check.ok
        out
        (__tl_make-array u8 0)))))

;; A non-empty string table starts and ends with NUL. `size-at` is where the
;; caller found the size (DT_STRSZ, or zero for a standalone table).
(define (check-dynstr!
  [data : (& b (__tl_dyn-array u8))]
  [offset : i64]
  [size : i64]
  [size-at : i64]
  [check : (&mut c DynamicCheck)]) : unit
  (fail! check (> size 0) (BadString) "DT_STRSZ-empty" size-at)
  (when check.ok (view! check data offset size "DT_STRTAB"))
  (when
    check.ok
    (fail!
      check
      (and
        (= (le.byte-le-at data offset) 0)
        (= (le.byte-le-at data (- (+ offset size) 1)) 0))
      (BadString)
      "dynstr-boundaries"
      offset))
  unit)

;; Name `i` occupies span `i` of `names`; the empty name shares offset zero.
(defstruct Dynstr
  (bytes (__tl_dyn-array u8))
  (names (__tl_dyn-array elf.ElfSpan)))

(define (encode-dynstr
  [names : (& n (__tl_dyn-array String))]
  [check : (&mut c DynamicCheck)]) : Dynstr
  (let
    [size : i64 1]
    [empty : Dynstr
      (Dynstr (__tl_make-array u8 0) (__tl_make-array elf.ElfSpan 0))]
    (for [i (iterator.range 0 (array-length names))]
      (let
        [length : i64 (string.string-length (array-ref names i))]
        (charge! check (+ length 1) i)
        (when (> length 0) (+= size (+ length 1)))))
    (fail! check (<= size 4294967295) (ResourceLimit) "dynstr-size" 0)
    (unless check.ok (return empty))
    (let
      [out : Dynstr
        (Dynstr
          (__tl_make-array u8 size)
          (__tl_make-array elf.ElfSpan (array-length names)))]
      [at : i64 1]
      (for [i (iterator.range 0 (array-length names))]
        (let
          [name : (& n str) (& (array-ref names i))]
          [length : i64 (string.string-length name)]
          (if (= length 0)
            (set! (array-ref out.names i) (elf.ElfSpan 0 0))
            (begin
              (for [j (iterator.range 0 length)]
                (let
                  [byte : i64 (cast (string.char-at name j) : i64)]
                  (fail! check (!= byte 0) (BadString) "dynstr-name" i)
                  (set! (array-ref out.bytes (+ at j)) (cast byte : u8))))
              (set! (array-ref out.names i) (elf.ElfSpan at length))
              (+= at (+ length 1))))))
      (check-dynstr! (& out.bytes) 0 size 0 check)
      (if check.ok
        out
        empty))))

(defstruct HashTable
  (span elf.ElfSpan)
  (buckets i64)
  (symbol-offset i64)
  (bloom-size i64)
  (bloom-shift i64)
  (bucket-offset i64)
  (chain-offset i64)
  (symbol-count i64)
  (chain-count i64))

(define (empty-hash) : HashTable
  (HashTable (elf.ElfSpan 0 0) 0 0 0 0 0 0 0 0))

;; Parse a table at [offset, offset+size); `size` may run past its end, as a
;; mapped file tail does. A GNU table's symbol count comes from its chains.
(define (parse-hash
  [data : (& b (__tl_dyn-array u8))]
  [offset : i64]
  [size : i64]
  [gnu : bool]
  [check : (&mut c DynamicCheck)]) : HashTable
  (let
    [out : HashTable (empty-hash)]
    [field : String
      (if gnu
        "DT_GNU_HASH"
        "DT_HASH")]
    [header : i64
      (if gnu
        16
        8)]
    (view! check data offset size field)
    (fail! check (>= size header) (BadHeader) field offset)
    (charge! check header offset)
    (unless check.ok (return out))
    (let
      [buckets : i64 (le.read-u32 data offset)]
      [second : i64 (le.read-u32 data (+ offset 4))]
      [bloom : i64
        (if gnu
          (le.read-u32 data (+ offset 8))
          0)]
      [shift : i64
        (if gnu
          (le.read-u32 data (+ offset 12))
          0)]
      [prefix : i64 (+ header (* bloom 8))]
      (fail!
        check
        (and (> buckets 0) (<= prefix size) (<= buckets (/ (- size prefix) 4)))
        (BadHeader)
        field
        offset)
      (fail!
        check
        (<= second check.limits.max-symbols)
        (ResourceLimit)
        "symbol-limit"
        (+ offset 4))
      (when
        gnu
        (fail!
          check
          (and
            (> second 0)
            (> bloom 0)
            (= (bit-and bloom (- bloom 1)) 0)
            (< shift 64))
          (BadHeader)
          "GNU-hash-header"
          (+ offset 4)))
      (unless check.ok (return out))
      (let
        [bucket-at : i64 (+ offset prefix)]
        [chain-at : i64 (+ bucket-at (* buckets 4))]
        [count : i64 second]
        (if gnu
          (let
            [i : i64 0]
            (while (and check.ok (< i buckets))
              (charge! check 4 (+ bucket-at (* i 4)))
              (unless check.ok (return out))
              (let
                [symbol : i64 (le.read-u32 data (+ bucket-at (* i 4)))]
                [done : bool (= symbol 0)]
                (unless
                  done
                  (fail!
                    check
                    (>= symbol second)
                    (BadBucket)
                    "GNU-hash-bucket"
                    (+ bucket-at (* i 4))))
                (while (and check.ok (not done))
                  (fail!
                    check
                    (< symbol check.limits.max-symbols)
                    (ResourceLimit)
                    "symbol-limit"
                    (+ bucket-at (* i 4)))
                  (let
                    [at : i64 (+ chain-at (* (- symbol second) 4))]
                    (fail!
                      check
                      (bytes.range-present? (+ offset size) at 4)
                      (BadChain)
                      "GNU-hash-chain"
                      at)
                    (charge! check 4 at)
                    (when
                      check.ok
                      (set! done (!= (bit-and (le.read-u32 data at) 1) 0))
                      (set! count (math.i64-max count (+ symbol 1)))
                      (+= symbol 1)))))
              (+= i 1)))
          (begin
            (fail!
              check
              (and (> count 0) (<= count (/ (- (+ offset size) chain-at) 4)))
              (BadHeader)
              "SysV-hash-chain-size"
              (+ offset 4))
            (charge! check (* (+ count buckets) 4) chain-at)))
        (when
          check.ok
          (set!
            out
            (HashTable
              (elf.ElfSpan
                offset
                (+
                  prefix
                  (* buckets 4)
                  (*
                    (if gnu
                      (- count second)
                      count)
                    4)))
              buckets
              (if gnu
                second
                0)
              bloom
              shift
              bucket-at
              chain-at
              count
              (if gnu
                (- count second)
                count))))))
    out))

;; Every reachable symbol hashes to its bucket, its GNU chain value and bloom
;; bits match its name, no symbol is reached twice and every hashed symbol is
;; reached. `names` holds each dynsym row's name span inside `strings`;
;; `symtab` locates rows for diagnostics only.
(define (validate-hash
  [table : (& t (__tl_dyn-array u8))]
  [hash : (& h HashTable)]
  [strings : (& s (__tl_dyn-array u8))]
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [symtab : i64]
  [gnu : bool]
  [check : (&mut c DynamicCheck)]) : unit
  (when (= hash.span.size 0) (return unit))
  (fail!
    check
    (<= hash.symbol-count (array-length names))
    (BadHeader)
    "hash-symbol-count"
    (+ hash.span.offset 4))
  (charge! check hash.symbol-count hash.span.offset)
  (unless check.ok (return unit))
  (let
    [seen : (__tl_dyn-array bool) (__tl_make-array bool hash.symbol-count)]
    [bucket : i64 0]
    (unless
      gnu
      (fail!
        check
        (= (le.read-u32 table hash.chain-offset) 0)
        (BadChain)
        "SysV-hash-zero"
        hash.chain-offset)
      (let
        [i : i64 0]
        (while (and check.ok (< i hash.symbol-count))
          (charge! check 1 (+ hash.chain-offset (* i 4)))
          (fail!
            check
            (<
              (le.read-u32 table (+ hash.chain-offset (* i 4)))
              hash.symbol-count)
            (BadChain)
            "SysV-hash-chain"
            (+ hash.chain-offset (* i 4)))
          (+= i 1))))
    (while (and check.ok (< bucket hash.buckets))
      (charge! check 1 (+ hash.bucket-offset (* bucket 4)))
      (let
        [index : i64 (le.read-u32 table (+ hash.bucket-offset (* bucket 4)))]
        [done : bool (= index 0)]
        (while (and check.ok (not done))
          (fail!
            check
            (and (>= index hash.symbol-offset) (< index hash.symbol-count))
            (BadBucket)
            "hash-symbol"
            (+ hash.bucket-offset (* bucket 4)))
          (unless check.ok (return unit))
          (fail!
            check
            (not (array-ref seen index))
            (BadChain)
            "hash-cycle-or-overlap"
            (+ hash.chain-offset (* (- index hash.symbol-offset) 4)))
          (set! (array-ref seen index) true)
          (let
            [at : i64 (+ hash.chain-offset (* (- index hash.symbol-offset) 4))]
            [value : i64 (le.read-u32 table at)]
            [name : (& n elf.ElfSpan) (& (array-ref names index))]
            (charge! check (+ 1 name.size) at)
            (fail!
              check
              (bytes.range-present?
                (array-length strings)
                name.offset
                name.size)
              (BadString)
              "dynstr-index"
              at)
            (unless check.ok (return unit))
            (let
              [hashed : i64 (name-hash strings name gnu)]
              (fail!
                check
                (= (% hashed hash.buckets) bucket)
                (BadBucket)
                "hash-bucket-name"
                at)
              (if gnu
                (let
                  [bloom-at : i64
                    (+
                      hash.span.offset
                      16
                      (* (gnu-bloom-word hashed hash.bloom-size) 8))]
                  [bloom : u64 (elf.word table bloom-at)]
                  [mask : u64 (gnu-bloom-mask hashed hash.bloom-shift)]
                  (fail!
                    check
                    (= (bit-and value 4294967294) (bit-and hashed 4294967294))
                    (BadChain)
                    "GNU-hash-value"
                    at)
                  (fail!
                    check
                    (= (bit-and bloom mask) mask)
                    (BadBloom)
                    "GNU-hash-bloom"
                    bloom-at)
                  (set! done (!= (bit-and value 1) 0))
                  (+= index 1))
                (begin
                  (set! index value)
                  (set! done (= value 0))))))))
      (+= bucket 1))
    (let
      [i : i64
        (if gnu
          (if (= hash.chain-count 0)
            hash.symbol-count
            hash.symbol-offset)
          1)]
      (while (and check.ok (< i hash.symbol-count))
        (charge! check 1 hash.span.offset)
        (fail!
          check
          (array-ref seen i)
          (BadChain)
          "hash-unreachable-symbol"
          (+ symtab (* i 24) 4))
        (+= i 1))))
  unit)

(define (validate-encoded!
  [out : (& o (__tl_dyn-array u8))]
  [strings : (& s (__tl_dyn-array u8))]
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [gnu : bool]
  [check : (&mut c DynamicCheck)]) : unit
  (when
    check.ok
    (let
      [parsed : HashTable (parse-hash out 0 (array-length out) gnu check)]
      (when check.ok (validate-hash out (& parsed) strings names 0 gnu check))))
  unit)

(define (check-names!
  [strings : (& s (__tl_dyn-array u8))]
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [check : (&mut c DynamicCheck)]) : unit
  (fail!
    check
    (and
      (> (array-length names) 0)
      (<= (array-length names) check.limits.max-symbols))
    (ResourceLimit)
    "symbol-limit"
    0)
  (for [i (iterator.range 0 (array-length names))]
    (let
      [name : (& n elf.ElfSpan) (& (array-ref names i))]
      (charge! check (+ name.size 1) i)
      (fail!
        check
        (bytes.range-present? (array-length strings) name.offset name.size)
        (BadString)
        "dynstr-index"
        i)))
  unit)

;; SysV .hash over every dynsym row but the null one. Each name is pushed on
;; the front of its bucket in row order, as lld does; GNU ld inserts in its
;; symbol-table walk order, which dynsym does not record.
(define (encode-sysv-hash
  [strings : (& s (__tl_dyn-array u8))]
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [buckets : i64]
  [check : (&mut c DynamicCheck)]) : (__tl_dyn-array u8)
  (let
    [count : i64 (array-length names)]
    (check-names! strings names check)
    (fail!
      check
      (and (> buckets 0) (<= buckets check.limits.max-symbols))
      (BadHeader)
      "DT_HASH"
      0)
    (charge! check (* (+ 2 buckets count) 4) 0)
    (unless check.ok (return (__tl_make-array u8 0)))
    (let
      [out : (__tl_dyn-array u8) (__tl_make-array u8 (* (+ 2 buckets count) 4))]
      [chain-at : i64 (* (+ 2 buckets) 4)]
      (le.set-u32! (&mut out) 0 buckets)
      (le.set-u32! (&mut out) 4 count)
      (for [i (iterator.range 1 count)]
        (let
          [bucket-at : i64
            (+
              8
              (*
                (% (name-hash strings (& (array-ref names i)) false) buckets)
                4))]
          (le.set-u32!
            (&mut out)
            (+ chain-at (* i 4))
            (le.read-u32 (& out) bucket-at))
          (le.set-u32! (&mut out) bucket-at i)))
      (validate-encoded! (& out) strings names false check)
      (if check.ok
        out
        (__tl_make-array u8 0)))))

(defstruct GnuHashParams
  (buckets i64)
  (symbol-offset i64)
  (bloom-size i64)
  (bloom-shift i64))

;; Rows at and after `symbol-offset` hashed by GNU bucket, stable within each
;; bucket. out[i] is the old row placed at new row i; earlier rows stay put.
(define (gnu-hash-order
  [strings : (& s (__tl_dyn-array u8))]
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [symbol-offset : i64]
  [buckets : i64]
  [check : (&mut c DynamicCheck)]) : (__tl_dyn-array i64)
  (let
    [count : i64 (array-length names)]
    (check-names! strings names check)
    (fail!
      check
      (and
        (> symbol-offset 0)
        (<= symbol-offset count)
        (> buckets 0)
        (<= buckets check.limits.max-symbols))
      (BadHeader)
      "GNU-hash-header"
      4)
    (charge! check (+ buckets (* count 2)) 0)
    (unless check.ok (return (__tl_make-array i64 0)))
    (let
      [order : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [starts : (__tl_dyn-array i64) (__tl_make-array i64 (+ buckets 1))]
      [rows : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      (for [i (iterator.range 0 symbol-offset)]
        (set! (array-ref order i) i))
      (for [i (iterator.range symbol-offset count)]
        (let
          [bucket : i64
            (% (name-hash strings (& (array-ref names i)) true) buckets)]
          (set! (array-ref rows i) bucket)
          (+= (array-ref starts (+ bucket 1)) 1)))
      (set! (array-ref starts 0) symbol-offset)
      (for [b (iterator.range 0 buckets)]
        (let
          [before : i64 (array-ref starts b)]
          (+= (array-ref starts (+ b 1)) before)))
      (for [i (iterator.range symbol-offset count)]
        (let
          [bucket : i64 (array-ref rows i)]
          [slot : i64 (array-ref starts bucket)]
          (set! (array-ref order slot) i)
          (+= (array-ref starts bucket) 1)))
      order)))

;; GNU .gnu.hash for rows [symbol-offset, len(names)). The caller owns the
;; order (see gnu-hash-order); an unsorted row is rejected, never reordered.
(define (encode-gnu-hash
  [strings : (& s (__tl_dyn-array u8))]
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [params : (& p GnuHashParams)]
  [check : (&mut c DynamicCheck)]) : (__tl_dyn-array u8)
  (let
    [count : i64 (array-length names)]
    [buckets : i64 params.buckets]
    [bloom-size : i64 params.bloom-size]
    (check-names! strings names check)
    (fail!
      check
      (and
        (> params.symbol-offset 0)
        (<= params.symbol-offset count)
        (> buckets 0)
        (<= buckets check.limits.max-symbols)
        (> bloom-size 0)
        (<= bloom-size check.limits.max-symbols)
        (= (bit-and bloom-size (- bloom-size 1)) 0)
        (>= params.bloom-shift 0)
        (< params.bloom-shift 64))
      (BadHeader)
      "GNU-hash-header"
      4)
    (unless check.ok (return (__tl_make-array u8 0)))
    (let
      [hashed : i64 (- count params.symbol-offset)]
      [bloom-at : i64 16]
      [bucket-at : i64 (+ 16 (* bloom-size 8))]
      [chain-at : i64 (+ bucket-at (* buckets 4))]
      [size : i64 (+ chain-at (* hashed 4))]
      (charge! check size 0)
      (unless check.ok (return (__tl_make-array u8 0)))
      (let
        [out : (__tl_dyn-array u8) (__tl_make-array u8 size)]
        [previous : i64 0]
        (le.set-u32! (&mut out) 0 buckets)
        (le.set-u32! (&mut out) 4 params.symbol-offset)
        (le.set-u32! (&mut out) 8 bloom-size)
        (le.set-u32! (&mut out) 12 params.bloom-shift)
        (for [i (iterator.range params.symbol-offset count)]
          (let
            [value : i64 (name-hash strings (& (array-ref names i)) true)]
            [bucket : i64 (% value buckets)]
            [word-at : i64 (+ bloom-at (* (gnu-bloom-word value bloom-size) 8))]
            [last : bool
              (or
                (= i (- count 1))
                (!=
                  (%
                    (name-hash strings (& (array-ref names (+ i 1))) true)
                    buckets)
                  bucket))]
            (fail! check (>= bucket previous) (BadOrder) "GNU-hash-order" i)
            (set! previous bucket)
            (le.set-u64!
              (&mut out)
              word-at
              (cast
                (bit-or
                  (elf.word (& out) word-at)
                  (gnu-bloom-mask value params.bloom-shift))
                : i64))
            (when
              (= (le.read-u32 (& out) (+ bucket-at (* bucket 4))) 0)
              (le.set-u32! (&mut out) (+ bucket-at (* bucket 4)) i))
            (le.set-u32!
              (&mut out)
              (+ chain-at (* (- i params.symbol-offset) 4))
              (bit-or
                (bit-and value 4294967294)
                (if last
                  1
                  0)))))
        (validate-encoded! (& out) strings names true check)
        (if check.ok
          out
          (__tl_make-array u8 0))))))