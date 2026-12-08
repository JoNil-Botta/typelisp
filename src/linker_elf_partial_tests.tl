;; Partial links of GNU as fixtures, read back through the checked reader.
(import linker_elf_partial as partial)
(import linker_elf_object_reader as elf)
(import linker_elf_static_input as input)
(import compiler_object_layout as obj)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.test)

(include-bin fixture-a "../tests/fixtures/elf-partial/a.in")

(include-bin fixture-b "../tests/fixtures/elf-partial/b.in")

(include-bin fixture-dup-group "../tests/fixtures/elf-partial/dup-group.in")

(include-bin fixture-dup-plain "../tests/fixtures/elf-partial/dup-plain.in")

(include-bin fixture-dup-other "../tests/fixtures/elf-partial/dup-other.in")

(include-bin fixture-groups "../tests/fixtures/elf-object/gnu-as-groups.in")

(include-bin fixture-gcc "../tests/fixtures/elf-object/gcc-O2-g-common.in")

(define (copy [data : (& d (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 (array-length (deref data)))]
    (obj.compiler-object-layout-copy-bytes!
      (&mut out)
      0
      data
      0
      (array-length (deref data)))
    out))

(define (link-two
  [a : (& a (__tl_dyn-array u8))]
  [b : (& b (__tl_dyn-array u8))]) : partial.ResultBytes
  (let
    [p : partial.Partial (partial.new)]
    (match (partial.add! (&mut p) a "a.o")
      [(Err why) (return (partial.ResultBytes.Err why))]
      [(Ok) unit])
    (match (partial.add! (&mut p) b "b.o")
      [(Err why) (return (partial.ResultBytes.Err why))]
      [(Ok) unit])
    (partial.finish (& p))))

(define (link-one [a : (& a (__tl_dyn-array u8))]) : partial.ResultBytes
  (let
    [p : partial.Partial (partial.new)]
    (match (partial.add! (&mut p) a "a.o")
      [(Err why) (return (partial.ResultBytes.Err why))]
      [(Ok) unit])
    (partial.finish (& p))))

(define (int [value : i64]) : String
  (string.int->string value))

;; One line per section, symbol, relocation and group, in table order.
(define (dump [data : (& d (__tl_dyn-array u8))]) : String
  (match (elf.read-object data (& (input.compiler-request 0)))
    [(ReadFailed error) (cat.str-cat "unreadable at " (int error.offset))]
    [(ReadObject o)
      (let
        [out : String ""]
        (for [i (iterator.range 1 (array-length o.sections))]
          (let
            [s : (& o elf.ElfSection) (& (array-ref o.sections i))]
            (set!
              out
              (cat.str-cat
                out
                "S"
                (int i)
                " "
                (input.span-name o.bytes (& s.name))
                " t"
                (int s.section-type)
                " f"
                (int (cast s.flags : i64))
                " z"
                (int (cast s.size : i64))
                " l"
                (int s.link)
                " i"
                (int s.info)
                " a"
                (int (cast s.alignment : i64))
                "\n"))))
        (for [i (iterator.range 1 (array-length o.symbols))]
          (let
            [s : (& o elf.ElfSymbol) (& (array-ref o.symbols i))]
            (set!
              out
              (cat.str-cat
                out
                "Y"
                (int i)
                " "
                (input.span-name o.bytes (& s.name))
                " i"
                (int (le.byte-le-at o.bytes (+ s.id.offset 4)))
                " o"
                (int s.other)
                " x"
                (int s.raw-section)
                " v"
                (int (cast s.value : i64))
                " z"
                (int (cast s.size : i64))
                "\n"))))
        (for [i (iterator.range 0 (array-length o.relocations))]
          (let
            [r : (& o elf.ElfRelocation) (& (array-ref o.relocations i))]
            (set!
              out
              (cat.str-cat
                out
                "R"
                (int r.target.index)
                " @"
                (int (cast r.offset : i64))
                " s"
                (int r.symbol.index)
                " t"
                (int r.number)
                " +"
                (int r.addend)
                "\n"))))
        (for [i (iterator.range 0 (array-length o.groups))]
          (let
            [g : (& o elf.ElfGroup) (& (array-ref o.groups i))]
            (set!
              out
              (cat.str-cat
                out
                "G"
                (int g.section.index)
                " f"
                (int g.flags)
                " sig"
                (int g.signature.index)
                " ="))
            (for [j (iterator.range 0 g.member-count)]
              (set!
                out
                (cat.str-cat
                  out
                  " "
                  (int (array-ref o.members (+ g.member-start j)).index))))
            (set! out (cat.str-cat out "\n"))))
        out)]))

(define (linked [result : partial.ResultBytes]) : (__tl_dyn-array u8)
  (match result
    [(Ok bytes) bytes]
    [(Err why)
      (test.assert-owned-string-eq why "" "partial link failed")
      (__tl_make-array u8 0)]))

(define (rejected [result : partial.ResultBytes]) : String
  (match result
    [(Ok _) "accepted"]
    [(Err why) why]))

;; Expected output, checked by hand against `readelf -Wsrg`:
;; - .text merges A's 19 bytes with B's 21 at 24 (B aligns to 8), and .data
;;   A's 16 bytes with B's 32 at 16;
;; - both inputs' `local` survive in file order, B's rebased by 24;
;; - B's `.text + 0x14` moves to the merged .text symbol with addend 44;
;; - both `inline_fn` groups survive with their own member and the merged
;;   weak signature; `common_buf` keeps the larger size and alignment.
(define (expected-merge) : String
  (cat.str-cat
    "S1 .group t17 f0 z8 l13 i13 a4\n"
    "S2 .text t1 f6 z45 l0 i0 a16\n"
    "S3 .data t1 f3 z48 l0 i0 a16\n"
    "S4 .bss t8 f3 z0 l0 i0 a1\n"
    "S5 .text.inline t1 f518 z6 l0 i0 a1\n"
    "S6 .rodata.order t1 f130 z8 l2 i0 a1\n"
    "S7 .note.GNU-stack t1 f0 z0 l0 i0 a1\n"
    "S8 .group t17 f0 z8 l13 i13 a4\n"
    "S9 .text.inline t1 f518 z6 l0 i0 a1\n"
    "S10 .rela.text t4 f64 z72 l13 i2 a8\n"
    "S11 .rela.data t4 f64 z96 l13 i3 a8\n"
    "S12 .rela.rodata.order t4 f64 z24 l13 i6 a8\n"
    "S13 .symtab t2 f0 z408 l14 i11 a8\n"
    "S14 .strtab t3 f0 z220 l0 i0 a1\n"
    "Y1  i3 o0 x2 v0 z0\n"
    "Y2  i3 o0 x3 v0 z0\n"
    "Y3  i3 o0 x4 v0 z0\n"
    "Y4  i3 o0 x5 v0 z0\n"
    "Y5  i3 o0 x6 v0 z0\n"
    "Y6  i3 o0 x9 v0 z0\n"
    "Y7 a.s i4 o0 x65521 v0 z0\n"
    "Y8 local i0 o0 x2 v18 z0\n"
    "Y9 b.s i4 o0 x65521 v0 z0\n"
    "Y10 local i0 o0 x2 v44 z0\n"
    "Y11 entry_a i18 o0 x2 v0 z0\n"
    "Y12 shared_fn i18 o0 x2 v32 z0\n"
    "Y13 inline_fn i34 o0 x5 v0 z0\n"
    "Y14 table_a i16 o0 x3 v0 z0\n"
    "Y15 common_buf i17 o0 x65522 v16 z32\n"
    "Y16 table_b i16 o0 x3 v32 z0\n"
    "R2 @1 s12 t4 +-4\n"
    "R2 @13 s13 t4 +-4\n"
    "R2 @40 s13 t4 +-4\n"
    "R3 @0 s11 t1 +0\n"
    "R3 @8 s1 t1 +4\n"
    "R3 @32 s1 t1 +44\n"
    "R3 @40 s14 t1 +0\n"
    "R6 @0 s1 t1 +18\n"
    "G1 f1 sig13 = 5\n"
    "G8 f1 sig13 = 9\n"))

(define (merge-tests) : unit
  (let
    [out : (__tl_dyn-array u8) (linked (link-two (& fixture-a) (& fixture-b)))]
    (test.assert-owned-string-eq
      (dump (& out))
      (expected-merge)
      "merged layout")
    (test.assert-i64-eq (le.read-u16 (& out) 16) 1 "partial output is ET_REL")))

;; Identical bytes on a repeat, and a second partial link over partial
;; outputs keeps both groups and one signature.
(define (repeat-tests) : unit
  (let
    [first : (__tl_dyn-array u8)
      (linked (link-two (& fixture-a) (& fixture-b)))]
    [again : (__tl_dyn-array u8)
      (linked (link-two (& fixture-a) (& fixture-b)))]
    [left : (__tl_dyn-array u8) (linked (link-one (& fixture-a)))]
    [right : (__tl_dyn-array u8) (linked (link-one (& fixture-b)))]
    [nested : (__tl_dyn-array u8) (linked (link-two (& left) (& right)))]
    (test.assert-owned-string-eq (dump (& again)) (dump (& first)) "repeat")
    (test.assert-i64-eq (array-length again) (array-length first) "repeat size")
    (for [i (iterator.range 0 (array-length first))]
      (unless
        (= (array-ref first i) (array-ref again i))
        (test.assert-i64-eq i -1 "repeat bytes differ")))
    (test.assert-owned-string-eq
      (dump (& nested))
      (expected-merge)
      "partial link of partial outputs")))

;; A compiler-produced object with DWARF, notes and many relocations survives
;; a single-input partial link with every relocation kept.
(define (producer-tests) : unit
  (match (elf.read-object (& fixture-gcc) (& (input.compiler-request 0)))
    [(ReadFailed _) (test.assert-true false "fixture readable")]
    [(ReadObject source)
      (let
        [out : (__tl_dyn-array u8) (linked (link-one (& fixture-gcc)))]
        (match (elf.read-object (& out) (& (input.compiler-request 1)))
          [(ReadFailed error)
            (test.assert-i64-eq error.offset -1 "partial output readable")]
          [(ReadObject o)
            (test.assert-i64-eq
              (array-length o.relocations)
              (array-length source.relocations)
              "every relocation kept")
            (test.assert-i64-eq
              (array-length o.groups)
              (array-length source.groups)
              "every group kept")]))]))

(define (reject-tests) : unit
  (let
    [unknown : (__tl_dyn-array u8) (copy (& fixture-a))]
    [outside : (__tl_dyn-array u8) (copy (& fixture-a))]
    [truncated : (__tl_dyn-array u8) (__tl_make-array u8 40)]
    (match (elf.read-object (& fixture-a) (& (input.compiler-request 0)))
      [(ReadFailed _) (test.assert-true false "fixture readable")]
      [(ReadObject o)
        (le.set-u32!
          (&mut unknown)
          (+ (array-ref o.relocations 0).id.offset 8)
          200)
        (le.set-u32!
          (&mut outside)
          (+
            (cast
              (array-ref o.sections (array-ref o.groups 0).section.index).file-offset
              : i64)
            4)
          99)])
    (test.assert-owned-string-eq
      (rejected (link-two (& fixture-a) (& fixture-a)))
      "b.o: duplicate symbol: entry_a"
      "duplicate strong definition")
    ;; Strong definitions are one only as copies of one signature's group.
    (test.assert-owned-string-eq
      (rejected (link-two (& fixture-dup-group) (& fixture-dup-plain)))
      "b.o: duplicate symbol: foo"
      "grouped and ungrouped strong definitions")
    (test.assert-owned-string-eq
      (rejected (link-two (& fixture-dup-group) (& fixture-dup-other)))
      "b.o: duplicate symbol: foo"
      "strong definitions in groups of different signatures")
    (test.assert-owned-string-eq
      (rejected (link-two (& fixture-dup-group) (& fixture-dup-group)))
      "accepted"
      "strong definitions in copies of one group")
    (test.assert-owned-string-eq
      (rejected (link-two (& fixture-b) (& unknown)))
      "b.o: unknown relocation type 200"
      "unknown relocation")
    (test.assert-owned-string-eq
      (rejected (link-two (& outside) (& fixture-b)))
      "a.o: invalid ELF object at byte 68"
      "group member outside the file")
    (test.assert-owned-string-eq
      (rejected (link-two (& fixture-a) (& fixture-groups)))
      "b.o: unsupported ELF section: .unknown_nonalloc"
      "unknown section")
    (test.assert-owned-string-eq
      (rejected (link-two (& fixture-a) (& truncated)))
      "b.o: invalid ELF object at byte 40"
      "truncated input")))

(test elf-partial-merges-and-remaps (merge-tests))

(test elf-partial-is-deterministic-and-nests (repeat-tests))

(test elf-partial-keeps-producer-relocations (producer-tests))

(test elf-partial-rejects-before-output (reject-tests))