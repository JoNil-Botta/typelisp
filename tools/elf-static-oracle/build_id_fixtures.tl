;; Synthetic final images exercise the identity contract without a linker.
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_build_id_replay as replay)
(import linker_elf_static as linker)
(import linker_static_graph as graph)
(import native_link_manifest_types as native)
(import stdlib.byte_buf)
(import stdlib.byte_le as le)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)

(define section-table : i64
  192)
(define name-table : i64
  448)
(define names-size : i64
  36)

(define (write-name!
  [image : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [name : (& str)]) : unit
  (for [i (iterator.range 0 (string-length name))]
    (set!
      (array-ref image (+ name-table (+ at i)))
      (cast (string.char-at name i) : u8))))

(define (fixture [kind : i64] [note : i64] [size : i64]) : (__tl_dyn-array u8)
  (let
    [image : (__tl_dyn-array u8) (__tl_make-array u8 size)]
    [address : i64
      (if (= kind 1)
        0
        (+ 4194304 note))]
    (le.set-u64! (&mut image) 0 282584257676671)
    (le.set-u16! (&mut image) 16 kind)
    (le.set-u16! (&mut image) 18 62)
    (le.set-u32! (&mut image) 20 1)
    (le.set-u64! (&mut image) 40 section-table)
    (le.set-u16! (&mut image) 52 64)
    (le.set-u16! (&mut image) 58 64)
    (le.set-u16! (&mut image) 60 4)
    (le.set-u16! (&mut image) 62 2)
    (unless
      (= kind 1)
      (le.set-u64! (&mut image) 32 64)
      (le.set-u16! (&mut image) 54 56)
      (le.set-u16! (&mut image) 56 2)
      (le.set-u32! (&mut image) 64 4)
      (le.set-u32! (&mut image) 68 4)
      (le.set-u64! (&mut image) 72 note)
      (le.set-u64! (&mut image) 80 address)
      (le.set-u64! (&mut image) 88 address)
      (le.set-u64! (&mut image) 96 48)
      (le.set-u64! (&mut image) 104 48)
      (le.set-u64! (&mut image) 112 4))
    (le.set-u32! (&mut image) 256 1)
    (le.set-u32! (&mut image) 260 7)
    (le.set-u64! (&mut image) 264 2)
    (le.set-u64! (&mut image) 272 address)
    (le.set-u64! (&mut image) 280 note)
    (le.set-u64! (&mut image) 288 48)
    (le.set-u64! (&mut image) 304 4)
    (le.set-u32! (&mut image) 320 20)
    (le.set-u32! (&mut image) 324 3)
    (le.set-u64! (&mut image) 344 name-table)
    (le.set-u64! (&mut image) 352 names-size)
    (le.set-u64! (&mut image) 368 1)
    (le.set-u32! (&mut image) 384 30)
    (le.set-u32! (&mut image) 388 1)
    (le.set-u64! (&mut image) 408 (- note 8))
    (le.set-u64! (&mut image) 416 8)
    (le.set-u64! (&mut image) 432 1)
    (write-name! (&mut image) 1 (& build_id.note-name))
    (write-name! (&mut image) 20 ".shstrtab")
    (write-name! (&mut image) 30 ".data")
    (build_id.write-note! (&mut image) note)
    image))

(define (policy-number [policy : build_id.Policy]) : i64
  (match policy
    [(build_id.Required kind) kind]
    [(build_id.Off) 0]
    [(build_id.Unsupported) -1]))

(define (policy-cases) : graph.Status
  (let
    [cases : (Array (Tuple native.NativeOutputKind i64) 9)
      (array
        (tuple (native.Relocatable) 1)
        (tuple (native.FreestandingStaticExecutable) 2)
        (tuple (native.StaticExecutable) 2)
        (tuple (native.StaticPieExecutable) 3)
        (tuple (native.PieExecutable) 3)
        (tuple (native.ElfSharedObject) 3)
        (tuple (native.StaticArchive) -1)
        (tuple (native.PeDll) -1)
        (tuple (native.MicrosoftImportLibrary) -1))]
    (for [row (iterator.range 0 9)]
      (let
        [kind (tuple-ref (array-ref cases row) 0)]
        [expected (tuple-ref (array-ref cases row) 1)]
        (unless
          (and
            (=
              expected
              (policy-number
                (build_id.select-policy
                  (native.LinuxX86_64)
                  (build_id.FinalLink kind)
                  (& (native.ContentBuildId)))))
            (=
              -1
              (policy-number
                (build_id.select-policy
                  (native.LinuxX86_64)
                  (build_id.FinalLink kind)
                  (& (native.NoBuildId)))))
            (=
              -1
              (policy-number
                (build_id.select-policy
                  (native.LinuxX86_64)
                  (build_id.FinalLink kind)
                  (& (native.ExplicitBuildId "abc")))))
            (=
              -1
              (policy-number
                (build_id.select-policy
                  (native.WindowsX86_64)
                  (build_id.FinalLink kind)
                  (& (native.ContentBuildId))))))
          (return (Err "unexpected final ELF build ID policy")))))
    (let
      [kinds : (Array build_id.Artifact 3)
        (array
          (build_id.DirectObject)
          (build_id.ArchiveContainer)
          (build_id.Unclassified))]
      (for [i (iterator.range 0 3)]
        (unless
          (and
            (=
              (ann
                (if (= i 2)
                  -1
                  0)
                : i64)
              (policy-number
                (build_id.select-policy
                  (native.LinuxX86_64)
                  (array-ref kinds i)
                  (& (native.NoBuildId)))))
            (=
              -1
              (policy-number
                (build_id.select-policy
                  (native.LinuxX86_64)
                  (array-ref kinds i)
                  (& (native.ContentBuildId))))))
          (return (Err "unexpected direct ELF build ID policy")))))
    (Ok)))

(define (rejects? [result : graph.Status] [expected : (& str)]) : bool
  (match result
    [(Err msg) (string.eq (& msg) expected)]
    [(Ok) false]))

(define (check-bad-images [m : (& bytes)] [p : (& bytes)]) : graph.Status
  (let
    [note : i64 512]
    [image : (__tl_dyn-array u8) (fixture 2 note 560)]
    [exec-policy : build_id.Policy (build_id.Required 2)]
    [bad : (Array (Tuple i64 i64 i64) 48)
      (array
        (tuple 0 1 0)
        (tuple 4 1 1)
        (tuple 5 1 2)
        (tuple 6 1 0)
        (tuple 7 1 9)
        (tuple 8 1 1)
        (tuple 16 2 4)
        (tuple 18 2 3)
        (tuple 20 4 0)
        (tuple 52 2 63)
        (tuple 32 8 -1)
        (tuple 32 8 192)
        (tuple 32 8 65)
        (tuple 32 8 560)
        (tuple 54 2 55)
        (tuple 56 2 0)
        (tuple 56 2 257)
        (tuple 40 8 -1)
        (tuple 40 8 193)
        (tuple 40 8 552)
        (tuple 58 2 63)
        (tuple 60 2 0)
        (tuple 60 2 5)
        (tuple 60 2 4097)
        (tuple 62 2 0)
        (tuple 62 2 4)
        (tuple 324 4 1)
        (tuple 344 8 192)
        (tuple 344 8 64)
        (tuple 352 8 0)
        (tuple 352 8 -1)
        (tuple 352 8 1048577)
        (tuple 448 1 1)
        (tuple 483 1 1)
        (tuple 384 4 4294967295)
        (tuple 256 4 0)
        (tuple 260 4 1)
        (tuple 264 8 0)
        (tuple 280 8 513)
        (tuple 280 8 516)
        (tuple 280 8 192)
        (tuple 280 8 -1)
        (tuple 272 8 1)
        (tuple 288 8 47)
        (tuple 288 8 49)
        (tuple 304 8 8)
        (tuple 408 8 512)
        (tuple 408 8 -1))]
    (for [i (iterator.range 0 (array-length (& bad)))]
      (let
        [at (tuple-ref (array-ref bad i) 0)]
        [width (tuple-ref (array-ref bad i) 1)]
        [value (tuple-ref (array-ref bad i) 2)]
        [saved : i64 (le.read-u64 (& image) at)]
        (for [j (iterator.range 0 width)]
          (set! (array-ref image (+ at j)) (le.byte-le-byte value (* 8 j))))
        (match (build_id.verify-semantic (& image) exec-policy m p)
          [(Ok) (return (Err "malformed ELF accepted"))]
          [(Err reason)
            (when
              (string.eq (& reason) "GNU build ID digest mismatch")
              (return (Err "malformed ELF reached the hash comparison")))])
        (le.set-u64! (&mut image) at saved)))
    (let
      [fields : (Array i64 12)
        (array 64 68 72 80 88 96 104 112 512 516 520 524)]
      (for [i (iterator.range 0 (array-length (& fields)))]
        (let
          [at (array-ref fields i)]
          [saved : i64 (le.read-u32 (& image) at)]
          (le.set-u32! (&mut image) at (+ saved 1))
          (match (build_id.seal-semantic! (&mut image) exec-policy m p)
            [(Ok) (return (Err "sealed malformed GNU build ID reference"))]
            [(Err _) unit])
          (le.set-u32! (&mut image) at saved))))
    ;; Duplicate the references without duplicating the underlying bytes.
    (for [i (iterator.range 0 56)]
      (set! (array-ref image (+ 120 i)) (array-ref image (+ 64 i))))
    (unless
      (rejects?
        (build_id.verify-semantic (& image) exec-policy m p)
        "invalid or duplicate GNU build ID segment")
      (return (Err "duplicate note segment accepted")))
    (for [i (iterator.range 0 64)]
      (set! (array-ref image (+ 384 i)) (array-ref image (+ 256 i))))
    (unless
      (rejects?
        (build_id.verify-semantic (& image) exec-policy m p)
        "invalid or duplicate GNU build ID section")
      (return (Err "duplicate note section accepted")))
    (let
      [rel : (__tl_dyn-array u8) (fixture 1 516 564)]
      (try (build_id.seal-semantic! (&mut rel) (build_id.Required 1) m p))
      (try (build_id.verify-semantic (& rel) (build_id.Required 1) m p))
      (unless
        (rejects?
          (build_id.verify-semantic (& rel) (build_id.Required 2) m p)
          "unsupported build ID ELF header")
        (return (Err "partial-link image accepted as executable")))
      (le.set-u64! (&mut rel) 32 64)
      (unless
        (rejects?
          (build_id.verify-semantic (& rel) (build_id.Required 1) m p)
          "invalid build ID header tables")
        (return (Err "partial-link image accepted a program table"))))
    (Ok)))

(define (check-bounds [m : (& bytes)] [p : (& bytes)]) : graph.Status
  (let
    [image : (__tl_dyn-array u8) (__tl_make-array u8 1)]
    [cursor : build_id.Cursor (build_id.Cursor 0 (__tl_make-array u8 0))]
    [spans : (Array (Tuple i64 i64) 5)
      (array
        (tuple -1 1)
        (tuple 0 -1)
        (tuple 1 1)
        (tuple 2 0)
        (tuple 1 9223372036854775807))]
    (for [span spans]
      (let
        [start (tuple-ref span 0)]
        [count (tuple-ref span 1)]
        (match (build_id.read-frozen-range (& image) (&mut cursor) start count)
          [(Err (build_id.ImageFailure _)) unit]
          [_ (return (Err "invalid frozen range accepted"))])))
    (match (build_id.read-frozen-range (& image) (&mut cursor) 1 0)
      [(Ok data)
        (unless (= (array-length data) 0) (return (Err "nonempty end range")))]
      [_ (return (Err "empty range at image end rejected"))]))
  (for [size (iterator.range 0 64)]
    (let
      [image : (__tl_dyn-array u8) (__tl_make-array u8 size)]
      (unless
        (rejects?
          (build_id.verify-semantic (& image) (build_id.Required 1) m p)
          "invalid build ID image size")
        (return (Err "short ELF header accepted")))))
  (let
    [image : (__tl_dyn-array u8) (fixture 1 512 559)]
    (unless
      (rejects?
        (build_id.verify-semantic (& image) (build_id.Required 1) m p)
        "invalid GNU build ID section range")
      (return (Err "truncated note accepted"))))
  (let
    [image : (__tl_dyn-array u8) (fixture 1 512 560)]
    (for [policy
      (array (build_id.Off) (build_id.Unsupported) (build_id.Required 4))]
      (match (build_id.seal-semantic! (&mut image) policy m p)
        [(Ok) (return (Err "sealed an image under an invalid build ID policy"))]
        [(Err _) unit]))
    (try (build_id.seal-semantic! (&mut image) (build_id.Required 1) m p)))
  (let
    [padding : i64 2097152]
    [image : (__tl_dyn-array u8) (fixture 1 (+ padding 512) (+ padding 560))]
    (le.set-u64! (&mut image) 352 (+ names-size padding))
    (for [i (iterator.range 1 names-size)]
      (set!
        (array-ref image (+ name-table (+ padding i)))
        (array-ref image (+ name-table i))))
    (for [at (array (cast 256 : i64) 320 384)]
      (le.set-u32! (&mut image) at (+ padding (le.read-u32 (& image) at))))
    (try (build_id.seal-semantic! (&mut image) (build_id.Required 1) m p))
    (try (build_id.verify-semantic (& image) (build_id.Required 1) m p)))
  (Ok))

(define (check-all-bytes [m : (& bytes)] [p : (& bytes)]) : graph.Status
  (let
    [note : i64 512]
    [policy : build_id.Policy (build_id.Required 1)]
    [image : (__tl_dyn-array u8) (fixture 1 note 560)]
    (try (build_id.seal-semantic! (&mut image) policy m p))
    (try (build_id.verify-semantic (& image) policy m p))
    (for [i (iterator.range 0 (array-length (& image)))]
      (let
        [old : u8 (array-ref image i)]
        (set! (array-ref image i) (bit-xor old (cast 1 : u8)))
        (match (build_id.verify-semantic (& image) policy m p)
          [(Ok) (return (Err "mutating an image byte preserved verification"))]
          [(Err _) unit])
        (set! (array-ref image i) old)))
    (Ok)))

(define (check-frame-bytes
  [image : (& (__tl_dyn-array u8))]
  [frame : (&mut byte_buf.ByteBuf)]
  [other : (& bytes)]
  [manifest? : bool]) : graph.Status
  (for [i (iterator.range 0 (byte_buf.len frame))]
    (let
      [saved : u8 (byte_buf.bytes-mut-ref (byte_buf.as-mut-bytes frame) i)]
      (byte_buf.bytes-set!
        (byte_buf.as-mut-bytes frame)
        i
        (bit-xor saved (cast 1 : u8)))
      (let
        [policy : build_id.Policy (build_id.Required 1)]
        [result
          (if manifest?
            (build_id.verify-semantic
              image
              policy
              (byte_buf.as-bytes frame)
              other)
            (build_id.verify-semantic
              image
              policy
              other
              (byte_buf.as-bytes frame)))]
        (unless
          (rejects? result "GNU build ID digest mismatch")
          (return
            (Err "mutating a canonical frame byte preserved verification"))))
      (byte_buf.bytes-set! (byte_buf.as-mut-bytes frame) i saved)))
  (Ok))

(define (check-semantic-bytes
  [manifest : byte_buf.ByteBuf]
  [profile : byte_buf.ByteBuf]) : graph.Status
  (let
    [image : (__tl_dyn-array u8) (fixture 1 512 560)]
    (try
      (build_id.seal-semantic!
        (&mut image)
        (build_id.Required 1)
        (byte_buf.as-bytes (& manifest))
        (byte_buf.as-bytes (& profile))))
    (try
      (check-frame-bytes
        (& image)
        (&mut manifest)
        (byte_buf.as-bytes (& profile))
        true))
    (check-frame-bytes
      (& image)
      (&mut profile)
      (byte_buf.as-bytes (& manifest))
      false)))

(define (source-failure? [result : build_id.Verification]) : bool
  (match result
    [(Err (build_id.SourceFailure _)) true]
    [_ false]))

(define (check-source-errors
  [size : i64]
  [policy : build_id.Policy]
  [m : (& bytes)]
  [p : (& bytes)]
  [reset : (-> bool)]
  [read : (-> (&mut (__tl_dyn-array u8)) i64 i64 i64)]) : graph.Status
  (let
    [short
      (replay.verify-source
        (& (replay.Sequential (replay.ReplayStream (+ size 1) reset read)))
        policy
        m
        p)]
    [long
      (replay.verify-source
        (& (replay.Sequential (replay.ReplayStream (- size 1) reset read)))
        policy
        m
        p)]
    [broken
      (replay.verify-source
        (&
          (replay.Sequential
            (replay.ReplayStream
              size
              (lambda () : bool
                false)
              read)))
        policy
        m
        p)]
    [overread
      (replay.verify-source
        (&
          (replay.Sequential
            (replay.ReplayStream
              size
              reset
              (lambda ([_dst : (&mut (__tl_dyn-array u8))]
                [_start : i64]
                [count : i64]) : i64
                (+ count 1)))))
        policy
        m
        p)]
    (if (and
      (source-failure? short)
      (source-failure? long)
      (source-failure? broken)
      (source-failure? overread))
      (Ok)
      (Err "replay failure was not classified as a source error"))))

;; Test the storage-independent contract with a sequential descriptor and
;; deliberately short reads. The fixture file is retained for every replay.
(define (check-stream
  [path : (& str)]
  [size : i64]
  [policy : build_id.Policy]
  [m : (& bytes)]
  [p : (& bytes)]
  [check-source-errors? : bool]) : graph.Status
  (let
    [fd : i64
      (unsafe
        (io.platform-open (io.array-const-ptr (io.c-string path)) 0 0))]
    (when (< fd 0) (return (Err "cannot open build ID replay fixture")))
    (let
      [reset
        (lambda () : bool
          (=
            0
            (unsafe
              (io.platform-lseek fd 0 0))))]
      [read
        (lambda ([dst : (&mut (__tl_dyn-array u8))] [start : i64] [count : i64]) : i64
          (unsafe
            (io.platform-read
              fd
              (ptr-offset
                (ptr-cast (__tl_array-data (deref dst)) : (MutPtr u8))
                start)
              (math.i64-min count 37))))]
      [valid
        (replay.verify-source
          (& (replay.Sequential (replay.ReplayStream size reset read)))
          policy
          m
          p)]
      [status : graph.Status
        (match valid
          [(Err reason) (Err (build_id.failure-message (& reason)))]
          [(Ok)
            (if check-source-errors?
              (check-source-errors size policy m p reset read)
              (Ok))])]
      (unsafe
        (io.platform-close fd))
      status)))

(define (run [directory : (& str)]) : graph.Status
  (let
    [manifest (byte_buf.str-as-bytes "ABC")]
    [profile (byte_buf.str-as-bytes "DE")]
    [note : i64 (- build_id.chunk-size 24)]
    [size : i64 (+ note 56)]
    (try (policy-cases))
    (try (check-bounds manifest profile))
    (try (check-bad-images manifest profile))
    (try (check-all-bytes manifest profile))
    (for [kind (iterator.range 1 4)]
      (let
        [policy : build_id.Policy (build_id.Required kind)]
        [image : (__tl_dyn-array u8) (fixture kind note size)]
        [stem
          (cat.str-cat (string.copy directory) "/" (string.int->string kind))]
        [path (cat.str-cat (string.copy (& stem)) ".sealed")]
        [unsealed : byte_buf.ByteBuf
          (byte_buf.from-array (fixture kind note size))]
        (try
          (linker.publish
            (& (cat.str-cat stem ".zero"))
            (byte_buf.as-bytes (& unsealed))))
        (try (build_id.seal-semantic! (&mut image) policy manifest profile))
        (try (build_id.verify-semantic (& image) policy manifest profile))
        (let
          [sealed : byte_buf.ByteBuf (byte_buf.from-array image)]
          (try (linker.publish (& path) (byte_buf.as-bytes (& sealed))))
          (try (check-stream (& path) size policy manifest profile true)))))
    (Ok)))