;; Producer objects for linker_coff_object_reader: their golden dumps, bigobj
;; re-encodings and every truncated prefix. Provenance and regeneration are in
;; tests/fixtures/coff_object_amd64/README.md. A separate module, so modules
;; that reuse linker_coff_object_reader_tests helpers stage no fixtures.
(import linker_coff_object_reader as cor)
(import linker_coff_object_reader_tests as fixture)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(include-bin clang-od "tests/fixtures/coff_object_amd64/clang-cl-od.bin")

(include-bin
  clang-od-shape
  "tests/fixtures/coff_object_amd64/clang-cl-od.shape")

(include-bin clang-o2 "tests/fixtures/coff_object_amd64/clang-cl-o2.bin")

(include-bin
  clang-o2-shape
  "tests/fixtures/coff_object_amd64/clang-cl-o2.shape")

(include-bin
  msvc-code
  "tests/fixtures/coff_object_amd64/msvc-volatile-access.bin")

(include-bin
  msvc-code-shape
  "tests/fixtures/coff_object_amd64/msvc-volatile-access.shape")

(include-bin
  msvc-descriptor
  "tests/fixtures/coff_object_amd64/msvc-import-descriptor.bin")

(include-bin
  msvc-descriptor-shape
  "tests/fixtures/coff_object_amd64/msvc-import-descriptor.shape")

;; The golden dump, the same records in bigobj form, and a stable failure
;; for every truncated prefix.
(define (producer!
  [data : (& d (__tl_dyn-array u8))]
  [golden : (& g (__tl_dyn-array u8))]
  [what : String]) : unit
  (let
    [want
      (byte_buf.to-string
        (byte_buf.from-array (fixture.copy golden (array-length golden))))]
    (test.assert-string-eq (fixture.outcome data) (string.copy (& want)) what)
    (test.assert-string-eq
      (fixture.outcome (& (fixture.to-bigobj data)))
      want
      "bigobj form")
    (for [cut (iterator.range 0 (array-length data))]
      (match (fixture.read (& (fixture.copy data cut)))
        [(Object _) (test.assert-true false "truncated object accepted")]
        [_ unit]))))

(define (section-index [o : (& o cor.CoffObject)] [name : (& str)]) : i64
  (for [i (iterator.range 0 o.sections.len)]
    (when (string.eq (& (array-ref o.sections.slots i).name) name) (return i)))
  -1)

;; Raw facts later owners need, kept exact in the records.
(define (has-section? [data : (& d (__tl_dyn-array u8))] [name : (& str)]) : bool
  (match (fixture.read data)
    [(Object o) (>= (section-index (& o) name) 0)]
    [_ false]))

(define (feat00 [data : (& d (__tl_dyn-array u8))]) : i64
  (match (fixture.read data)
    [(Object o) o.feat00]
    [_ -2]))

(define (producer-tests) : unit
  (producer! (& clang-od) (& clang-od-shape) "clang-cl /Od /Z7 /GS")
  (producer!
    (& clang-o2)
    (& clang-o2-shape)
    "clang-cl /O2 /Gy /GS /guard:cf /Z7")
  (producer! (& msvc-code) (& msvc-code-shape) "MSVC -Ox -Gy -GS -guard:cf -Z7")
  (producer!
    (& msvc-descriptor)
    (& msvc-descriptor-shape)
    "MSVC import descriptor")
  (test.assert-true
    (and
      (has-section? (& clang-o2) ".tls$")
      (has-section? (& clang-o2) ".CRT$XCU")
      (has-section? (& clang-o2) ".gfids$y")
      (has-section? (& clang-o2) ".giats$y")
      (has-section? (& clang-o2) ".gljmp$y")
      (has-section? (& clang-o2) ".debug$S")
      (has-section? (& clang-o2) ".debug$T")
      (has-section? (& clang-o2) ".pdata")
      (has-section? (& clang-o2) ".xdata")
      (has-section? (& clang-o2) ".drectve")
      (has-section? (& clang-o2) ".llvm_addrsig"))
    "TLS, constructor, guard, CodeView, unwind, directive and long-name sections")
  (test.assert-true
    (and
      (has-section? (& msvc-code) ".text$mn")
      (has-section? (& msvc-code) ".chks64")
      (has-section? (& msvc-code) ".debug$S")
      (has-section? (& msvc-code) ".drectve"))
    "MSVC function section and checksum table")
  ;; /guard:cf sets @feat.00 bit 11 in both producers.
  (test.assert-i64-eq
    (bit-and (feat00 (& clang-o2)) 0x800)
    0x800
    "clang guard bit")
  (test.assert-i64-eq
    (bit-and (feat00 (& msvc-code)) 0x800)
    0x800
    "MSVC guard bit")
  (test.assert-i64-eq (bit-and (feat00 (& clang-od)) 0x800) 0 "no guard at /Od"))

(test coff-object-producer-fixtures (producer-tests))