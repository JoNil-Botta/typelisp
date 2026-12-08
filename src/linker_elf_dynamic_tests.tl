;; Codec round trips, producer bytes and typed rejections for .dynamic,
;; .dynsym/.dynstr, SysV .hash and GNU .gnu.hash. Producer tables come from the
;; checked DSO fixtures; their headers were cross-checked once against
;; llvm-readobj --hash-table --gnu-hash-table (gcc-both: SysV 3 buckets and
;; 14 chains; GNU 3 buckets, symoffset 6, one mask word, shift 6, bloom
;; 0x121A014082602000).
(import linker_elf_dynamic as dynamic)
(import linker_elf_dso_reader as dso)
(import linker_elf_object_reader as elf)
(import stdlib.iterator)
(import stdlib.byte_le as le)
(import stdlib.test)
(import stdlib.io)

(include-bin gcc-both "../tests/fixtures/elf-dso/gcc-both.in")

(include-bin gcc-sysv "../tests/fixtures/elf-dso/gcc-sysv.in")

(include-bin clang-both "../tests/fixtures/elf-dso/clang-both.in")

(include-bin clang-sysv "../tests/fixtures/elf-dso/clang-sysv.in")

(include-bin empty-gnu "../tests/fixtures/elf-dso/gcc-empty-gnu.in")

(include-bin empty-both "../tests/fixtures/elf-dso/gcc-empty-both.in")

(include-bin musl "../tests/fixtures/elf-dso/musl-1.2.5.in")

(define (fresh) : dynamic.DynamicCheck
  (dynamic.new-check (& (dynamic.default-limits))))

(define (kind-name [kind : (& k dynamic.DynamicErrorKind)]) : String
  (match kind
    [(Truncated) "Truncated"]
    [(Unterminated) "Unterminated"]
    [(DuplicateTag) "DuplicateTag"]
    [(BadString) "BadString"]
    [(BadSymbol) "BadSymbol"]
    [(BadHeader) "BadHeader"]
    [(BadBucket) "BadBucket"]
    [(BadChain) "BadChain"]
    [(BadBloom) "BadBloom"]
    [(BadOrder) "BadOrder"]
    [(ResourceLimit) "ResourceLimit"]))

(define (assert-ok [check : (& c dynamic.DynamicCheck)] [message : String]) : unit
  (unless check.ok (test.assert-string-eq check.error.field "accepted" message))
  unit)

(define (assert-rejected
  [check : (& c dynamic.DynamicCheck)]
  [kind : String]
  [field : String]) : unit
  (test.assert-false check.ok "typed rejection")
  (test.assert-owned-string-eq
    (kind-name (& check.error.kind))
    kind
    "error kind")
  (test.assert-string-eq check.error.field field "error field")
  unit)

(define (same?
  [a : (& a (__tl_dyn-array u8))]
  [at : i64]
  [b : (& b (__tl_dyn-array u8))]) : bool
  (let
    [ok : bool (<= (+ at (array-length b)) (array-length a))]
    [i : i64 0]
    (while (and ok (< i (array-length b)))
      (set! ok (= (array-ref a (+ at i)) (array-ref b i)))
      (+= i 1))
    ok))

(define (copy-span [data : (& b (__tl_dyn-array u8))] [at : i64] [size : i64]) : (__tl_dyn-array
    u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 size)]
    (for [i (iterator.range 0 size)]
      (set! (array-ref out i) (array-ref data (+ at i))))
    out))

(define (read [data : (& input (__tl_dyn-array u8))]) : (dso.DsoObject input)
  (let
    [request : dso.DsoReadRequest
      (dso.DsoReadRequest
        (elf.ElfIdentity (cast 41 : u64) (cast 7 : u64))
        (dso.default-limits))]
    (match (dso.read-dso data (& request))
      [(ReadDso object) object]
      [(ReadFailed error) (io.panic error.field)])))

(define (name-spans [object : (& o (dso.DsoObject input))] [count : i64]) : (__tl_dyn-array
    elf.ElfSpan)
  (let
    [out : (__tl_dyn-array elf.ElfSpan) (__tl_make-array elf.ElfSpan count)]
    (for [i (iterator.range 0 count)]
      (set! (array-ref out i) (array-ref object.symbols i).name))
    out))

(define (gnu-params [hash : (& h dynamic.HashTable)]) : dynamic.GnuHashParams
  (dynamic.GnuHashParams
    hash.buckets
    hash.symbol-offset
    hash.bloom-size
    hash.bloom-shift))

(define (entries) : (__tl_dyn-array dynamic.DynamicEntry)
  (let
    [tags : (Array i64 12)
      (array
        dynamic.dt-needed
        dynamic.dt-soname
        dynamic.dt-runpath
        dynamic.dt-gnu-hash
        dynamic.dt-strtab
        dynamic.dt-rela
        dynamic.dt-relacount
        dynamic.dt-init-array
        dynamic.dt-flags
        dynamic.dt-flags-1
        dynamic.dt-debug
        dynamic.dt-needed)]
    [out : (__tl_dyn-array dynamic.DynamicEntry)
      (__tl_make-array dynamic.DynamicEntry 12)]
    (for [i (iterator.range 0 12)]
      (set!
        (array-ref out i)
        (dynamic.DynamicEntry (array-ref tags i) (cast (* i 4099) : u64))))
    (set! (array-ref out 8).value dynamic.df-bind-now)
    (set! (array-ref out 9).value (bit-or dynamic.df-1-now dynamic.df-1-pie))
    out))

(test
  dynamic-tag-array-round-trip-and-terminator
  (let
    [rows : (__tl_dyn-array dynamic.DynamicEntry) (entries)]
    [check : dynamic.DynamicCheck (fresh)]
    [wire : (__tl_dyn-array u8) (dynamic.encode-dynamic (& rows) (&mut check))]
    (assert-ok (& check) "encode .dynamic")
    (test.assert-i64-eq (array-length wire) (* 13 16) "rows plus DT_NULL")
    (test.assert-i64-eq (le.read-u64 (& wire) (* 12 16)) 0 "DT_NULL last")
    (let
      [decoded : (__tl_dyn-array dynamic.DynamicEntry)
        (dynamic.decode-dynamic (& wire) 0 (array-length wire) (&mut check))]
      (assert-ok (& check) "decode .dynamic")
      (test.assert-i64-eq (array-length decoded) 12 "row count")
      (for [i (iterator.range 0 12)]
        (test.assert-i64-eq
          (array-ref decoded i).tag
          (array-ref rows i).tag
          "tag")
        (test.assert-true
          (= (array-ref decoded i).value (array-ref rows i).value)
          "value")))
    (let
      [open : (__tl_dyn-array u8) (copy-span (& wire) 0 (* 12 16))]
      [unterminated : dynamic.DynamicCheck (fresh)]
      [_rows : (__tl_dyn-array dynamic.DynamicEntry)
        (dynamic.decode-dynamic
          (& open)
          0
          (array-length open)
          (&mut unterminated))]
      (assert-rejected (& unterminated) "Unterminated" "DT_NULL"))
    (let
      [twice : (__tl_dyn-array u8) (copy-span (& wire) 0 (array-length wire))]
      [duplicate : dynamic.DynamicCheck (fresh)]
      (le.set-u64! (&mut twice) 16 dynamic.dt-gnu-hash)
      (let
        [_rows : (__tl_dyn-array dynamic.DynamicEntry)
          (dynamic.decode-dynamic
            (& twice)
            0
            (array-length twice)
            (&mut duplicate))]
        (assert-rejected (& duplicate) "DuplicateTag" "duplicate-DT-tag")))
    (let
      [inner : (__tl_dyn-array dynamic.DynamicEntry) (entries)]
      [early : dynamic.DynamicCheck (fresh)]
      (set! (array-ref inner 3).tag dynamic.dt-null)
      (let
        [_wire : (__tl_dyn-array u8)
          (dynamic.encode-dynamic (& inner) (&mut early))]
        (assert-rejected (& early) "Unterminated" "DT_NULL")))))

(test
  dynamic-symbols-and-strings-round-trip
  (let
    [names : (__tl_dyn-array String) (__tl_make-array String 4)]
    [check : dynamic.DynamicCheck (fresh)]
    (set! (array-ref names 0) "")
    (set! (array-ref names 1) "local_helper")
    (set! (array-ref names 2) "api_function")
    (set! (array-ref names 3) "data")
    (let
      [strings : dynamic.Dynstr (dynamic.encode-dynstr (& names) (&mut check))]
      [symbols : (__tl_dyn-array dynamic.DynamicSymbol)
        (__tl_make-array dynamic.DynamicSymbol 4)]
      (assert-ok (& check) "encode .dynstr")
      (test.assert-i64-eq (array-length strings.bytes) 32 "NUL-separated names")
      (for [i (iterator.range 1 4)]
        (set!
          (array-ref symbols i)
          (dynamic.DynamicSymbol
            (array-ref strings.names i).offset
            (if (= i 1)
              2
              18)
            (if (= i 3)
              3
              0)
            (+ i 7)
            (cast (* i 4096) : u64)
            (cast (* i 8) : u64))))
      (let
        [wire : (__tl_dyn-array u8)
          (dynamic.encode-dynsym (& symbols) (&mut check))]
        [decoded : (__tl_dyn-array dynamic.DynamicSymbol)
          (dynamic.decode-dynsym (& wire) 0 4 (&mut check))]
        (assert-ok (& check) "dynsym round trip")
        (for [i (iterator.range 0 4)]
          (let
            [a : (& decoded dynamic.DynamicSymbol) (& (array-ref decoded i))]
            [b : (& symbols dynamic.DynamicSymbol) (& (array-ref symbols i))]
            (test.assert-true
              (and
                (= a.name b.name)
                (= a.info b.info)
                (= a.other b.other)
                (= a.section b.section)
                (= a.value b.value)
                (= a.size b.size))
              "symbol row")))
        (let
          [name : (& strings elf.ElfSpan) (& (array-ref strings.names 2))]
          (test.assert-i64-eq
            (le.byte-le-at (& strings.bytes) (+ name.offset name.size))
            0
            "terminated name")
          (test.assert-i64-eq name.size 12 "name size"))
        (let
          [late : (__tl_dyn-array u8)
            (copy-span (& wire) 0 (array-length wire))]
          [order : dynamic.DynamicCheck (fresh)]
          (set! (array-ref late (+ 72 4)) (cast 2 : u8))
          (dynamic.check-dynsym! (& late) 0 4 (&mut order))
          (assert-rejected (& order) "BadSymbol" "dynsym-local-order"))
        (let
          [dirty : (__tl_dyn-array u8)
            (copy-span (& wire) 0 (array-length wire))]
          [zero : dynamic.DynamicCheck (fresh)]
          (set! (array-ref dirty 8) (cast 1 : u8))
          (dynamic.check-dynsym! (& dirty) 0 4 (&mut zero))
          (assert-rejected (& zero) "BadSymbol" "dynsym-zero"))))))

;; GNU ld fills SysV buckets in its symbol-table walk; with GNU hash present
;; that is not dynsym order, so only single-style SysV producers are compared.
(define (assert-sysv-producer [data : (& input (__tl_dyn-array u8))]) : unit
  (sysv-producer data (& (read data))))

(define (sysv-producer
  [data : (& d (__tl_dyn-array u8))]
  [object : (& o (dso.DsoObject input))]) : unit
  (let
    [hash : (& o dynamic.HashTable) (& object.sysv)]
    [names : (__tl_dyn-array elf.ElfSpan) (name-spans object hash.symbol-count)]
    [check : dynamic.DynamicCheck (fresh)]
    [wire : (__tl_dyn-array u8)
      (dynamic.encode-sysv-hash data (& names) hash.buckets (&mut check))]
    (assert-ok (& check) "encode .hash")
    (test.assert-i64-eq (array-length wire) hash.span.size "SysV size")
    (test.assert-true
      (same? data hash.span.offset (& wire))
      "SysV producer bytes"))
  unit)

(define (assert-gnu-producer [data : (& input (__tl_dyn-array u8))]) : unit
  (gnu-producer data (& (read data))))

(define (gnu-producer
  [data : (& d (__tl_dyn-array u8))]
  [object : (& o (dso.DsoObject input))]) : unit
  (let
    [hash : (& o dynamic.HashTable) (& object.gnu)]
    [hashed : i64 (+ hash.symbol-offset hash.chain-count)]
    [names : (__tl_dyn-array elf.ElfSpan) (name-spans object hashed)]
    [check : dynamic.DynamicCheck (fresh)]
    [order : (__tl_dyn-array i64)
      (dynamic.gnu-hash-order
        data
        (& names)
        hash.symbol-offset
        hash.buckets
        (&mut check))]
    [wire : (__tl_dyn-array u8)
      (dynamic.encode-gnu-hash
        data
        (& names)
        (& (gnu-params hash))
        (&mut check))]
    (assert-ok (& check) "encode .gnu.hash")
    (for [i (iterator.range 0 hashed)]
      (test.assert-i64-eq
        (array-ref order i)
        i
        "producer order is bucket order"))
    (test.assert-i64-eq (array-length wire) hash.span.size "GNU size")
    (test.assert-true
      (same? data hash.span.offset (& wire))
      "GNU producer bytes"))
  unit)

(test
  hash-tables-match-producer-bytes
  (assert-sysv-producer (& gcc-sysv))
  (assert-sysv-producer (& clang-sysv))
  (assert-sysv-producer (& empty-both))
  (assert-gnu-producer (& gcc-both))
  (assert-gnu-producer (& clang-both))
  (assert-gnu-producer (& empty-gnu))
  (assert-gnu-producer (& musl))
  (both-style-sysv (& (read (& gcc-both)))))

;; Both-style SysV buckets are in GNU ld walk order: valid, not ours. The
;; row-order chains were cross-checked once against an ld.lld 23
;; --hash-style=both shared object, whose .hash they reproduce byte for byte.
(define (both-style-sysv [object : (& o (dso.DsoObject input))]) : unit
  (let
    [names : (__tl_dyn-array elf.ElfSpan)
      (name-spans object object.sysv.symbol-count)]
    [check : dynamic.DynamicCheck (fresh)]
    [wire : (__tl_dyn-array u8)
      (dynamic.encode-sysv-hash
        (& gcc-both)
        (& names)
        object.sysv.buckets
        (&mut check))]
    (assert-ok (& check) "canonical SysV order validates")
    (test.assert-i64-eq (array-length wire) object.sysv.span.size "SysV size"))
  unit)

(define (reversed-names
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [start : i64]) : (__tl_dyn-array elf.ElfSpan)
  (let
    [count : i64 (array-length names)]
    [out : (__tl_dyn-array elf.ElfSpan) (__tl_make-array elf.ElfSpan count)]
    (for [i (iterator.range 0 count)]
      (set!
        (array-ref out i)
        (array-ref
          names
          (if (< i start)
            i
            (- (- (+ count start) i) 1)))))
    out))

(test gnu-hash-owns-or-verifies-symbol-order (gnu-order (& (read (& musl)))))

(define (gnu-order [object : (& o (dso.DsoObject input))]) : unit
  (let
    [hash : (& o dynamic.HashTable) (& object.gnu)]
    [names : (__tl_dyn-array elf.ElfSpan) (name-spans object hash.symbol-count)]
    [shuffled : (__tl_dyn-array elf.ElfSpan)
      (reversed-names (& names) hash.symbol-offset)]
    [rejected : dynamic.DynamicCheck (fresh)]
    [_wire : (__tl_dyn-array u8)
      (dynamic.encode-gnu-hash
        (& musl)
        (& shuffled)
        (& (gnu-params hash))
        (&mut rejected))]
    (assert-rejected (& rejected) "BadOrder" "GNU-hash-order")
    (let
      [check : dynamic.DynamicCheck (fresh)]
      [order : (__tl_dyn-array i64)
        (dynamic.gnu-hash-order
          (& musl)
          (& shuffled)
          hash.symbol-offset
          hash.buckets
          (&mut check))]
      [sorted : (__tl_dyn-array elf.ElfSpan)
        (__tl_make-array elf.ElfSpan (array-length shuffled))]
      (for [i (iterator.range 0 (array-length shuffled))]
        (set! (array-ref sorted i) (array-ref shuffled (array-ref order i))))
      (let
        [wire : (__tl_dyn-array u8)
          (dynamic.encode-gnu-hash
            (& musl)
            (& sorted)
            (& (gnu-params hash))
            (&mut check))]
        (assert-ok (& check) "reordered rows encode")
        (test.assert-i64-eq (array-length wire) hash.span.size "same size"))))
  unit)

(define (check-table
  [table : (& t (__tl_dyn-array u8))]
  [strings : (& s (__tl_dyn-array u8))]
  [names : (& n (__tl_dyn-array elf.ElfSpan))]
  [gnu : bool]) : dynamic.DynamicCheck
  (let
    [check : dynamic.DynamicCheck (fresh)]
    [hash : dynamic.HashTable
      (dynamic.parse-hash table 0 (array-length table) gnu (&mut check))]
    (when
      check.ok
      (dynamic.validate-hash table (& hash) strings names 0 gnu (&mut check)))
    check))

(test
  malformed-bloom-bucket-and-chain-rejected
  (malformed-tables (& (read (& gcc-both)))))

(define (malformed-tables [object : (& o (dso.DsoObject input))]) : unit
  (let
    [gnu : (& o dynamic.HashTable) (& object.gnu)]
    [sysv : (& o dynamic.HashTable) (& object.sysv)]
    [names : (__tl_dyn-array elf.ElfSpan) (name-spans object gnu.symbol-count)]
    [table : (__tl_dyn-array u8)
      (copy-span (& gcc-both) gnu.span.offset gnu.span.size)]
    [chain-at : i64 (- gnu.chain-offset gnu.span.offset)]
    (assert-ok
      (& (check-table (& table) (& gcc-both) (& names) true))
      "producer GNU table")
    (let
      [bloom : (__tl_dyn-array u8) (copy-span (& table) 0 (array-length table))]
      (le.set-u64! (&mut bloom) 16 0)
      (assert-rejected
        (& (check-table (& bloom) (& gcc-both) (& names) true))
        "BadBloom"
        "GNU-hash-bloom"))
    (let
      [bucket : (__tl_dyn-array u8)
        (copy-span (& table) 0 (array-length table))]
      (le.set-u32! (&mut bucket) 24 (- gnu.symbol-offset 1))
      (assert-rejected
        (& (check-table (& bucket) (& gcc-both) (& names) true))
        "BadBucket"
        "GNU-hash-bucket"))
    (let
      [moved : (__tl_dyn-array u8) (copy-span (& table) 0 (array-length table))]
      (le.set-u32! (&mut moved) 24 (+ gnu.symbol-offset 1))
      (test.assert-false
        (check-table (& moved) (& gcc-both) (& names) true).ok
        "bucket start moved"))
    (let
      [open : (__tl_dyn-array u8) (copy-span (& table) 0 (array-length table))]
      [last : i64 (- (array-length open) 4)]
      (le.set-u32! (&mut open) last (bit-and (le.read-u32 (& open) last) -2))
      (assert-rejected
        (& (check-table (& open) (& gcc-both) (& names) true))
        "BadChain"
        "GNU-hash-chain"))
    (let
      [value : (__tl_dyn-array u8) (copy-span (& table) 0 (array-length table))]
      (le.set-u32!
        (&mut value)
        chain-at
        (bit-xor (le.read-u32 (& value) chain-at) 2))
      (assert-rejected
        (& (check-table (& value) (& gcc-both) (& names) true))
        "BadChain"
        "GNU-hash-value"))
    (let
      [old : (__tl_dyn-array u8)
        (copy-span (& gcc-both) sysv.span.offset sysv.span.size)]
      [first : i64 (le.read-u32 (& old) 8)]
      (assert-ok
        (& (check-table (& old) (& gcc-both) (& names) false))
        "producer SysV table")
      (le.set-u32! (&mut old) (+ 8 (* sysv.buckets 4) (* first 4)) first)
      (assert-rejected
        (& (check-table (& old) (& gcc-both) (& names) false))
        "BadChain"
        "hash-cycle-or-overlap"))
    (let
      [short : (__tl_dyn-array u8) (copy-span (& table) 0 12)]
      (assert-rejected
        (& (check-table (& short) (& gcc-both) (& names) true))
        "BadHeader"
        "DT_GNU_HASH")))
  unit)