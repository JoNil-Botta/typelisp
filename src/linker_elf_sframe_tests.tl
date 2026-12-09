;; Merge-order and fail-closed coverage for linker_elf_sframe.tl. Input
;; decoding and relocation pairing are exercised against GNU binutils by
;; scripts/verify-sframe-merge.sh.
(import linker_elf_sframe as merge)
(import compiler_sframe_v3 as sf)
(import stdlib.test)
(import stdlib.iterator)

(define (sframe-merge-test-row
  [start : i64]
  [register : i64]
  [offset : i64]
  [fp : sf.CompilerSframeV3Rule]) : sf.CompilerSframeV3Row
  (sf.CompilerSframeV3Row start false register false offset (Fixed -8) fp))

;; A mask-PC function with three rows.
(define (sframe-merge-test-mask [ra : i64]) : sf.CompilerSframeV3Image
  (sf.CompilerSframeV3Image
    0
    ra
    false
    true
    (__tl_make-array
      (sf.CompilerSframeV3Function 0 18 true 6 false false 28 0 0 3))
    (__tl_make-array
      (sframe-merge-test-row 0 sf.compiler-sframe-v3-dwarf-rsp 8 (Unavailable))
      (sframe-merge-test-row 2 sf.compiler-sframe-v3-dwarf-rsp 16 (Unavailable))
      (sframe-merge-test-row
        5
        sf.compiler-sframe-v3-dwarf-rbp
        16
        (Implicit true -16)))))

;; A FLEX function whose last row needs a two-byte start, then a default
;; zero-row outermost marker in the same table.
(define (sframe-merge-test-flex) : sf.CompilerSframeV3Image
  (sf.CompilerSframeV3Image
    0
    -8
    false
    true
    (__tl_make-array
      (sf.CompilerSframeV3Function 0 70000 false 0 true true 28 0 0 2)
      (sf.CompilerSframeV3Function 0 4 false 0 false false 44 0 2 0))
    (__tl_make-array
      (sf.CompilerSframeV3Row
        0
        false
        12
        false
        300
        (Register 16 false 0)
        (Implicit true -40000))
      (sframe-merge-test-row
        65000
        sf.compiler-sframe-v3-dwarf-rbp
        8
        (Implicit true -16)))))

(define (sframe-merge-test-images) : (__tl_dyn-array sf.CompilerSframeV3Image)
  (__tl_make-array (sframe-merge-test-mask -8) (sframe-merge-test-flex)))

(define (sframe-merge-test-rejects?
  [images : (& (__tl_dyn-array sf.CompilerSframeV3Image))]
  [selected : (__tl_dyn-array merge.Selection)]) : bool
  (match (merge.merge images (& selected))
    [(Ok _) false]
    [(Err _) true]))

(test
  linker-elf-sframe-find-function
  (let
    [image : sf.CompilerSframeV3Image (sframe-merge-test-flex)]
    (test.assert-i64-eq (merge.find-function (& image) 28) 0 "first field")
    (test.assert-i64-eq (merge.find-function (& image) 44) 1 "second field")
    (test.assert-i64-eq (merge.find-function (& image) 36) -1 "size field")))

;; Starts order the output whatever the input order; rows follow their
;; function, and PC type, FLEX and outermost markers survive re-encoding.
(test
  linker-elf-sframe-merge-sorts-and-round-trips
  (let
    [images : (__tl_dyn-array sf.CompilerSframeV3Image)
      (sframe-merge-test-images)]
    [selected : (__tl_dyn-array merge.Selection)
      (__tl_make-array
        (merge.Selection 1 0 1000)
        (merge.Selection 0 0 200)
        (merge.Selection 1 1 0))]
    [limits : sf.CompilerSframeV3Limits (sf.compiler-sframe-v3-default-limits)]
    (match (merge.merge (& images) (& selected))
      [(Err _) (test.assert-true false "merge failed")]
      [(Ok out)
        (test.assert-true out.sorted? "sorted")
        (test.assert-i64-eq (array-length out.rows) 5 "row count")
        (test.assert-i64-eq (array-ref out.functions 0).start-address 0 "first")
        (test.assert-i64-eq (array-ref out.functions 0).row-count 0 "marker")
        (test.assert-i64-eq
          (array-ref out.functions 1).start-address
          200
          "mask")
        (test.assert-i64-eq (array-ref out.functions 1).row-start 0 "mask rows")
        (test.assert-true (array-ref out.functions 1).mask-pc? "mask PC")
        (test.assert-i64-eq (array-ref out.functions 1).repetition-size 6 "rep")
        (test.assert-i64-eq (array-ref out.functions 2).row-start 3 "flex rows")
        (test.assert-true (array-ref out.functions 2).flex? "FLEX")
        (test.assert-i64-eq
          (array-ref out.rows 4).start-offset
          65000
          "row start")
        (for [i (iterator.range 0 3)]
          (+= (array-ref out.functions i).start-address 4198400))
        (match (sf.compiler-sframe-v3-encode (& out) 4194304 (& limits))
          [(Err _) (test.assert-true false "encode failed")]
          [(Ok bytes)
            (match (sf.compiler-sframe-v3-decode (& bytes) 4194304 (& limits))
              [(Err _) (test.assert-true false "decode failed")]
              [(Ok back)
                (test.assert-true back.sorted? "sorted flag")
                (test.assert-true back.decoded-field-pcrel? "PC-relative flag")
                (test.assert-i64-eq
                  (array-ref back.functions 1).start-address
                  4198600
                  "decoded start")
                (test.assert-true
                  (array-ref back.functions 1).mask-pc?
                  "PC type")])])])))

(test
  linker-elf-sframe-merge-rejects-overlap-and-ties
  (let
    [images : (__tl_dyn-array sf.CompilerSframeV3Image)
      (sframe-merge-test-images)]
    (test.assert-true
      (sframe-merge-test-rejects?
        (& images)
        (__tl_make-array (merge.Selection 0 0 0) (merge.Selection 1 1 17)))
      "overlap")
    (test.assert-true
      (sframe-merge-test-rejects?
        (& images)
        (__tl_make-array (merge.Selection 0 0 64) (merge.Selection 1 1 64)))
      "same start")
    (test.assert-true
      (sframe-merge-test-rejects?
        (& images)
        (__tl_make-array (merge.Selection 0 0 -1)))
      "negative start")))

(test
  linker-elf-sframe-merge-rejects-fixed-offset-mismatch
  (let
    [images : (__tl_dyn-array sf.CompilerSframeV3Image)
      (__tl_make-array (sframe-merge-test-mask -16) (sframe-merge-test-flex))]
    (test.assert-true
      (sframe-merge-test-rejects?
        (& images)
        (__tl_make-array (merge.Selection 0 0 0) (merge.Selection 1 1 64)))
      "fixed RA offset")))

(test
  linker-elf-sframe-merge-empty
  (let
    [images : (__tl_dyn-array sf.CompilerSframeV3Image)
      (sframe-merge-test-images)]
    (match (merge.merge (& images) (& (__tl_make-array merge.Selection 0)))
      [(Ok out) (test.assert-i64-eq (array-length out.functions) 0 "empty")]
      [(Err _) (test.assert-true false "empty merge")])))