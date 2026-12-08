;; Checked AMD64 COFF/bigobj syntax over hand-built bytes. `to-bigobj`
;; re-encodes an ordinary object without changing its meaning; LLVM writes
;; bigobj only past 65,279 sections, so no small producer exists. The clang
;; objects in tests/integration/linker_pe use it to link bigobj inputs.
(import linker_coff_object_reader as cor)
(import linker_coff_object_reader_test_dump as dump)
(import stdlib.byte_le as le)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

;; The same object in bigobj form: a 56-byte header, file pointers moved by
;; 36 bytes, 20-byte symbol and auxiliary records with a sign-extended section
;; number, and the string table unchanged.
(define (to-bigobj [data : (& d (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [nsec (le.read-u16 data 2)]
    [symtab (le.read-u32 data 8)]
    [nsym (le.read-u32 data 12)]
    [strings (+ symtab (* nsym 18))]
    [tail (- (array-length data) strings)]
    [moved (+ symtab 36)]
    [out (__tl_make-array u8 (+ moved (* nsym 20) tail))]
    (le.set-u16! (&mut out) 2 0xffff)
    (le.set-u16! (&mut out) 4 2)
    (le.set-u16! (&mut out) 6 0x8664)
    (le.set-u32! (&mut out) 8 (le.read-u32 data 4))
    (for [i (iterator.range 0 16)]
      (set! (array-ref out (+ 12 i)) (cast (cor.bigobj-uuid-byte i) : u8)))
    (le.set-u32! (&mut out) 44 nsec)
    (le.set-u32! (&mut out) 48 moved)
    (le.set-u32! (&mut out) 52 nsym)
    (for [i (iterator.range 20 symtab)]
      (set! (array-ref out (+ i 36)) (array-ref data i)))
    (for [s (iterator.range 0 nsec)]
      (let
        [h (+ 56 (* s 40))]
        (for [field (array (cast 20 : i64) 24 28)]
          (let
            [value (le.read-u32 (& out) (+ h field))]
            (when (> value 0) (le.set-u32! (&mut out) (+ h field) (+ value 36)))))))
    (let
      [i : i64 0]
      (while (< i nsym)
        (let
          [from (+ symtab (* i 18))]
          [to (+ moved (* i 20))]
          [aux (le.byte-le-at data (+ from 17))]
          (for [b (iterator.range 0 12)]
            (set! (array-ref out (+ to b)) (array-ref data (+ from b))))
          (le.set-u32!
            (&mut out)
            (+ to 12)
            (bit-and
              (cor.ordinary-section-number (le.read-u16 data (+ from 12)))
              0xffffffff))
          (le.set-u16! (&mut out) (+ to 16) (le.read-u16 data (+ from 14)))
          (set! (array-ref out (+ to 18)) (array-ref data (+ from 16)))
          (set! (array-ref out (+ to 19)) (array-ref data (+ from 17)))
          (for [k (iterator.range 1 (+ aux 1))]
            (for [b (iterator.range 0 18)]
              (set!
                (array-ref out (+ to (* k 20) b))
                (array-ref data (+ from (* k 18) b)))))
          (+= i (+ aux 1)))))
    (for [i (iterator.range 0 tail)]
      (set!
        (array-ref out (+ moved (* nsym 20) i))
        (array-ref data (+ strings i))))
    out))

(define (name!
  [data : (&mut d (__tl_dyn-array u8))]
  [at : i64]
  [name : (& str)]) : unit
  (for [i (iterator.range 0 (string.string-length name))]
    (set! (array-ref data (+ at i)) (cast (string.string-ref name i) : u8))))

;; Two sections (one with a `/4` long name), a section definition, an
;; absolute `@feat.00`, a long external name and an undefined external.
(define (sample) : (__tl_dyn-array u8)
  (let
    [data (__tl_make-array u8 258)]
    (le.set-u16! (&mut data) 0 0x8664)
    (le.set-u16! (&mut data) 2 2)
    (le.set-u32! (&mut data) 8 122)
    (le.set-u32! (&mut data) 12 5)
    (name! (&mut data) 20 ".text$mn")
    (le.set-u32! (&mut data) 36 8)
    (le.set-u32! (&mut data) 40 100)
    (le.set-u32! (&mut data) 44 108)
    (le.set-u16! (&mut data) 52 1)
    (le.set-u32! (&mut data) 56 0x60500020)
    (name! (&mut data) 60 "/4")
    (le.set-u32! (&mut data) 76 4)
    (le.set-u32! (&mut data) 80 118)
    (le.set-u32! (&mut data) 96 0x40300040)
    (le.set-u32! (&mut data) 108 4)
    (le.set-u32! (&mut data) 112 4)
    (le.set-u16! (&mut data) 116 4)
    (name! (&mut data) 122 ".text$mn")
    (le.set-u16! (&mut data) 134 1)
    (set! (array-ref data 138) 3)
    (set! (array-ref data 139) 1)
    (le.set-u32! (&mut data) 140 8)
    (le.set-u16! (&mut data) 144 1)
    (name! (&mut data) 158 "@feat.00")
    (le.set-u32! (&mut data) 166 0x11)
    (le.set-u16! (&mut data) 170 0xffff)
    (set! (array-ref data 174) 3)
    (le.set-u32! (&mut data) 180 25)
    (le.set-u16! (&mut data) 188 1)
    (le.set-u16! (&mut data) 190 0x20)
    (set! (array-ref data 192) 2)
    (name! (&mut data) 194 "ext")
    (set! (array-ref data 210) 2)
    (le.set-u32! (&mut data) 212 46)
    (name! (&mut data) 216 "averylongsectionname")
    (name! (&mut data) 237 "a_rather_long_symbol")
    data))

(define (sample-records) : String
  "ok\nS\t.text$mn\t1615855648\t8\t1\t0\nR\t4\t4\t4\nS\taverylongsectionname\t1076887616\t4\t0\t0\nY\t.text$mn\t0\t0\t1\t0\t3\t1\nA\tsection\t8\t1\t0\t0\t0\t0\nY\t@feat.00\t2\t17\t-1\t0\t3\t0\nY\ta_rather_long_symbol\t3\t0\t1\t32\t2\t0\nY\text\t4\t0\t0\t0\t2\t0\nM\t0\t0\nM\t1\t-1\nM\t2\t1\nM\t3\t2\nM\t4\t3\nF\t17\t1\n")

(define (copy [data : (& d (__tl_dyn-array u8))] [size : i64]) : (__tl_dyn-array
    u8)
  (let
    [out (__tl_make-array u8 size)]
    (for [i
      (iterator.range
        0
        (if (< size (array-length data))
          size
          (array-length data)))]
      (set! (array-ref out i) (array-ref data i)))
    out))

(define (read [data : (& d (__tl_dyn-array u8))]) : cor.CoffInput
  (cor.read data (& (cor.default-limits))))

(define (outcome-with
  [data : (& d (__tl_dyn-array u8))]
  [limits : (& cor.CoffObjectLimits)]) : String
  (dump.outcome (& (cor.read data limits))))

(define (outcome [data : (& d (__tl_dyn-array u8))]) : String
  (outcome-with data (& (cor.default-limits))))

(define (expect
  [data : (& d (__tl_dyn-array u8))]
  [want : String]
  [what : String]) : unit
  (test.assert-string-eq (outcome data) want what))

(define (valid-tests) : unit
  (let
    [ordinary (sample)]
    [big (to-bigobj (& ordinary))]
    (expect (& ordinary) (sample-records) "ordinary records")
    (expect (& big) (sample-records) "bigobj records")
    (match (read (& big))
      [(Object o)
        (test.assert-true
          (match o.format
            [(BigObj) true]
            [(Ordinary) false])
          "bigobj format")
        (test.assert-i64-eq o.headers 56 "bigobj header size")
        (test.assert-i64-eq o.symbol-width 20 "bigobj symbol width")
        (test.assert-i64-eq
          (array-ref o.sections.slots 0).offset
          136
          "moved raw data")
        (test.assert-i64-eq
          (array-ref o.relocations.slots 0).at
          144
          "relocation provenance")
        (test.assert-i64-eq
          (cor.slot-symbol (& o) 1).slot
          0
          "an auxiliary slot names its primary")]
      [_ (test.assert-true false "bigobj rejected")])
    ;; Only a type-0 static symbol's first record is a section definition;
    ;; a static function's record stays opaque.
    (let
      [data (sample)]
      (le.set-u16! (&mut data) 136 0x20)
      (match (read (& data))
        [(Object o)
          (test.assert-i64-eq
            (cor.section-definition (& o) 0).selection
            -1
            "function auxiliary record")]
        [_ (test.assert-true false "static function rejected")]))
    ;; Associative selection takes its section from both halves in bigobj.
    (let
      [data (to-bigobj (& ordinary))]
      [aux : i64 178]
      (set! (array-ref data (+ aux 14)) 5)
      (le.set-u16! (&mut data) (+ aux 12) 2)
      (match (read (& data))
        [(Object o)
          (test.assert-i64-eq
            (cor.section-definition (& o) 0).number
            2
            "associated section")]
        [_ (test.assert-true false "associative definition rejected")])
      (le.set-u16! (&mut data) (+ aux 16) 1)
      (expect
        (& data)
        "section-index@190#1"
        "high half is part of the section number"))))

(define (classification-tests) : unit
  (let
    [big (to-bigobj (& (sample)))]
    (for [size (iterator.range 0 56)]
      (test.assert-true
        (not
          (string.is-string-prefix-at
            (& (outcome (& (copy (& big) size))))
            "ok"
            0))
        "short bigobj prefix rejected"))
    (for [i (iterator.range 12 28)]
      (let
        [data (copy (& big) (array-length big))]
        (set! (array-ref data i) (bit-xor (array-ref data i) (cast 1 : u8)))
        (expect (& data) (format.format "bad-bigobj-uuid@{}#0" i) "UUID byte")))
    (for [at (array (cast 28 : i64) 32 36 40)]
      (let
        [data (copy (& big) (array-length big))]
        (le.set-u32! (&mut data) at 1)
        (expect
          (& data)
          (format.format "reserved-field@{}#0" at)
          "reserved word")))
    (let
      [data (copy (& big) (array-length big))]
      (le.set-u16! (&mut data) 4 1)
      (expect (& data) "unsupported-version@4#0" "anonymous object version")
      (le.set-u16! (&mut data) 4 0)
      (expect (& data) "short-import" "short import signature")
      (le.set-u16! (&mut data) 4 3)
      (expect (& data) (sample-records) "later bigobj version")
      (le.set-u16! (&mut data) 6 0x14c)
      (expect (& data) "unsupported-machine@6#0" "bigobj machine")
      (le.set-u16! (&mut data) 2 0)
      (expect (& data) "unsupported-machine@0#0" "Sig2"))
    (let
      [data (sample)]
      (le.set-u16! (&mut data) 16 240)
      (expect (& data) "reserved-field@16#0" "optional header")
      (le.set-u16! (&mut data) 0 0x14c)
      (expect (& data) "unsupported-machine@0#0" "i386 object")
      (expect (& (copy (& data) 19)) "truncated@19#0" "short header"))))

(define (table-tests) : unit
  (let
    [base (sample)]
    (for [size (iterator.range 20 (array-length base))]
      (test.assert-true
        (not
          (string.is-string-prefix-at
            (& (outcome (& (copy (& base) size))))
            "ok"
            0))
        "truncated object rejected"))
    (let
      [data (copy (& base) 258)]
      (le.set-u16! (&mut data) 2 3)
      (expect (& data) "table-extent@122#0" "section table overlaps symbols")
      (le.set-u16! (&mut data) 2 0xffff)
      (expect (& data) "table-extent@20#0" "section table past the end"))
    (let
      [data (copy (& base) 258)]
      (le.set-u32! (&mut data) 12 0xffffffff)
      (expect (& data) "symbol-limit@12#0" "symbol count limit")
      (le.set-u32! (&mut data) 12 100)
      (expect (& data) "table-extent@122#0" "symbol table past the end")
      (le.set-u32! (&mut data) 12 5)
      (le.set-u32! (&mut data) 8 0)
      (expect (& data) "table-extent@20#0" "symbols without a table")
      (le.set-u32! (&mut data) 8 50)
      (expect (& data) "table-extent@50#0" "symbol table over section headers"))
    (let
      [data (copy (& base) 258)]
      (le.set-u32! (&mut data) 212 3)
      (expect (& data) "table-extent@212#0" "short string table")
      (le.set-u32! (&mut data) 212 47)
      (expect (& data) "table-extent@212#0" "string table past the end"))
    (let
      [data (copy (& base) 258)]
      (le.set-u32! (&mut data) 40 0xffffffff)
      (expect (& data) "section-extent@40#1" "raw data past the end")
      (le.set-u32! (&mut data) 40 60)
      (expect
        (& data)
        "section-extent@40#1"
        "raw data inside the section table")
      (le.set-u32! (&mut data) 40 100)
      (le.set-u32! (&mut data) 44 254)
      (expect (& data) "relocation-extent@44#1" "relocations past the end")
      (le.set-u32! (&mut data) 44 108)
      (le.set-u16! (&mut data) 54 1)
      (le.set-u32! (&mut data) 48 0xfffffff0)
      (expect (& data) "line-number-extent@48#1" "line numbers past the end"))))

;; 0x8001 empty sections and one external in section `number`.
(define (many-sections [number : i64]) : (__tl_dyn-array u8)
  (let
    [nsec : i64 0x8001]
    [symtab (+ 20 (* nsec 40))]
    [data (__tl_make-array u8 (+ symtab 22))]
    (le.set-u16! (&mut data) 0 0x8664)
    (le.set-u16! (&mut data) 2 nsec)
    (le.set-u32! (&mut data) 8 symtab)
    (le.set-u32! (&mut data) 12 1)
    (for [s (iterator.range 0 nsec)]
      (name! (&mut data) (+ 20 (* s 40)) ".text$mn")
      (le.set-u32! (&mut data) (+ 56 (* s 40)) 0x60500020))
    (name! (&mut data) symtab "f")
    (le.set-u16! (&mut data) (+ symtab 12) number)
    (set! (array-ref data (+ symtab 16)) 2)
    (le.set-u32! (&mut data) (+ symtab 18) 4)
    data))

(define (symbol-section [data : (& d (__tl_dyn-array u8))]) : i64
  (match (read data)
    [(Object o) (array-ref o.symbols.slots 0).section]
    [_ -100]))

;; SectionNumber 0x8000 and above is an unsigned section index in an
;; ordinary object, and the bigobj re-encode keeps it.
(define (large-section-tests) : unit
  (for [number (array (cast 0x8000 : i64) 0x8001)]
    (let
      [data (many-sections number)]
      (test.assert-i64-eq (symbol-section (& data)) number "ordinary section")
      (test.assert-i64-eq
        (symbol-section (& (to-bigobj (& data))))
        number
        "bigobj section")))
  (expect
    (& (many-sections 0x8002))
    (format.format "section-index@{}#0" (+ 20 (* 0x8001 40) 12))
    "section number past a large table"))

(define (index-tests) : unit
  (let
    [base (sample)]
    (let
      [data (copy (& base) 258)]
      (le.set-u32! (&mut data) 112 5)
      (expect (& data) "symbol-index@112#1" "relocation names no slot")
      (le.set-u32! (&mut data) 112 1)
      (match (read (& data))
        [(Object o)
          (test.assert-i64-eq
            (cor.primary-at (& o) 1)
            -1
            "auxiliary slot is no primary")]
        [_ (test.assert-true false "auxiliary relocation target is syntax")]))
    (let
      [data (copy (& base) 258)]
      (le.set-u16! (&mut data) 188 3)
      (expect (& data) "section-index@188#0" "section number past the table")
      (le.set-u16! (&mut data) 188 0xfffd)
      (expect (& data) "section-index@188#0" "reserved section number 0xFFFD")
      (le.set-u16! (&mut data) 188 0xff00)
      (expect (& data) "section-index@188#0" "reserved section number 0xFF00"))
    (let
      [data (copy (& base) 258)]
      (set! (array-ref data 211) 1)
      (expect
        (& data)
        "auxiliary-chain@211#0"
        "auxiliary record past the table"))
    (let
      [data (copy (& base) 258)]
      (set! (array-ref data 154) 5)
      (le.set-u16! (&mut data) 152 3)
      (expect
        (& data)
        "section-index@152#1"
        "associated section past the table"))
    unit)
  (let
    [data (copy (& (sample)) 258)]
    ;; A weak external's tag must name a slot.
    (set! (array-ref data 210) 105)
    (set! (array-ref data 211) 1)
    (le.set-u32! (&mut data) 12 6)
    (let
      [grown (__tl_make-array u8 276)]
      (for [i (iterator.range 0 212)]
        (set! (array-ref grown i) (array-ref data i)))
      (for [i (iterator.range 212 258)]
        (set! (array-ref grown (+ i 18)) (array-ref data i)))
      (le.set-u32! (&mut grown) 212 2)
      (match (read (& grown))
        [(Object o)
          (test.assert-true
            (match (array-ref o.auxiliary.slots 1).aux
              [(WeakExternal tag _) (= tag 2)]
              [_ false])
            "weak external tag")]
        [_ (test.assert-true false "weak external rejected")])
      (le.set-u32! (&mut grown) 212 6)
      (expect (& grown) "symbol-index@212#0" "weak external tag past the table"))))

(define (name-tests) : unit
  (let
    [base (sample)]
    (let
      [data (copy (& base) 258)]
      (name! (&mut data) 60 "/x")
      (expect (& data) "invalid-name@60#2" "non-decimal long name")
      (name! (&mut data) 60 "/3")
      (expect (& data) "invalid-name@60#2" "long name inside the size word")
      (name! (&mut data) 60 "/46")
      (expect (& data) "invalid-name@60#2" "long name past the table")
      (name! (&mut data) 60 "//AAAAAE")
      (expect (& data) (sample-records) "base64 long name")
      (name! (&mut data) 60 "//AAAA!E")
      (expect (& data) "invalid-name@60#2" "bad base64 long name"))
    (let
      [data (copy (& base) 258)]
      (set! (array-ref data 257) 65)
      (expect (& data) "unterminated-name@176#0" "unterminated string")
      (le.set-u32! (&mut data) 180 2)
      (expect (& data) "invalid-name@176#0" "symbol name inside the size word"))))

(define (overflow-tests) : unit
  ;; A section whose first row's VirtualAddress holds the real count.
  (let
    [count : i64 65536]
    [rows (* (+ count 1) 10)]
    [data (__tl_make-array u8 (+ 100 rows 18 4))]
    [symtab (+ 100 rows)]
    (le.set-u16! (&mut data) 0 0x8664)
    (le.set-u16! (&mut data) 2 1)
    (le.set-u32! (&mut data) 8 symtab)
    (le.set-u32! (&mut data) 12 1)
    (name! (&mut data) 20 ".rdata")
    (le.set-u32! (&mut data) 44 100)
    (le.set-u16! (&mut data) 52 0xffff)
    (le.set-u32! (&mut data) 56 0x41000040)
    (le.set-u32! (&mut data) 100 (+ count 1))
    (for [r (iterator.range 1 (+ count 1))]
      (le.set-u32! (&mut data) (+ 100 (* r 10)) r)
      (le.set-u16! (&mut data) (+ 100 (* r 10) 8) 1))
    (name! (&mut data) symtab "x")
    (set! (array-ref data (+ symtab 16)) 2)
    (le.set-u32! (&mut data) (+ symtab 18) 4)
    (match (read (& data))
      [(Object o)
        (test.assert-i64-eq
          (array-ref o.sections.slots 0).relocation-count
          count
          "real count")
        (test.assert-i64-eq
          (array-ref o.sections.slots 0).relocations
          110
          "first real row")
        (test.assert-i64-eq
          (array-ref o.relocations.slots (- count 1)).offset
          count
          "last row")]
      [_ (test.assert-true false "relocation overflow rejected")])
    (let
      [limits (cor.default-limits)]
      (set! limits.max-relocations (- count 1))
      (test.assert-string-eq
        (outcome-with (& data) (& limits))
        "relocation-limit@52#1"
        "relocation limit"))
    (le.set-u32! (&mut data) 104 1)
    (expect (& data) "relocation-overflow@100#1" "marker names a symbol")
    (le.set-u32! (&mut data) 104 0)
    (le.set-u32! (&mut data) 100 0xffff)
    (expect (& data) "relocation-overflow@100#1" "short overflow table")
    (le.set-u32! (&mut data) 100 (+ count 1))
    (le.set-u16! (&mut data) 52 3)
    (expect (& data) "relocation-overflow@100#1" "marker without 0xffff")))

(define (limit-tests) : unit
  (let
    [data (sample)]
    [limits (cor.default-limits)]
    (set! limits.max-input-bytes 257)
    (test.assert-string-eq
      (outcome-with (& data) (& limits))
      "input-limit@0#0"
      "input")
    (set! limits (cor.default-limits))
    (set! limits.max-sections 1)
    (test.assert-string-eq
      (outcome-with (& data) (& limits))
      "section-limit@2#0"
      "sections")
    (set! limits (cor.default-limits))
    (set! limits.max-symbols 4)
    (test.assert-string-eq
      (outcome-with (& data) (& limits))
      "symbol-limit@12#0"
      "symbols")
    (set! limits (cor.default-limits))
    (set! limits.max-relocations 0)
    (test.assert-string-eq
      (outcome-with (& data) (& limits))
      "relocation-limit@52#1"
      "relocations")
    (set! limits (cor.default-limits))
    (set! limits.max-name-bytes 19)
    (test.assert-string-eq
      (outcome-with (& data) (& limits))
      "name-limit@60#2"
      "names")
    (set! limits.max-name-bytes 70000)
    (test.assert-string-eq
      (outcome-with (& data) (& limits))
      "invalid-limits@0#0"
      "limits")))

;; Exactly what clang 23 writes for `.data` holding 65,536 `.long ext@IMGREL`:
;; the header count is 0xffff, IMAGE_SCN_LNK_NRELOC_OVFL is set, and the first
;; row's VirtualAddress holds the real count plus the marker row. The
;; coff-object-dump-oracle gate compares the installed clang's object with
;; llvm-readobj; this layout keeps the normal test free of LLVM.
(define (clang-overflow) : (__tl_dyn-array u8)
  (let
    [count : i64 65536]
    [raw : i64 140]
    [rows : i64 (+ raw (* count 4))]
    [symtab : i64 (+ rows (* (+ count 1) 10))]
    [data (__tl_make-array u8 (+ symtab (* 7 18) 4))]
    (le.set-u16! (&mut data) 0 0x8664)
    (le.set-u16! (&mut data) 2 3)
    (le.set-u32! (&mut data) 8 symtab)
    (le.set-u32! (&mut data) 12 7)
    (name! (&mut data) 20 ".text")
    (le.set-u32! (&mut data) 40 raw)
    (le.set-u32! (&mut data) 56 0x60300020)
    (name! (&mut data) 60 ".data")
    (le.set-u32! (&mut data) 76 (* count 4))
    (le.set-u32! (&mut data) 80 raw)
    (le.set-u32! (&mut data) 84 rows)
    (le.set-u16! (&mut data) 92 0xffff)
    (le.set-u32! (&mut data) 96 0xc1300040)
    (name! (&mut data) 100 ".bss")
    (le.set-u32! (&mut data) 136 0xc0300080)
    (le.set-u32! (&mut data) rows (+ count 1))
    (for [r (iterator.range 0 count)]
      (let
        [at (+ rows (* (+ r 1) 10))]
        (le.set-u32! (&mut data) at (* r 4))
        (le.set-u32! (&mut data) (+ at 4) 6)
        (le.set-u16! (&mut data) (+ at 8) 3)))
    (for [k (iterator.range 0 3)]
      (let
        [at (+ symtab (* k 36))]
        (name!
          (&mut data)
          at
          (cond [(= k 0) ".text"] [(= k 1) ".data"] [else ".bss"]))
        (le.set-u16! (&mut data) (+ at 12) (+ k 1))
        (set! (array-ref data (+ at 16)) 3)
        (set! (array-ref data (+ at 17)) 1)
        (le.set-u16! (&mut data) (+ at 18 12) (+ k 1))))
    (le.set-u32! (&mut data) (+ symtab 54) (* count 4))
    (le.set-u16! (&mut data) (+ symtab 58) 0xffff)
    (name! (&mut data) (+ symtab 108) "ext")
    (set! (array-ref data (+ symtab 124)) 2)
    (le.set-u32! (&mut data) (+ symtab 126) 4)
    data))

(define (clang-overflow-tests) : unit
  (let
    [data (clang-overflow)]
    (test.assert-i64-eq (array-length data) 917784 "clang object size")
    (match (read (& data))
      [(Object o)
        (let
          [s : (& o cor.CoffSection) (& (array-ref o.sections.slots 1))]
          (test.assert-i64-eq s.relocation-count 65536 "real count")
          (test.assert-i64-eq s.first-relocation 0 "first row ordinal")
          (test.assert-i64-eq s.relocations (+ 262284 10) "first real row")
          (test.assert-i64-eq
            (cor.section-definition (& o) 1).relocations
            0xffff
            "aux keeps the marker")
          (let
            [last : (& o cor.CoffRelocation)
              (& (array-ref o.relocations.slots 65535))]
            (test.assert-i64-eq last.offset 262140 "last row offset")
            (test.assert-i64-eq last.kind 3 "IMAGE_REL_AMD64_ADDR32NB")
            (test.assert-string-eq
              (string.copy
                (&
                  (array-ref o.symbols.slots (cor.primary-at (& o) last.symbol)).name))
              "ext"
              "undefined target")))]
      [_ (test.assert-true false "clang relocation overflow rejected")])))

;; Associative parents must name another section and end; selections above 7
;; are reserved; a weak external's tag must name a primary symbol.
(define (association-tests) : unit
  (let
    [data (sample)]
    (set! (array-ref data 154) 5)
    (le.set-u16! (&mut data) 152 1)
    (expect (& data) "auxiliary-chain@152#1" "section associated with itself")
    (le.set-u16! (&mut data) 152 2)
    (match (read (& data))
      [(Object o)
        (test.assert-i64-eq
          (cor.section-definition (& o) 0).number
          2
          "acyclic parent")]
      [_ (test.assert-true false "associative parent rejected")])
    ;; Slot 3 becomes section 2's definition, associated back with section 1.
    (le.set-u16! (&mut data) 188 2)
    (le.set-u16! (&mut data) 190 0)
    (set! (array-ref data 192) 3)
    (set! (array-ref data 193) 1)
    (le.set-u16! (&mut data) 206 1)
    (set! (array-ref data 208) 5)
    (expect (& data) "auxiliary-chain@152#1" "association cycle")
    (set! (array-ref data 208) 2)
    (match (read (& data))
      [(Object _) unit]
      [_ (test.assert-true false "COMDAT parent rejected")])
    (set! (array-ref data 154) 8)
    (expect (& data) "reserved-field@154#1" "reserved selection"))
  (let
    [data (sample)]
    ;; Slot 3 becomes a weak external whose tag names slot 1, an auxiliary.
    (le.set-u16! (&mut data) 188 0)
    (le.set-u16! (&mut data) 190 0)
    (set! (array-ref data 192) 105)
    (set! (array-ref data 193) 1)
    (le.set-u32! (&mut data) 194 1)
    (expect (& data) "symbol-index@194#0" "weak tag names an auxiliary slot")
    (le.set-u32! (&mut data) 194 2)
    (match (read (& data))
      [(Object _) unit]
      [_ (test.assert-true false "weak external rejected")])))

(define (self-test) : unit
  (valid-tests)
  (classification-tests)
  (table-tests)
  (index-tests)
  (name-tests)
  (overflow-tests)
  (limit-tests)
  (clang-overflow-tests)
  (association-tests))

(test coff-object-records-and-bigobj-round-trip (valid-tests))

(test coff-object-classification (classification-tests))

(test
  coff-object-table-extents
  (table-tests)
  (index-tests)
  (large-section-tests)
  (name-tests))

(test coff-object-relocation-overflow-and-limits (overflow-tests) (limit-tests))

(test coff-object-clang-relocation-overflow (clang-overflow-tests))

(test coff-object-association-and-weak-tags (association-tests))