;; AMD64 PE base relocations: the `.reloc` image directory the loader applies
;; when it maps an image away from its preferred base. Every planner that
;; writes an absolute image address (section relocations, TLS, load config,
;; import/export and debug directories) registers the site here; nothing else
;; emits `.reloc` bytes. The plan sorts, dedupes and groups sites into 4 KiB
;; page blocks; the verifier re-parses serialized blocks and proves they cover
;; exactly the registered set.
(import linker_static_graph as graph)
(import stdlib.byte_le as le)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.vector)
(import (vector.vector Site core) as sites)
(import (vector.vector i64) as ints)
(import (sort.vec i64) as sorted)
(cfg test (import stdlib.test))

;; IMAGE_REL_BASED_ABSOLUTE pads a block; IMAGE_REL_BASED_DIR64 adds the
;; load delta to an 8-byte virtual address.
(define absolute : i64
  0)
(define dir64 : i64
  10)
(define page : i64
  4096)

;; The optional-header data directory index of the base relocation table.
(define directory : i64
  5)

;; A sort key holds the site's RVA above its 20-bit registration index.
(define max-sites : i64
  1048576)

;; Rebasing is a typed image profile. A dynamic base sets DYNAMIC_BASE and
;; HIGH_ENTROPY_VA and keeps every relocation; a fixed base strips them, which
;; the image says with RELOCS_STRIPPED.
(defenum Rebase
  (Dynamic)
  (Fixed))

;; EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE, plus RELOCS_STRIPPED when fixed.
(define (file-characteristics [rebase : (& Rebase)]) : i64
  (match rebase
    [(Dynamic) 0x22]
    [(Fixed) 0x23]))

;; NX_COMPAT, plus DYNAMIC_BASE | HIGH_ENTROPY_VA when dynamic.
(define (dll-characteristics [rebase : (& Rebase)]) : i64
  (match rebase
    [(Dynamic) 0x160]
    [(Fixed) 0x100]))

;; A selected feature that needs rebasing (a DLL image) rejects a fixed base.
(define (require-dynamic [rebase : (& Rebase)] [feature : (& str)]) : graph.Status
  (match rebase
    [(Dynamic) (Ok)]
    [(Fixed)
      (Err (cat.str-cat (string.copy feature) " requires a dynamic image base"))]))

;; One absolute image address. `section` is the graph section whose
;; relocation wrote it, or -1; `directory` is the data directory whose
;; builder wrote it, or -1.
(defstruct Site
  (rva i64)
  (kind i64)
  (width i64)
  (section i64)
  (directory i64))

;; Bytes the loader can patch: one mapped section's initialized extent.
(defstruct Extent
  (rva i64)
  (size i64))

(defstruct Registry
  (sites sites.Vec))

(define (new) : Registry
  (Registry (sites.new)))

(define (register! [r : (&mut Registry)] [site : Site]) : unit
  (sites.push-ref! (&mut r.sites) site))

;; The planned table: the profile, the sorted unique DIR64 site RVAs and the
;; serialized blocks. A fixed base or an empty site set has no blocks, no
;; `.reloc` section and a zero directory entry.
(defstruct Table
  (rebase Rebase)
  (sites (__tl_dyn-array i64))
  (bytes (__tl_dyn-array u8)))

(defenum ResultTable
  (Ok Table)
  (Err String))

(define (fixed) : Table
  (Table (Fixed) (__tl_make-array i64 0) (__tl_make-array u8 0)))

(define (size [t : (& Table)]) : i64
  (array-length t.bytes))

(define (describe [s : (& Site)]) : String
  (format.format
    "{:#x} (width {}, type {}, section {}, directory {})"
    s.rva
    s.width
    s.kind
    s.section
    s.directory))

(define (mapped?
  [extents : (& e (__tl_dyn-array Extent))]
  [rva : i64]
  [width : i64]) : bool
  (for [i (iterator.range 0 (array-length extents))]
    (let
      [e : (& e Extent) (& (array-ref (deref extents) i))]
      (when
        (and (>= rva e.rva) (<= width (- (+ e.rva e.size) rva)))
        (return true))))
  false)

(define (page-of [rva : i64]) : i64
  (bit-and rva (- 0 page)))

;; Blocks are a page RVA and byte size followed by u16 entries, padded with one
;; ABSOLUTE entry to 32-bit alignment.
(define (block-bytes [entries : i64]) : i64
  (+ 8 (* 4 (/ (+ entries 1) 2))))

(define (render [unique : (& (__tl_dyn-array i64))]) : (__tl_dyn-array u8)
  (let
    [m (array-length unique)]
    [total : i64 0]
    [j : i64 0]
    (while (< j m)
      (let
        [start j]
        [p (page-of (array-ref (deref unique) j))]
        (while (and (< j m) (= (page-of (array-ref (deref unique) j)) p))
          (+= j 1))
        (+= total (block-bytes (- j start)))))
    (let
      [out (__tl_make-array u8 total)]
      [at : i64 0]
      (set! j 0)
      (while (< j m)
        (let
          [block at]
          [p (page-of (array-ref (deref unique) j))]
          (+= at 8)
          (while (and (< j m) (= (page-of (array-ref (deref unique) j)) p))
            (le.set-u16!
              (&mut out)
              at
              (bit-or (shl dir64 12) (- (array-ref (deref unique) j) p)))
            (+= at 2)
            (+= j 1))
          (when
            (!= (% (- at block) 4) 0)
            (le.set-u16! (&mut out) at absolute)
            (+= at 2))
          (le.set-u32! (&mut out) block p)
          (le.set-u32! (&mut out) (+ block 4) (- at block))))
      out)))

;; Validate, dedupe and serialize the registered sites. Exact duplicates
;; coalesce; a different type or width at one RVA, overlapping patches, a
;; non-DIR64 site and a patch outside the mapped extents fail with the site's
;; provenance. Sites stay below 2^20 and RVAs below 2^32, so every block size
;; and the table size fit their u32 fields.
(define (plan
  [rebase : Rebase]
  [r : (& r Registry)]
  [extents : (& (__tl_dyn-array Extent))]
  [limit : i64]) : ResultTable
  (let
    [n r.sites.len]
    [keys (ints.new)]
    [unique (ints.new)]
    [previous : i64 -1]
    (match rebase
      [(Fixed) (return (Ok (fixed)))]
      [(Dynamic) unit])
    (when
      (or (> n limit) (> n max-sites))
      (return
        (Err
          (format.format
            "{} base relocation sites exceed the limit of {}"
            n
            limit))))
    (for [i (iterator.range 0 n)]
      (let
        [s : (& r Site) (& (array-ref r.sites.slots i))]
        (unless
          (and
            (> s.width 0)
            (<= s.width 8)
            (>= s.rva 0)
            (<= s.rva (- 0x100000000 s.width)))
          (return
            (Err
              (format.format
                "base relocation site outside the 32-bit image: {}"
                (describe s)))))
        (ints.push-ref! (&mut keys) (bit-or (shl s.rva 20) i))))
    (sorted.sort! (&mut keys))
    (for [k (iterator.range 0 keys.len)]
      (let
        [i (bit-and (array-ref keys.slots k) (- max-sites 1))]
        [s : (& r Site) (& (array-ref r.sites.slots i))]
        (if (and
          (>= previous 0)
          (= s.rva (array-ref r.sites.slots previous).rva))
          (unless
            (and
              (= s.kind (array-ref r.sites.slots previous).kind)
              (= s.width (array-ref r.sites.slots previous).width))
            (return
              (Err
                (format.format
                  "conflicting base relocations at {} and {}"
                  (describe (& (array-ref r.sites.slots previous)))
                  (describe s)))))
          (begin
            (when
              (and
                (>= previous 0)
                (<
                  s.rva
                  (+
                    (array-ref r.sites.slots previous).rva
                    (array-ref r.sites.slots previous).width)))
              (return
                (Err
                  (format.format
                    "overlapping base relocations at {} and {}"
                    (describe (& (array-ref r.sites.slots previous)))
                    (describe s)))))
            (unless
              (and (= s.kind dir64) (= s.width 8))
              (return
                (Err
                  (format.format
                    "unsupported AMD64 base relocation {}"
                    (describe s)))))
            (unless
              (mapped? extents s.rva s.width)
              (return
                (Err
                  (format.format
                    "base relocation outside mapped initialized data: {}"
                    (describe s)))))
            (ints.push-ref! (&mut unique) s.rva)
            (set! previous i)))))
    (let
      [rvas (__tl_make-array i64 unique.len)]
      (for [i (iterator.range 0 unique.len)]
        (set! (array-ref rvas i) (array-ref unique.slots i)))
      (let
        [bytes (render (& rvas))]
        (Ok (Table rebase rvas bytes))))))

;; Re-parse `size` bytes of blocks at file offset `at`: ascending page-aligned
;; blocks of 32-bit-aligned size, ascending non-overlapping DIR64 sites inside
;; the mapped extents, ABSOLUTE only as one trailing pad, and exactly the
;; planned site set.
(define (verify
  [out : (& (__tl_dyn-array u8))]
  [at : i64]
  [size : i64]
  [extents : (& (__tl_dyn-array Extent))]
  [expected : (& expected Table)]) : graph.Status
  (let
    [found (ints.new)]
    [pos : i64 0]
    [last-page : i64 -1]
    [next-site : i64 0]
    (unless
      (and (>= at 0) (>= size 0) (<= size (- (array-length out) at)))
      (return (Err "base relocation directory outside the image")))
    (while (< pos size)
      (unless
        (<= 8 (- size pos))
        (return
          (Err (format.format "truncated base relocation block at +{:#x}" pos))))
      (let
        [p (le.read-u32 out (+ at pos))]
        [bytes (le.read-u32 out (+ at pos 4))]
        [count (/ (- bytes 8) 2)]
        (unless
          (and (> bytes 8) (= (% bytes 4) 0))
          (return
            (Err
              (format.format
                "invalid base relocation block size {} at +{:#x}"
                bytes
                pos))))
        (unless
          (<= bytes (- size pos))
          (return
            (Err
              (format.format "truncated base relocation block at +{:#x}" pos))))
        (unless
          (and (= (% p page) 0) (> p last-page))
          (return
            (Err
              (format.format
                "unaligned or unsorted base relocation page {:#x}"
                p))))
        (for [e (iterator.range 0 count)]
          (let
            [entry (le.read-u16 out (+ at pos 8 (* 2 e)))]
            [kind (shr entry 12)]
            [site (+ p (bit-and entry 0xfff))]
            (cond
              [(= kind dir64)
                (unless
                  (>= site next-site)
                  (return
                    (Err
                      (format.format
                        "unsorted, duplicate or overlapping base relocation {:#x}"
                        site))))
                (unless
                  (mapped? extents site 8)
                  (return
                    (Err
                      (format.format
                        "base relocation {:#x} outside mapped initialized data"
                        site))))
                (ints.push-ref! (&mut found) site)
                (set! next-site (+ site 8))]
              [(= kind absolute)
                (unless
                  (and (= entry 0) (> count 1) (= e (- count 1)))
                  (return
                    (Err
                      (format.format
                        "misplaced ABSOLUTE base relocation in page {:#x}"
                        p))))]
              [else
                (return
                  (Err
                    (format.format
                      "unsupported base relocation type {} at {:#x}"
                      kind
                      site)))])))
        (+= pos bytes)
        (set! last-page p)))
    (let
      [want : (& expected (__tl_dyn-array i64)) (& expected.sites)]
      [i : i64 0]
      [j : i64 0]
      (while (or (< i (array-length want)) (< j found.len))
        (cond
          [(or
              (= j found.len)
              (and
                (< i (array-length want))
                (< (array-ref (deref want) i) (array-ref found.slots j))))
            (return
              (Err
                (format.format
                  "registered base relocation {:#x} is not covered"
                  (array-ref (deref want) i))))]
          [(or
              (= i (array-length want))
              (> (array-ref (deref want) i) (array-ref found.slots j)))
            (return
              (Err
                (format.format
                  "unregistered base relocation {:#x}"
                  (array-ref found.slots j))))]
          [else
            (+= i 1)
            (+= j 1)])))
    (Ok)))

(cfg
  test
  (define (sites-of [rvas : (& (Slice i64))]) : Registry
    (let
      [r (new)]
      (for [i (iterator.range 0 (length rvas))]
        (register! (&mut r) (Site (array-ref rvas i) dir64 8 i -1)))
      r)))

(cfg
  test
  (define (extents-of [rva : i64] [size : i64]) : (__tl_dyn-array Extent)
    (let
      [out (__tl_make-array Extent 1)]
      (set! (array-ref out 0) (Extent rva size))
      out)))

(cfg
  test
  (define (planned [r : (& Registry)]) : Table
    (match (plan (Dynamic) r (& (extents-of 0x1000 0x3000)) max-sites)
      [(Ok t) t]
      [(Err why)
        (test.assert-true false why)
        (fixed)])))

(cfg
  test
  (define (rejects [r : (& Registry)] [limit : i64] [message : (& str)]) : unit
    (match (plan (Dynamic) r (& (extents-of 0x1000 0x3000)) limit)
      [(Ok _) (test.assert-true false (string.copy message))]
      [(Err why) (test.assert-string-eq (& why) message "plan diagnostic")])))

(cfg
  test
  (define (verdict [bytes : (& (__tl_dyn-array u8))] [t : (& Table)]) : String
    (match (verify
      bytes
      0
      (array-length bytes)
      (& (extents-of 0x1000 0x3000))
      t)
      [(Ok) ""]
      [(Err why) why])))

(test
  base-reloc-blocks
  ;; Two pages: the first and last offsets of page 0x1000, then three sites of
  ;; page 0x2000 padded with one ABSOLUTE entry. Exact duplicates coalesce and
  ;; registration order does not matter.
  (let
    [t
      (planned
        (& (sites-of (& (array 0x2010 0x1ff8 0x2000 0x1000 0x2008 0x1ff8)))))]
    (test.assert-i64-eq (size (& t)) 28 "table size")
    (test.assert-i64-eq (array-length t.sites) 5 "unique sites")
    (test.assert-i64-eq (le.read-u32 (& t.bytes) 0) 0x1000 "first page")
    (test.assert-i64-eq (le.read-u32 (& t.bytes) 4) 12 "first block size")
    (test.assert-i64-eq (le.read-u16 (& t.bytes) 8) 0xa000 "first offset")
    (test.assert-i64-eq (le.read-u16 (& t.bytes) 10) 0xaff8 "last offset")
    (test.assert-i64-eq (le.read-u32 (& t.bytes) 12) 0x2000 "second page")
    (test.assert-i64-eq (le.read-u32 (& t.bytes) 16) 16 "padded block size")
    (test.assert-i64-eq (le.read-u16 (& t.bytes) 20) 0xa000 "page start")
    (test.assert-i64-eq (le.read-u16 (& t.bytes) 24) 0xa010 "third site")
    (test.assert-i64-eq (le.read-u16 (& t.bytes) 26) 0 "ABSOLUTE padding")
    (test.assert-string-eq (verdict (& t.bytes) (& t)) "" "verified")
    ;; The same set registered in another order renders identical bytes.
    (let
      [again
        (planned (& (sites-of (& (array 0x1000 0x1ff8 0x2000 0x2008 0x2010)))))]
      (for [i (iterator.range 0 28)]
        (test.assert-i64-eq
          (le.byte-le-at (& again.bytes) i)
          (le.byte-le-at (& t.bytes) i)
          "deterministic bytes")))))

(test
  base-reloc-empty-and-fixed
  (let
    [t (planned (& (new)))]
    (test.assert-i64-eq (size (& t)) 0 "an empty set has no blocks")
    (test.assert-string-eq (verdict (& t.bytes) (& t)) "" "empty verifies"))
  ;; A fixed base keeps no relocation and says so in its headers.
  (match (plan
    (Fixed)
    (& (sites-of (& (array 0x1000))))
    (& (extents-of 0x1000 0x1000))
    max-sites)
    [(Ok t) (test.assert-i64-eq (size (& t)) 0 "fixed base strips sites")]
    [(Err why) (test.assert-true false why)])
  (test.assert-i64-eq (file-characteristics (& (Fixed))) 0x23 "RELOCS_STRIPPED")
  (test.assert-i64-eq (file-characteristics (& (Dynamic))) 0x22 "relocatable")
  (test.assert-i64-eq (dll-characteristics (& (Fixed))) 0x100 "NX only")
  (test.assert-i64-eq (dll-characteristics (& (Dynamic))) 0x160 "ASLR")
  (match (require-dynamic (& (Fixed)) "a DLL image")
    [(Ok) (test.assert-true false "fixed DLL accepted")]
    [(Err why)
      (test.assert-string-eq
        (& why)
        "a DLL image requires a dynamic image base"
        "fixed rejection")])
  (match (require-dynamic (& (Dynamic)) "a DLL image")
    [(Ok) unit]
    [(Err why) (test.assert-true false why)]))

(test
  base-reloc-plan-rejections
  (let
    [conflict (sites-of (& (array 0x1000)))]
    (register! (&mut conflict) (Site 0x1000 3 4 7 -1))
    (rejects
      (& conflict)
      max-sites
      "conflicting base relocations at 0x1000 (width 8, type 10, section 0, directory -1) and 0x1000 (width 4, type 3, section 7, directory -1)"))
  (rejects
    (& (sites-of (& (array 0x1000 0x1004))))
    max-sites
    "overlapping base relocations at 0x1000 (width 8, type 10, section 0, directory -1) and 0x1004 (width 8, type 10, section 1, directory -1)")
  (let
    [highlow (new)]
    (register! (&mut highlow) (Site 0x1000 3 4 2 9))
    (rejects
      (& highlow)
      max-sites
      "unsupported AMD64 base relocation 0x1000 (width 4, type 3, section 2, directory 9)"))
  ;; A discarded or unmapped contribution has no extent; a patch may not
  ;; straddle the end of one.
  (rejects
    (& (sites-of (& (array 0x5000))))
    max-sites
    "base relocation outside mapped initialized data: 0x5000 (width 8, type 10, section 0, directory -1)")
  (rejects
    (& (sites-of (& (array 0x3ffc))))
    max-sites
    "base relocation outside mapped initialized data: 0x3ffc (width 8, type 10, section 0, directory -1)")
  (rejects
    (& (sites-of (& (array 0xfffffffc))))
    max-sites
    "base relocation site outside the 32-bit image: 0xfffffffc (width 8, type 10, section 0, directory -1)")
  (rejects
    (& (sites-of (& (array -8))))
    max-sites
    "base relocation site outside the 32-bit image: 0xfffffffffffffff8 (width 8, type 10, section 0, directory -1)")
  (rejects
    (& (sites-of (& (array 0x1000 0x1008 0x1010))))
    2
    "3 base relocation sites exceed the limit of 2"))

(cfg
  test
  (define (check
    [t : (& Table)]
    [at : i64]
    [value : i64]
    [wide : bool]
    [message : (& str)]) : unit
    (let
      [bytes (__tl_make-array u8 (size t))]
      (for [i (iterator.range 0 (size t))]
        (set! (array-ref bytes i) (array-ref t.bytes i)))
      (if wide
        (le.set-u32! (&mut bytes) at value)
        (le.set-u16! (&mut bytes) at value))
      (test.assert-string-eq (verdict (& bytes) t) message "verify"))))

(test
  base-reloc-verify-mutations
  (let
    [t (planned (& (sites-of (& (array 0x1000 0x1ff8 0x2000 0x2008 0x2010)))))]
    ;; Block size: not 32-bit aligned, entry-less, or past the directory.
    (check (& t) 4 14 true "invalid base relocation block size 14 at +0x0")
    (check (& t) 4 8 true "invalid base relocation block size 8 at +0x0")
    (check (& t) 16 20 true "truncated base relocation block at +0xc")
    (check
      (& t)
      0
      0x1008
      true
      "unaligned or unsorted base relocation page 0x1008")
    (check
      (& t)
      12
      0x1000
      true
      "unaligned or unsorted base relocation page 0x1000")
    (check
      (& t)
      10
      0xa000
      false
      "unsorted, duplicate or overlapping base relocation 0x1000")
    (check
      (& t)
      10
      0xa004
      false
      "unsorted, duplicate or overlapping base relocation 0x1004")
    (check (& t) 24 0x3010 false "unsupported base relocation type 3 at 0x2010")
    (check (& t) 26 0xa018 false "unregistered base relocation 0x2018")
    (check
      (& t)
      22
      0x0
      false
      "misplaced ABSOLUTE base relocation in page 0x2000")
    (check
      (& t)
      26
      0x0018
      false
      "misplaced ABSOLUTE base relocation in page 0x2000")
    (check
      (& t)
      12
      0x4000
      true
      "base relocation 0x4000 outside mapped initialized data"))
  ;; Coverage is exact in both directions.
  (let
    [t (planned (& (sites-of (& (array 0x1000 0x1008)))))]
    [more (planned (& (sites-of (& (array 0x1000 0x1008 0x1010)))))]
    [less (planned (& (sites-of (& (array 0x1000)))))]
    (test.assert-string-eq
      (verdict (& t.bytes) (& more))
      "registered base relocation 0x1010 is not covered"
      "missing coverage")
    (test.assert-string-eq
      (verdict (& t.bytes) (& less))
      "unregistered base relocation 0x1008"
      "extra site"))
  ;; A truncated directory ends inside a block header.
  (let
    [t (planned (& (sites-of (& (array 0x1000)))))]
    (match (verify (& t.bytes) 0 6 (& (extents-of 0x1000 0x3000)) (& t))
      [(Ok) (test.assert-true false "truncated header accepted")]
      [(Err why)
        (test.assert-string-eq
          (& why)
          "truncated base relocation block at +0x0"
          "truncated header")])))