;; The image validator accepts real final images (GNU ld PIE/static/DSO and
;; TypeLisp's static linker) and synthetic baselines built here byte by byte;
;; every rejection reason has a mutation that flips one baseline to reject.
;; Nothing here calls the linker's layout or serializer code.
(import linker_elf_image_validate as v)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(include-bin gcc-pie "../tests/fixtures/elf-image/gcc-pie.in")

(include-bin gcc-pie-now "../tests/fixtures/elf-image/gcc-pie-now.in")

(include-bin gcc-static "../tests/fixtures/elf-image/gcc-static.in")

(include-bin typelisp-static "../tests/fixtures/elf-image/typelisp-static.in")

(include-bin gcc-shared "../tests/fixtures/elf-dso/gcc-both.in")

(define (names [name : String]) : (__tl_dyn-array String)
  (__tl_make-array name))

(define (static-policy) : v.Policy
  (v.Policy (Exec) "" (__tl_make-array String 0) (NoRunpath) false false))

(define (pie-policy [now : bool]) : v.Policy
  (v.Policy
    (Pie)
    "/lib64/ld-linux-x86-64.so.2"
    (names "libc.so.6")
    (NoRunpath)
    true
    now))

(define (set-u8! [image : (&mut (__tl_dyn-array u8))] [at : i64] [value : i64]) : unit
  (set! (array-ref image at) (cast value : u8)))

(define (header!
  [image : (&mut (__tl_dyn-array u8))]
  [kind : i64]
  [entry : i64]
  [phnum : i64]
  [shoff : i64]
  [shnum : i64]
  [shstrndx : i64]) : unit
  (le.set-u32! image 0 1179403647)
  (set-u8! image 4 2)
  (set-u8! image 5 1)
  (set-u8! image 6 1)
  (le.set-u16! image 16 kind)
  (le.set-u16! image 18 62)
  (le.set-u32! image 20 1)
  (le.set-u64! image 24 entry)
  (le.set-u64! image 32 64)
  (le.set-u64! image 40 shoff)
  (le.set-u16! image 52 64)
  (le.set-u16! image 54 56)
  (le.set-u16! image 56 phnum)
  (le.set-u16!
    image
    58
    (if (> shnum 0)
      64
      0))
  (le.set-u16! image 60 shnum)
  (le.set-u16! image 62 shstrndx))

(define (phdr!
  [image : (&mut (__tl_dyn-array u8))]
  [i : i64]
  [kind : i64]
  [flags : i64]
  [offset : i64]
  [vaddr : i64]
  [filesz : i64]
  [memsz : i64]
  [align : i64]) : unit
  (let
    [at : i64 (+ 64 (* i 56))]
    (le.set-u32! image at kind)
    (le.set-u32! image (+ at 4) flags)
    (le.set-u64! image (+ at 8) offset)
    (le.set-u64! image (+ at 16) vaddr)
    (le.set-u64! image (+ at 24) vaddr)
    (le.set-u64! image (+ at 32) filesz)
    (le.set-u64! image (+ at 40) memsz)
    (le.set-u64! image (+ at 48) align)))

;; Program header field `field` (byte offset within the entry).
(define (phdr-set!
  [image : (&mut (__tl_dyn-array u8))]
  [i : i64]
  [field : i64]
  [value : i64]) : unit
  (if (< field 8)
    (le.set-u32! image (+ (+ 64 (* i 56)) field) value)
    (le.set-u64! image (+ (+ 64 (* i 56)) field) value)))

(define static-shoff : i64
  10240)

(define (shdr!
  [image : (&mut (__tl_dyn-array u8))]
  [i : i64]
  [kind : i64]
  [flags : i64]
  [addr : i64]
  [offset : i64]
  [size : i64]) : unit
  (let
    [at : i64 (+ static-shoff (* i 64))]
    (le.set-u32! image (+ at 4) kind)
    (le.set-u64! image (+ at 8) flags)
    (le.set-u64! image (+ at 16) addr)
    (le.set-u64! image (+ at 24) offset)
    (le.set-u64! image (+ at 32) size)))

(define (shdr-set!
  [image : (&mut (__tl_dyn-array u8))]
  [i : i64]
  [field : i64]
  [value : i64]) : unit
  (if (< field 8)
    (le.set-u32! image (+ (+ static-shoff (* i 64)) field) value)
    (le.set-u64! image (+ (+ static-shoff (* i 64)) field) value)))

;; ET_EXEC: R, RX and RW (with BSS) loads at 0x400000, a build-ID note, a
;; non-executable stack and five sections.
(define (static-image) : (__tl_dyn-array u8)
  (let
    [image : (__tl_dyn-array u8) (__tl_make-array u8 10560)]
    (header! (&mut image) 2 4198400 6 static-shoff 5 4)
    (phdr! (&mut image) 0 6 4 64 4194368 336 336 8)
    (phdr! (&mut image) 1 1 4 0 4194304 4096 4096 4096)
    (phdr! (&mut image) 2 1 5 4096 4198400 4096 4096 4096)
    (phdr! (&mut image) 3 1 6 8192 4202496 2048 6144 4096)
    (phdr! (&mut image) 4 1685382481 6 0 0 0 0 16)
    (phdr! (&mut image) 5 4 4 512 4194816 36 36 4)
    (le.set-u32! (&mut image) 512 4)
    (le.set-u32! (&mut image) 516 20)
    (le.set-u32! (&mut image) 520 3)
    (le.set-u32! (&mut image) 524 5590599)
    (shdr! (&mut image) 1 1 6 4198400 4096 256)
    (shdr! (&mut image) 2 1 3 4202496 8192 256)
    (shdr! (&mut image) 3 8 3 4204544 10240 2048)
    (shdr! (&mut image) 4 3 0 0 768 16)
    image))

(define (write-text!
  [image : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [text : (& str)]) : unit
  (for [i (iterator.range 0 (string-length text))]
    (set-u8! image (+ at i) (cast (string.char-at text i) : i64))))

(define dynamic-at : i64
  8192)

(define (dyn!
  [image : (&mut (__tl_dyn-array u8))]
  [k : i64]
  [tag : i64]
  [value : i64]) : unit
  (le.set-u64! image (+ dynamic-at (* k 16)) tag)
  (le.set-u64! image (+ (+ dynamic-at (* k 16)) 8) value))

;; ET_DYN PIE: PT_INTERP, R/RX/RW loads, PT_DYNAMIC and a one-page RELRO in
;; the RW load, one RELATIVE and one JUMP_SLOT relocation, BIND_NOW and
;; DF_1_NOW. Row 11 of .dynamic is a spare DT_DEBUG for mutations.
(define (pie-image) : (__tl_dyn-array u8)
  (let
    [image : (__tl_dyn-array u8) (__tl_make-array u8 20480)]
    (header! (&mut image) 3 4096 8 0 0 0)
    (phdr! (&mut image) 0 6 4 64 64 448 448 8)
    (phdr! (&mut image) 1 3 4 512 512 28 28 1)
    (phdr! (&mut image) 2 1 4 0 0 4096 4096 4096)
    (phdr! (&mut image) 3 1 5 4096 4096 4096 4096 4096)
    (phdr! (&mut image) 4 1 6 8192 12288 8192 8192 4096)
    (phdr! (&mut image) 5 2 6 8192 12288 208 208 8)
    (phdr! (&mut image) 6 1685382482 4 8192 12288 4096 4096 1)
    (phdr! (&mut image) 7 1685382481 6 0 0 0 0 16)
    (write-text! (&mut image) 512 "/lib64/ld-linux-x86-64.so.2")
    (write-text! (&mut image) 769 "libc.so.6")
    (write-text! (&mut image) 779 "$ORIGIN/lib")
    (le.set-u64! (&mut image) 1024 14336)
    (le.set-u64! (&mut image) 1032 8)
    (le.set-u64! (&mut image) 1056 14344)
    (le.set-u64! (&mut image) 1064 4294967303)
    (dyn! (&mut image) 0 1 1)
    (dyn! (&mut image) 1 5 768)
    (dyn! (&mut image) 2 10 23)
    (dyn! (&mut image) 3 7 1024)
    (dyn! (&mut image) 4 8 24)
    (dyn! (&mut image) 5 9 24)
    (dyn! (&mut image) 6 23 1056)
    (dyn! (&mut image) 7 2 24)
    (dyn! (&mut image) 8 20 7)
    (dyn! (&mut image) 9 30 8)
    (dyn! (&mut image) 10 1879048187 134217729)
    (dyn! (&mut image) 11 21 0)
    image))

(define (report-text [image : (& (__tl_dyn-array u8))] [policy : (& v.Policy)]) : String
  (let
    [report : v.Report (v.validate image policy)]
    (v.failure-text (& report))))

(define (accepts
  [image : (& (__tl_dyn-array u8))]
  [policy : (& v.Policy)]
  [what : String]) : unit
  (test.assert-owned-string-eq (report-text image policy) "" what))

(define (rejects
  [image : (& (__tl_dyn-array u8))]
  [policy : (& v.Policy)]
  [reason : v.Reason]
  [what : String]) : unit
  (let
    [report : v.Report (v.validate image policy)]
    (test.assert-true (v.has? (& report) reason) what)))

(define (static-rejects
  [image : (& (__tl_dyn-array u8))]
  [reason : v.Reason]
  [what : String]) : unit
  (let
    [policy : v.Policy (static-policy)]
    (rejects image (& policy) reason what)))

(define (pie-rejects
  [image : (& (__tl_dyn-array u8))]
  [reason : v.Reason]
  [what : String]) : unit
  (let
    [policy : v.Policy (pie-policy true)]
    (rejects image (& policy) reason what)))

(test
  real-final-images-are-accepted
  (let
    [static : v.Policy (static-policy)]
    [lazy : v.Policy (pie-policy false)]
    [now : v.Policy (pie-policy true)]
    [shared : v.Policy
      (v.Policy (Shared) "" (names "libc.so.6") (NoRunpath) true true)]
    (accepts (& typelisp-static) (& static) "TypeLisp static ET_EXEC")
    (accepts (& gcc-static) (& static) "gcc -static ET_EXEC")
    (accepts (& gcc-pie) (& lazy) "gcc -pie, lazy binding")
    (accepts (& gcc-pie-now) (& now) "gcc -pie -z now")
    (accepts (& gcc-shared) (& shared) "gcc -shared -z now")
    ;; The policy is exact: the same bytes fail a different contract.
    (rejects (& gcc-pie) (& now) (NowMismatch) "lazy PIE under a NOW policy")
    (rejects
      (& gcc-pie-now)
      (& lazy)
      (NowMismatch)
      "NOW PIE under a lazy policy")
    (rejects (& gcc-pie) (& static) (TypeMismatch) "PIE is not ET_EXEC")
    (rejects
      (& gcc-pie)
      (& static)
      (InterpMismatch)
      "TypeLisp-only has no PT_INTERP")
    (rejects
      (& gcc-pie)
      (& static)
      (NeededMismatch)
      "TypeLisp-only has no DT_NEEDED")
    (rejects
      (& gcc-static)
      (& lazy)
      (DynamicMissing)
      "static ET_EXEC is not a PIE")))

(test
  synthetic-baselines-are-accepted
  (let
    [static : v.Policy (static-policy)]
    [pie : v.Policy (pie-policy true)]
    [origin : v.Policy (pie-policy true)]
    [exact : v.Policy (pie-policy true)]
    [image : (__tl_dyn-array u8) (pie-image)]
    (accepts (& (static-image)) (& static) "static baseline")
    (accepts (& image) (& pie) "PIE baseline with redundant NOW encodings")
    ;; DF_1_NOW alone is as good as all three encodings.
    (dyn! (&mut image) 9 30 0)
    (accepts (& image) (& pie) "DF_1_NOW alone")
    ;; Deprecated DT_BIND_NOW alone.
    (dyn! (&mut image) 10 1879048187 134217728)
    (dyn! (&mut image) 11 24 0)
    (accepts (& image) (& pie) "DT_BIND_NOW alone")
    (dyn! (&mut image) 9 30 8)
    (dyn! (&mut image) 11 29 11)
    (set! origin.runpath (OriginOnly))
    (set! exact.runpath (ExactRunpath "$ORIGIN/lib"))
    (accepts (& image) (& origin) "$ORIGIN runpath")
    (accepts (& image) (& exact) "exact runpath")
    (rejects (& image) (& pie) (RunpathMismatch) "runpath under NoRunpath")
    (set! exact.runpath (ExactRunpath "/usr/lib"))
    (rejects (& image) (& exact) (RunpathMismatch) "different exact runpath")
    (write-text! (&mut image) 779 "/opt/ORIGIN")
    (rejects
      (& image)
      (& origin)
      (RunpathMismatch)
      "absolute runpath under $ORIGIN-only")))

(test
  file-header-and-table-rejections
  (let
    [static : v.Policy (static-policy)]
    [small : v.Limits (v.default-limits)]
    [short : (__tl_dyn-array u8) (__tl_make-array u8 32)]
    [a : (__tl_dyn-array u8) (static-image)]
    [b : (__tl_dyn-array u8) (static-image)]
    [c : (__tl_dyn-array u8) (static-image)]
    [d : (__tl_dyn-array u8) (static-image)]
    [e : (__tl_dyn-array u8) (static-image)]
    [f : (__tl_dyn-array u8) (static-image)]
    [g : (__tl_dyn-array u8) (static-image)]
    [h : (__tl_dyn-array u8) (static-image)]
    (set! small.image 100)
    (let
      [report : v.Report (v.validate-limited (& a) (& static) small)]
      (test.assert-true (v.has? (& report) (TooLarge)) "image cap"))
    (set! small.image 1073741824)
    (set! small.headers 4)
    (let
      [report : v.Report (v.validate-limited (& a) (& static) small)]
      (test.assert-true (v.has? (& report) (TooManyHeaders)) "header cap"))
    (static-rejects (& short) (Truncated) "shorter than the ELF header")
    (set-u8! (&mut a) 5 2)
    (static-rejects (& a) (BadIdent) "big-endian")
    (le.set-u16! (&mut b) 18 3)
    (static-rejects (& b) (BadMachine) "i386")
    (le.set-u16! (&mut c) 16 3)
    (static-rejects (& c) (TypeMismatch) "ET_DYN under an ET_EXEC policy")
    (le.set-u16! (&mut d) 54 32)
    (static-rejects (& d) (BadHeaderSize) "phentsize")
    (le.set-u16! (&mut e) 62 65535)
    (static-rejects (& e) (ExtendedNumbering) "SHN_XINDEX")
    (le.set-u64! (&mut f) 32 10552)
    (static-rejects (& f) (TableOutside) "program headers past EOF")
    (le.set-u16! (&mut g) 62 1)
    (static-rejects (& g) (BadShstrndx) "names in a PROGBITS section")
    (le.set-u16! (&mut g) 62 9)
    (static-rejects (& g) (BadShstrndx) "name table index past the table")
    (le.set-u64! (&mut h) 40 10248)
    (le.set-u16! (&mut h) 60 5)
    (static-rejects (& h) (TableOutside) "section headers past EOF")))

(test
  load-mapping-rejections
  (let
    [a : (__tl_dyn-array u8) (static-image)]
    [b : (__tl_dyn-array u8) (static-image)]
    [c : (__tl_dyn-array u8) (static-image)]
    [d : (__tl_dyn-array u8) (static-image)]
    [e : (__tl_dyn-array u8) (static-image)]
    [f : (__tl_dyn-array u8) (static-image)]
    [g : (__tl_dyn-array u8) (static-image)]
    [h : (__tl_dyn-array u8) (static-image)]
    [i : (__tl_dyn-array u8) (static-image)]
    [j : (__tl_dyn-array u8) (static-image)]
    [k : (__tl_dyn-array u8) (static-image)]
    [l : (__tl_dyn-array u8) (static-image)]
    [m : (__tl_dyn-array u8) (static-image)]
    (phdr-set! (&mut a) 3 40 4611686018427387904)
    (static-rejects (& a) (AddressOverflow) "p_memsz overflow")
    (phdr-set! (&mut b) 3 8 10000)
    (static-rejects (& b) (SegmentOutsideFile) "load bytes past EOF")
    (phdr-set! (&mut c) 2 40 2048)
    (static-rejects (& c) (FileExceedsMemory) "p_filesz > p_memsz")
    (phdr-set! (&mut d) 1 0 5)
    (phdr-set! (&mut d) 2 0 5)
    (phdr-set! (&mut d) 3 0 5)
    (static-rejects (& d) (NoLoad) "no PT_LOAD")
    (phdr-set! (&mut e) 2 48 16)
    (static-rejects (& e) (BadLoadAlignment) "sub-page alignment")
    (phdr-set! (&mut f) 2 16 4198416)
    (static-rejects (& f) (LoadIncongruent) "offset/address not congruent")
    (phdr-set! (&mut g) 2 16 4186112)
    (static-rejects (& g) (LoadOrder) "descending PT_LOAD")
    (phdr-set! (&mut h) 1 40 6144)
    (static-rejects (& h) (LoadOverlap) "R load overlaps RX load")
    ;; RX ends mid-page and RW starts on its tail page from the same file
    ;; page: no single header is RWX, but that page is.
    (phdr-set! (&mut i) 2 32 2048)
    (phdr-set! (&mut i) 2 40 2048)
    (phdr! (&mut i) 3 1 6 6144 4200448 2048 6144 4096)
    (shdr-set! (&mut i) 1 32 16)
    (shdr-set! (&mut i) 2 16 4200448)
    (shdr-set! (&mut i) 2 24 6144)
    (shdr-set! (&mut i) 3 16 4200448)
    (static-rejects (& i) (WritableExecutable) "page-tail W+X across two loads")
    (phdr-set! (&mut j) 2 4 7)
    (static-rejects (& j) (WritableExecutable) "RWX load")
    ;; RW shares the RX tail page but maps it from a different file page.
    (phdr-set! (&mut k) 2 32 2048)
    (phdr-set! (&mut k) 2 40 2048)
    (phdr-set! (&mut k) 3 16 4200448)
    (static-rejects (& k) (ContradictoryMapping) "one page from two file pages")
    (le.set-u64! (&mut l) 24 4194304)
    (static-rejects (& l) (EntryNotExecutable) "entry in a read-only load")
    ;; The entry lies in the RX load's page-rounded tail, not its bytes.
    (phdr-set! (&mut m) 2 32 2048)
    (phdr-set! (&mut m) 2 40 2048)
    (shdr-set! (&mut m) 1 32 16)
    (le.set-u64! (&mut m) 24 4200704)
    (static-rejects (& m) (EntryNotExecutable) "entry in page padding")))

(test
  supplementary-header-rejections
  (let
    [a : (__tl_dyn-array u8) (static-image)]
    [b : (__tl_dyn-array u8) (static-image)]
    [c : (__tl_dyn-array u8) (static-image)]
    [d : (__tl_dyn-array u8) (static-image)]
    [e : (__tl_dyn-array u8) (static-image)]
    [f : (__tl_dyn-array u8) (static-image)]
    [g : (__tl_dyn-array u8) (static-image)]
    [h : (__tl_dyn-array u8) (pie-image)]
    [i : (__tl_dyn-array u8) (pie-image)]
    [j : (__tl_dyn-array u8) (pie-image)]
    [wrong : v.Policy (pie-policy true)]
    [pie : (__tl_dyn-array u8) (pie-image)]
    [interp : v.Policy (static-policy)]
    (phdr-set! (&mut a) 5 16 5242880)
    (static-rejects (& a) (EscapesLoad) "note outside every load")
    (phdr-set! (&mut b) 5 16 4194832)
    (static-rejects
      (& b)
      (ContradictoryMapping)
      "note address with another delta")
    (phdr-set! (&mut c) 5 0 1685382481)
    (static-rejects (& c) (DuplicateHeader) "two PT_GNU_STACK")
    (phdr-set! (&mut d) 0 32 56)
    (static-rejects (& d) (PhdrMismatch) "PT_PHDR shorter than the table")
    (phdr-set! (&mut e) 4 0 0)
    (static-rejects (& e) (StackMissing) "no PT_GNU_STACK")
    (phdr-set! (&mut f) 4 4 7)
    (static-rejects (& f) (StackExecutable) "PF_X stack")
    (le.set-u32! (&mut g) 512 100)
    (static-rejects (& g) (NoteMalformed) "note name past the segment")
    ;; Swap PT_INTERP behind the first PT_LOAD.
    (phdr! (&mut h) 1 1 4 0 0 4096 4096 4096)
    (phdr! (&mut h) 2 3 4 512 512 28 28 1)
    (pie-rejects (& h) (InterpAfterLoad) "PT_INTERP after PT_LOAD")
    (set-u8! (&mut i) 539 120)
    (pie-rejects (& i) (InterpUnterminated) "no NUL")
    (set! wrong.interp "/lib/ld-musl-x86_64.so.1")
    (rejects (& pie) (& wrong) (InterpMismatch) "other interpreter")
    (set! interp.interp "/lib64/ld-linux-x86-64.so.2")
    (rejects (& (static-image)) (& interp) (InterpMismatch) "missing PT_INTERP")
    (phdr-set! (&mut j) 1 0 0)
    (pie-rejects (& j) (InterpMismatch) "PT_INTERP required")))

(test
  relro-rejections-and-boundaries
  (let
    [a : (__tl_dyn-array u8) (pie-image)]
    [b : (__tl_dyn-array u8) (pie-image)]
    [c : (__tl_dyn-array u8) (pie-image)]
    [d : (__tl_dyn-array u8) (pie-image)]
    [e : (__tl_dyn-array u8) (pie-image)]
    [f : (__tl_dyn-array u8) (pie-image)]
    [pie : v.Policy (pie-policy true)]
    (phdr-set! (&mut a) 6 0 0)
    (pie-rejects (& a) (RelroMissing) "no PT_GNU_RELRO")
    ;; A partial last page is not protected: 4095 bytes protect nothing.
    (phdr-set! (&mut b) 6 32 4095)
    (phdr-set! (&mut b) 6 40 4095)
    (pie-rejects (& b) (RelroMissing) "RELRO shorter than a page")
    ;; A partial first page is protected: start 0x3008 still covers 0x3000.
    (phdr! (&mut c) 6 1685382482 4 8200 12296 4088 4088 1)
    (accepts (& c) (& pie) "partial first RELRO page")
    ;; The JUMP_SLOT lies inside p_memsz but in the unprotected last page.
    (phdr-set! (&mut d) 6 32 5120)
    (phdr-set! (&mut d) 6 40 5120)
    (le.set-u64! (&mut d) 1056 16640)
    (pie-rejects (& d) (LazySlotUnprotected) "slot in partial last RELRO page")
    (phdr-set! (&mut e) 4 4 4)
    (pie-rejects (& e) (RelroNotWritable) "RELRO in a read-only load")
    (pie-rejects (& e) (DynamicNotWritable) "PT_DYNAMIC in a read-only load")
    (pie-rejects
      (& e)
      (RelocTargetNotWritable)
      "relocation into read-only load")
    ;; RELRO moved to the second page: .dynamic and the PLT slot are open.
    (phdr! (&mut f) 6 1685382482 4 12288 16384 4096 4096 1)
    (pie-rejects (& f) (RelroCoverage) "RELRO misses PT_DYNAMIC")
    (pie-rejects (& f) (LazySlotUnprotected) "PLT slot outside RELRO under NOW")))

(test
  dynamic-rejections
  (let
    [a : (__tl_dyn-array u8) (pie-image)]
    [b : (__tl_dyn-array u8) (pie-image)]
    [c : (__tl_dyn-array u8) (pie-image)]
    [d : (__tl_dyn-array u8) (pie-image)]
    [e : (__tl_dyn-array u8) (pie-image)]
    [f : (__tl_dyn-array u8) (pie-image)]
    [g : (__tl_dyn-array u8) (pie-image)]
    [h : (__tl_dyn-array u8) (pie-image)]
    [i : (__tl_dyn-array u8) (pie-image)]
    [j : (__tl_dyn-array u8) (pie-image)]
    [k : (__tl_dyn-array u8) (pie-image)]
    [l : (__tl_dyn-array u8) (pie-image)]
    [m : (__tl_dyn-array u8) (pie-image)]
    [pie : (__tl_dyn-array u8) (pie-image)]
    [libm : v.Policy (pie-policy true)]
    [only : v.Policy (pie-policy true)]
    (phdr-set! (&mut a) 5 0 0)
    (pie-rejects (& a) (DynamicMissing) "no PT_DYNAMIC")
    (dyn! (&mut b) 12 21 0)
    (pie-rejects (& b) (DynamicMalformed) "no DT_NULL")
    ;; Hidden non-NULL data after the terminator.
    (dyn! (&mut c) 11 0 0)
    (dyn! (&mut c) 12 21 0)
    (pie-rejects (& c) (DynamicMalformed) "entry after DT_NULL")
    (dyn! (&mut d) 11 5 768)
    (pie-rejects (& d) (DynamicMalformed) "duplicate DT_STRTAB")
    (dyn! (&mut e) 11 22 0)
    (pie-rejects (& e) (TextRel) "DT_TEXTREL")
    (dyn! (&mut f) 9 30 12)
    (pie-rejects (& f) (TextRel) "DF_TEXTREL")
    (dyn! (&mut g) 9 30 264)
    (pie-rejects (& g) (UnknownFlags) "unknown DT_FLAGS bit")
    (dyn! (&mut h) 9 30 0)
    (dyn! (&mut h) 10 1879048187 134217728)
    (pie-rejects (& h) (NowMismatch) "no NOW under a NOW policy")
    (dyn! (&mut i) 1 5 1048576)
    (pie-rejects (& i) (StringTableInvalid) "DT_STRTAB outside every load")
    (set! libm.needed (names "libm.so.6"))
    (rejects (& pie) (& libm) (NeededMismatch) "other DT_NEEDED")
    (set! only.interp "")
    (set! only.needed (__tl_make-array String 0))
    (rejects (& pie) (& only) (InterpMismatch) "TypeLisp-only: PT_INTERP")
    (rejects (& pie) (& only) (NeededMismatch) "TypeLisp-only: DT_NEEDED")
    (dyn! (&mut j) 11 15 11)
    (pie-rejects (& j) (RpathPresent) "DT_RPATH")
    (dyn! (&mut k) 11 36 0)
    (pie-rejects (& k) (RelrUnsupported) "DT_RELR")
    (dyn! (&mut l) 5 9 16)
    (pie-rejects (& l) (RelocTableMalformed) "DT_RELAENT 16")
    ;; .dynamic pointing at a zero-fill page is not initialized bytes.
    (phdr-set! (&mut m) 4 32 4096)
    (dyn! (&mut m) 1 5 16384)
    (pie-rejects (& m) (StringTableInvalid) "DT_STRTAB in zero-fill")))

(test
  relocation-rejections
  (let
    [a : (__tl_dyn-array u8) (pie-image)]
    [b : (__tl_dyn-array u8) (pie-image)]
    [c : (__tl_dyn-array u8) (pie-image)]
    [d : (__tl_dyn-array u8) (pie-image)]
    [pie : v.Policy (pie-policy true)]
    [small : v.Limits (v.default-limits)]
    (le.set-u64! (&mut a) 1024 4096)
    (pie-rejects (& a) (RelocTargetNotWritable) "RELATIVE into text")
    ;; The 8-byte write straddles the end of the RW load.
    (le.set-u64! (&mut b) 1024 20476)
    (pie-rejects (& b) (RelocTargetNotWritable) "relocation width straddle")
    (le.set-u64! (&mut c) 1032 2)
    (pie-rejects (& c) (RelocTableMalformed) "unsupported PC32 relocation")
    (dyn! (&mut d) 8 20 17)
    (pie-rejects (& d) (RelocTableMalformed) "DT_PLTREL is not DT_RELA")
    (set! small.relocations 1)
    (let
      [report : v.Report (v.validate-limited (& (pie-image)) (& pie) small)]
      (test.assert-true
        (v.has? (& report) (TooManyRelocations))
        "relocation cap"))))

(test
  section-rejections
  (let
    [a : (__tl_dyn-array u8) (static-image)]
    [b : (__tl_dyn-array u8) (static-image)]
    [c : (__tl_dyn-array u8) (static-image)]
    [d : (__tl_dyn-array u8) (static-image)]
    (shdr-set! (&mut a) 2 24 65536)
    (static-rejects (& a) (SectionOutsideFile) "section bytes past EOF")
    (shdr-set! (&mut b) 4 24 4096)
    (static-rejects (& b) (SectionOverlap) ".shstrtab over .text")
    (shdr-set! (&mut c) 1 16 5242880)
    (static-rejects (& c) (SectionOutsideLoad) ".text outside its load")
    (shdr-set! (&mut d) 2 4 6)
    (static-rejects
      (& d)
      (DynamicSectionMismatch)
      ".dynamic without PT_DYNAMIC")))

(test
  independent-failures-are-all-reported-and-capped
  (let
    [image : (__tl_dyn-array u8) (static-image)]
    [policy : v.Policy (pie-policy true)]
    [report : v.Report (v.validate (& image) (& policy))]
    [many : (__tl_dyn-array u8) (pie-image)]
    (test.assert-true (> report.count 2) "independent failures reported")
    (test.assert-true (v.has? (& report) (TypeMismatch)) "file header failure")
    (test.assert-true (v.has? (& report) (DynamicMissing)) "dynamic failure")
    (test.assert-false (v.accepted? (& report)) "rejected")
    ;; 100 unsupported relocations: 64 diagnostics, then truncation.
    (dyn! (&mut many) 4 8 2400)
    (for [k (iterator.range 0 100)]
      (le.set-u64! (&mut many) (+ 1032 (* k 24)) 2))
    (let
      [capped : v.Report (v.validate (& many) (& policy))]
      (test.assert-i64-eq capped.count v.max-diagnostics "diagnostic cap")
      (test.assert-true capped.truncated "truncation is reported")
      (test.assert-false (v.accepted? (& capped)) "truncated is rejected"))))

(define (copy-prefix [data : (& (__tl_dyn-array u8))] [size : i64]) : (__tl_dyn-array
    u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 size)]
    (for [i (iterator.range 0 size)]
      (set! (array-ref out i) (array-ref data i)))
    out))

(test
  hostile-bytes-never-escape-the-bounds
  (let
    [policy : v.Policy (pie-policy false)]
    [n : i64 (array-length gcc-pie)]
    ;; Every truncation loses the section table at the end of the file.
    (for [k (iterator.range 0 (/ n 61))]
      (let
        [prefix : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) (* k 61))]
        [report : v.Report (v.validate (& prefix) (& policy))]
        (test.assert-false (v.accepted? (& report)) "truncated image")))
    ;; Saturate each header, program-header and early table byte in turn.
    (for [at (iterator.range 0 1536)]
      (let
        [image : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
        (set-u8! (&mut image) at 255)
        (let
          [_report : v.Report (v.validate (& image) (& policy))]
          unit)))))

(test
  shared-page-flags-section-flags-lazy-slots-and-needed-names
  (let
    [a : (__tl_dyn-array u8) (static-image)]
    [b : (__tl_dyn-array u8) (static-image)]
    [lazy : (__tl_dyn-array u8) (pie-image)]
    [c : (__tl_dyn-array u8) (pie-image)]
    [no-now : v.Policy (pie-policy false)]
    ;; R/RX/R with one delta: RX ends mid-page and a read-only load maps the
    ;; same page later, so the tail of .text would lose PF_X.
    (phdr-set! (&mut a) 2 32 2048)
    (phdr-set! (&mut a) 2 40 2048)
    (phdr! (&mut a) 3 1 4 6144 4200448 2048 2048 4096)
    (shdr! (&mut a) 2 1 2 4200448 6144 256)
    (shdr! (&mut a) 3 1 2 4200704 6400 256)
    (static-rejects (& a) (ContradictoryMapping) "page shared by RX and R")
    ;; .bss (SHF_WRITE) placed in the read-only load.
    (shdr-set! (&mut b) 3 16 4196352)
    (static-rejects (& b) (SectionOutsideLoad) "writable section in R load")
    ;; Lazy binding writes PLT slots after RELRO is protected.
    (dyn! (&mut lazy) 9 30 0)
    (dyn! (&mut lazy) 10 1879048187 134217728)
    (le.set-u64! (&mut lazy) 1056 16640)
    (accepts (& lazy) (& no-now) "lazy PLT slot after RELRO")
    (le.set-u64! (&mut lazy) 1056 14344)
    (rejects
      (& lazy)
      (& no-now)
      (LazySlotReadOnly)
      "lazy PLT slot inside RELRO")
    ;; The DT_NEEDED name must end exactly at the policy name's length.
    (set-u8! (&mut c) 778 120)
    (pie-rejects (& c) (NeededMismatch) "DT_NEEDED longer than the name")))

;; The index of the first program header of `kind`, or -1.
(define (header-index [image : (& (__tl_dyn-array u8))] [kind : i64]) : i64
  (let
    [phoff : i64 (le.read-u64 image 32)]
    (for [i (iterator.range 0 (le.read-u16 image 56))]
      (when (= (le.read-u32 image (+ phoff (* i 56))) kind) (return i)))
    -1))

(define (header-at [image : (& (__tl_dyn-array u8))] [i : i64] [field : i64]) : i64
  (+ (+ (le.read-u64 image 32) (* i 56)) field))

;; #11280: a dynamically linked image's unwind tables are found through a
;; read-only PT_GNU_EH_FRAME over a well-formed, sorted .eh_frame_hdr, and its
;; PT_TLS is aligned. GNU ld's own images (with PT_TLS in the DSO) pass.
(test
  eh-frame-header-and-tls-segments
  (let
    [lazy : v.Policy (pie-policy false)]
    [n : i64 (array-length gcc-pie)]
    [eh : i64 (header-index (& gcc-pie) 1685382480)]
    [hdr : i64 (le.read-u64 (& gcc-pie) (header-at (& gcc-pie) eh 8))]
    [missing : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
    [version : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
    [unsorted : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
    [short : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
    [writable : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
    [tls : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
    [odd : (__tl_dyn-array u8) (copy-prefix (& gcc-pie) n)]
    (test.assert-true (>= eh 0) "gcc -pie has PT_GNU_EH_FRAME")
    (test.assert-i64-eq
      (le.read-u32 (& gcc-pie) (+ hdr 8))
      3
      "three FDEs in the search table")
    ;; Without the header the unwinder cannot find .eh_frame.
    (le.set-u32! (&mut missing) (header-at (& missing) eh 0) 0)
    (rejects (& missing) (& lazy) (EhFrameHdrMissing) "no PT_GNU_EH_FRAME")
    (set-u8! (&mut version) hdr 2)
    (rejects (& version) (& lazy) (EhFrameHdrMalformed) "header version 2")
    ;; Swap the first two table rows: the binary search would miss.
    (for [k (iterator.range 0 8)]
      (set-u8!
        (&mut unsorted)
        (+ hdr (+ 12 k))
        (cast (array-ref gcc-pie (+ hdr (+ 20 k))) : i64))
      (set-u8!
        (&mut unsorted)
        (+ hdr (+ 20 k))
        (cast (array-ref gcc-pie (+ hdr (+ 12 k))) : i64)))
    (rejects (& unsorted) (& lazy) (EhFrameHdrMalformed) "unsorted table")
    (le.set-u32! (&mut short) (+ hdr 8) 4)
    (rejects (& short) (& lazy) (EhFrameHdrMalformed) "table past the segment")
    ;; The read-only load holding the header made writable.
    (le.set-u32! (&mut writable) (header-at (& writable) 4 4) 6)
    (rejects
      (& writable)
      (& lazy)
      (EhFrameHdrPlacement)
      "header in writable memory")
    ;; PT_GNU_EH_FRAME (vaddr 0x200c) retyped as PT_TLS of a larger alignment.
    (le.set-u32! (&mut tls) (header-at (& tls) eh 0) 7)
    (le.set-u64! (&mut tls) (header-at (& tls) eh 48) 16)
    (rejects (& tls) (& lazy) (TlsMisaligned) "PT_TLS address misaligned")
    (le.set-u32! (&mut odd) (header-at (& odd) eh 0) 7)
    (le.set-u64! (&mut odd) (header-at (& odd) eh 48) 12)
    (rejects
      (& odd)
      (& lazy)
      (TlsMisaligned)
      "PT_TLS alignment not a power of 2")))