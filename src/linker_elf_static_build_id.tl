;; Semantic build identity for final Linux x86-64 ELF images.
(import native_link_manifest_types as native)
(import linker_static_graph as graph)
(import stdlib.byte_buf)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.crypto_sha256 as sha)
(import stdlib.comptime)
(import stdlib.iterator)
(import stdlib.string)
(cfg test (import stdlib.test))

(define note-name : String
  ".note.gnu.build-id")
(define note-size : i64
  48)
(define note-alignment : i64
  4)
(define descriptor-size : i64
  32)
(define transcript-domain : String
  "typelisp-elf-build-id")
(define transcript-version : i64
  1)
(define max-image : i64
  268435456)
(define max-semantic-bytes : i64
  33554432)

(defenum Artifact
  (FinalLink native.NativeOutputKind)
  (DirectObject)
  (ArchiveContainer)
  (Unclassified))

(defenum Policy
  (Required i64)
  (Off)
  (Unsupported))

(define (select-policy
  [target : native.NativeTarget]
  [artifact : Artifact]
  [requested : (& native.BuildIdPolicy)]) : Policy
  (match target
    [(native.WindowsX86_64) (Unsupported)]
    [(native.LinuxX86_64)
      (match artifact
        [(FinalLink output)
          (match requested
            [(native.ContentBuildId)
              (match output
                [(native.Relocatable) (Required 1)]
                [(or (native.FreestandingStaticExecutable)
                     (native.StaticExecutable))
                  (Required 2)]
                [(or (native.StaticPieExecutable) (native.PieExecutable)
                     (native.ElfSharedObject))
                  (Required 3)]
                [_ (Unsupported)])]
            [_ (Unsupported)])]
        [(or (DirectObject) (ArchiveContainer))
          (match requested
            [(native.NoBuildId) (Off)]
            [_ (Unsupported)])]
        [(Unclassified) (Unsupported)])]))

(defenum Failure
  (SourceFailure String)
  (ImageFailure String))

(defenum Verification
  (Ok)
  (Err Failure))

(defenum CountResult
  (Ok i64)
  (Err Failure))

(defenum RangeResult
  (Ok (__tl_dyn-array u8))
  (Err Failure))

(defstruct Descriptor
  (offset i64)
  (bytes (__tl_dyn-array u8)))

(defenum DescriptorResult
  (Ok Descriptor)
  (Err Failure))

(defstruct Cursor
  (offset i64)
  (chunk (__tl_dyn-array u8)))

(define chunk-size : i64
  65536)
(define max-section-headers : i64
  4096)
(define max-program-headers : i64
  256)

(define (read-frozen-range
  [image : (& (__tl_dyn-array u8))]
  [_cursor : (&mut Cursor)]
  [start : i64]
  [count : i64]) : RangeResult
  (unless
    (reader.range-present? (array-length image) start count)
    (return (Err (ImageFailure "invalid frozen build ID image range"))))
  (let
    [data : (__tl_dyn-array u8) (__tl_make-array u8 count)]
    (unsafe
      (string.string-runtime-copy-bytes!
        (ptr-cast (__tl_array-data data) : (MutPtr u8))
        (ptr-offset (ptr-cast (__tl_array-data (deref image)) : (Ptr u8)) start)
        count))
    (Ok data)))

(defenum DigestResult
  (Ok sha.Sha256Digest)
  (Err String))

(define (write-note! [image : (&mut (__tl_dyn-array u8))] [note : i64]) : unit
  (le.set-u32! image note 4)
  (le.set-u32! image (+ note 4) descriptor-size)
  (le.set-u32! image (+ note 8) 3)
  (le.set-u32! image (+ note 12) 5590599))

(define (note-name? [image : (& (__tl_dyn-array u8))] [start : i64] [end : i64]) : bool
  (let
    [size : i64 (string-length (& note-name))]
    (unless (reader.range-present? end start (+ size 1)) (return false))
    (for [i (iterator.range 0 size)]
      (unless
        (=
          (le.byte-le-at image (+ start i))
          (cast (string.char-at (& note-name) i) : i64))
        (return false)))
    (= (le.byte-le-at image (+ start size)) 0)))

(define (disjoint? [a : i64] [size-a : i64] [b : i64] [size-b : i64]) : bool
  ;; Callers prove both ranges fit the image before comparing endpoints.
  (or (= size-a 0) (= size-b 0) (<= (+ a size-a) b) (<= (+ b size-b) a)))

;; The complete name table is already addressable in frozen memory.
(define (read-frozen-name
  [image : (& (__tl_dyn-array u8))]
  [_cursor : (&mut Cursor)]
  [sections : (& (__tl_dyn-array u8))]
  [sh-count : i64]
  [str-offset : i64]
  [str-size : i64]) : CountResult
  (let
    [end : i64 (+ str-offset str-size)]
    [named : i64 -1]
    (unless
      (and
        (= (le.byte-le-at image str-offset) 0)
        (= (le.byte-le-at image (- end 1)) 0))
      (return (Err (ImageFailure "invalid build ID section names"))))
    (for [i (iterator.range 1 sh-count)]
      (let
        [position : i64 (le.read-u32 sections (* i 64))]
        (when
          (>= position str-size)
          (return (Err (ImageFailure "invalid build ID section name offset"))))
        (when
          (and (> position 0) (note-name? image (+ str-offset position) end))
          (when
            (>= named 0)
            (return
              (Err (ImageFailure "invalid or duplicate GNU build ID section"))))
          (set! named position))))
    (Ok named)))

;; Specialize just the checked range reads so the compiler's arena-scoped
;; writer can call the same decoder without acquiring stream callback effects.
(defmacro (define-locator
  [name : comptime.Expr]
  [source-type : type]
  [read-range : comptime.Expr]
  [read-name : comptime.Expr]) : Decls
  `(define (,name
    [source : (& ,source-type)]
    [cursor : (&mut Cursor)]
    [n : i64]
    [elf-type : i64]) : DescriptorResult
    (let
      [header (try (,read-range source cursor 0 64))]
      (unless
        (and
          ;; ELF magic, ELF64, little endian, current EI_VERSION.
          (=
            (bit-and (le.read-u64 (& header) 0) 72057594037927935)
            282584257676671)
          (or
            (= (le.byte-le-at (& header) 7) 0)
            (= (le.byte-le-at (& header) 7) 3))
          (= (le.byte-le-at (& header) 8) 0)
          (= (le.read-u16 (& header) 16) elf-type)
          (= (le.read-u16 (& header) 18) 62)
          (= (le.read-u32 (& header) 20) 1)
          (= (le.read-u16 (& header) 52) 64)
          (= (le.read-u16 (& header) 58) 64))
        (return
          (DescriptorResult.Err
            (Failure.ImageFailure "unsupported build ID ELF header"))))
      (let
        [ph : i64 (le.read-u64 (& header) 32)]
        [ph-count : i64 (le.read-u16 (& header) 56)]
        [ph-entry : i64 (le.read-u16 (& header) 54)]
        [sh : i64 (le.read-u64 (& header) 40)]
        [sh-count : i64 (le.read-u16 (& header) 60)]
        [str-index : i64 (le.read-u16 (& header) 62)]
        [ph-size : i64 (* ph-count 56)]
        [sh-size : i64 (* sh-count 64)]
        (unless
          (and
            (if (= elf-type 1)
              (and (= ph 0) (= ph-count 0) (= ph-entry 0))
              (and
                (> ph-count 0)
                (<= ph-count max-program-headers)
                (= ph-entry 56)
                (>= ph 64)
                (= (% ph 8) 0)
                (reader.range-present? n ph ph-size)))
            (> str-index 0)
            (< str-index sh-count)
            (<= sh-count max-section-headers)
            (>= sh 64)
            (= (% sh 8) 0)
            (reader.range-present? n sh sh-size)
            (disjoint? ph ph-size sh sh-size))
          (return
            (DescriptorResult.Err
              (Failure.ImageFailure "invalid build ID header tables"))))
        (let
          [sections (try (,read-range source cursor sh sh-size))]
          [str : i64 (* str-index 64)]
          [str-offset : i64 (le.read-u64 (& sections) (+ str 24))]
          [str-size : i64 (le.read-u64 (& sections) (+ str 32))]
          (unless
            (and
              (= (le.read-u32 (& sections) (+ str 4)) 3)
              (> str-size 0)
              (>= str-offset 64)
              (reader.range-present? n str-offset str-size)
              (disjoint? str-offset str-size ph ph-size)
              (disjoint? str-offset str-size sh sh-size)
              (= (le.read-u32 (& sections) 4) 0))
            (return
              (DescriptorResult.Err
                (Failure.ImageFailure "invalid build ID section names"))))
          (let
            [name-index : i64
              (try
                (,read-name
                  source
                  cursor
                  (& sections)
                  sh-count
                  str-offset
                  str-size))]
            [note : i64 -1]
            [address : i64 0]
            (for [i (iterator.range 1 sh-count)]
              (let
                [at : i64 (* i 64)]
                [name : i64 (le.read-u32 (& sections) at)]
                [kind : i64 (le.read-u32 (& sections) (+ at 4))]
                (let
                  [named : bool (= name name-index)]
                  (when
                    (or named (= kind 7))
                    (unless
                      (and
                        named
                        (= kind 7)
                        (< note 0)
                        (= (le.read-u64 (& sections) (+ at 8)) 2)
                        (= (le.read-u64 (& sections) (+ at 32)) note-size)
                        (= (le.read-u64 (& sections) (+ at 48)) note-alignment))
                      (return
                        (DescriptorResult.Err
                          (Failure.ImageFailure
                            "invalid or duplicate GNU build ID section"))))
                    (set! note (le.read-u64 (& sections) (+ at 24)))
                    (set! address (le.read-u64 (& sections) (+ at 16)))
                    (unless
                      (and
                        (>= note 64)
                        (= (% note note-alignment) 0)
                        (= (% address note-alignment) 0)
                        (or (!= elf-type 1) (= address 0))
                        (reader.range-present? n note note-size)
                        (disjoint? note note-size ph ph-size)
                        (disjoint? note note-size sh sh-size))
                      (return
                        (DescriptorResult.Err
                          (Failure.ImageFailure
                            "invalid GNU build ID section range"))))))))
            (when
              (< note 0)
              (return
                (DescriptorResult.Err
                  (Failure.ImageFailure "missing GNU build ID section"))))
            (for [i (iterator.range 1 sh-count)]
              (let
                [at : i64 (* i 64)]
                [kind : i64 (le.read-u32 (& sections) (+ at 4))]
                (unless
                  (or (= kind 7) (= kind 8))
                  (let
                    [offset : i64 (le.read-u64 (& sections) (+ at 24))]
                    [size : i64 (le.read-u64 (& sections) (+ at 32))]
                    (unless
                      (and
                        (reader.range-present? n offset size)
                        (disjoint? note note-size offset size))
                      (return
                        (DescriptorResult.Err
                          (Failure.ImageFailure
                            "invalid section range near GNU build ID"))))))))
            (unless
              (= elf-type 1)
              (let
                [segments (try (,read-range source cursor ph ph-size))]
                [notes : i64 0]
                (for [i (iterator.range 0 ph-count)]
                  (let
                    [at : i64 (* i 56)]
                    (when
                      (= (le.read-u32 (& segments) at) 4)
                      (unless
                        (and
                          (= notes 0)
                          (= (le.read-u32 (& segments) (+ at 4)) 4)
                          (= (le.read-u64 (& segments) (+ at 8)) note)
                          (= (le.read-u64 (& segments) (+ at 16)) address)
                          (= (le.read-u64 (& segments) (+ at 24)) address)
                          (= (le.read-u64 (& segments) (+ at 32)) note-size)
                          (= (le.read-u64 (& segments) (+ at 40)) note-size)
                          (=
                            (le.read-u64 (& segments) (+ at 48))
                            note-alignment))
                        (return
                          (DescriptorResult.Err
                            (Failure.ImageFailure
                              "invalid or duplicate GNU build ID segment"))))
                      (+= notes 1))))
                (unless
                  (= notes 1)
                  (return
                    (DescriptorResult.Err
                      (Failure.ImageFailure "missing GNU build ID segment"))))))
            (let
              [data (try (,read-range source cursor note note-size))]
              (unless
                (and
                  (= (le.read-u32 (& data) 0) 4)
                  (= (le.read-u32 (& data) 4) descriptor-size)
                  (= (le.read-u32 (& data) 8) 3)
                  (= (le.read-u32 (& data) 12) 5590599))
                (return
                  (DescriptorResult.Err
                    (Failure.ImageFailure "invalid GNU build ID note"))))
              (DescriptorResult.Ok (Descriptor (+ note 16) data)))))))))

(define-locator
  locate-frozen
  (__tl_dyn-array u8)
  read-frozen-range
  read-frozen-name)

(define (hash-status [result : sha.Sha256UpdateResult]) : graph.Status
  (match result
    [(Sha256UpdateOk) (Ok)]
    [(Sha256UpdateErr _) (Err "cannot hash ELF build ID transcript")]))

(define (hash-image!
  [state : (&mut sha.Sha256State)]
  [image : (& (__tl_dyn-array u8))]
  [descriptor : i64]) : graph.Status
  (let
    [size : i64 (array-length image)]
    (unless
      (and
        (<= size max-image)
        (reader.range-present? size descriptor descriptor-size))
      (return (Err "invalid build ID descriptor range")))
    (let
      [zeros : (Array u8 32) (make-array u8 32)]
      [after : i64 (+ descriptor descriptor-size)]
      (unsafe
        (let
          [bytes : (Ptr u8)
            (ptr-cast (__tl_array-data (deref image)) : (Ptr u8))]
          (try (hash-status (sha.update-from-pointer! state bytes descriptor)))
          (try
            (hash-status
              (sha.update-from-pointer!
                state
                (ptr-cast (ptr-addr-of zeros) : (Ptr u8))
                descriptor-size)))
          (hash-status
            (sha.update-from-pointer!
              state
              (ptr-offset bytes after)
              (- size after))))))))

(define (finish-digest! [state : (&mut sha.Sha256State)]) : DigestResult
  (match (sha.finalize! state)
    [(Sha256FinalizeErr _) (Err "cannot finalize ELF build ID")]
    [(Sha256FinalizeOk digest) (Ok digest)]))

(define (hash-u64le! [state : (&mut sha.Sha256State)] [value : i64]) : graph.Status
  (let
    [encoded : (Array u8 8) (make-array u8 8)]
    (for [i (iterator.range 0 8)]
      (set! (array-ref encoded i) (le.byte-le-byte value (* i 8))))
    (unsafe
      (hash-status
        (sha.update-from-pointer!
          state
          (ptr-cast (ptr-addr-of encoded) : (Ptr u8))
          8)))))

(define (hash-frame! [state : (&mut sha.Sha256State)] [payload : (& bytes)]) : graph.Status
  (try (hash-u64le! state (byte_buf.bytes-length payload)))
  (hash-status (sha.update! state payload)))

;; The validated native-link boundary owns the two canonical v1 document
;; frames. This layer only length-frames and hashes their exact bytes.
(define (begin-transcript!
  [state : (&mut sha.Sha256State)]
  [manifest : (& bytes)]
  [profile : (& bytes)]
  [image-size : i64]) : graph.Status
  (unless
    (and
      (<= (byte_buf.bytes-length manifest) max-semantic-bytes)
      (<= (byte_buf.bytes-length profile) max-semantic-bytes)
      (>= image-size 0)
      (<= image-size max-image))
    (return (Err "ELF build ID transcript exceeds capacity")))
  (try (hash-frame! state (byte_buf.str-as-bytes (& transcript-domain))))
  (try (hash-u64le! state transcript-version))
  (try (hash-frame! state manifest))
  (try (hash-frame! state profile))
  (hash-u64le! state image-size))

(define (semantic-digest
  [image : (& (__tl_dyn-array u8))]
  [descriptor : i64]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : DigestResult
  (let
    [state : sha.Sha256State (sha.new)]
    (try (begin-transcript! (&mut state) manifest profile (array-length image)))
    (try (hash-image! (&mut state) image descriptor))
    (finish-digest! (&mut state))))

(define (required-type [policy : Policy]) : CountResult
  (match policy
    [(Required value)
      (if (or (= value 1) (= value 2) (= value 3))
        (Ok value)
        (Err (ImageFailure "unsupported build ID ELF type")))]
    [_ (Err (ImageFailure "build ID policy does not require an ELF note"))]))

(define (verify-digest
  [image : (& (__tl_dyn-array u8))]
  [descriptor : i64]
  [digest : (& sha.Sha256Digest)]) : graph.Status
  (let
    [difference : u8 (cast 0 : u8)]
    (for [i (iterator.range 0 descriptor-size)]
      (set!
        difference
        (bit-or
          difference
          (bit-xor
            (array-ref image (+ descriptor i))
            (sha.digest-byte digest i)))))
    (if (= difference (cast 0 : u8))
      (Ok)
      (Err "GNU build ID digest mismatch"))))

(define (failure-message [failure : (& Failure)]) : String
  (match failure
    [(or (SourceFailure msg) (ImageFailure msg)) (string.copy (& msg))]))

;; Seal only an owned candidate and only after checking its reserved note.
(define (seal-semantic!
  [image : (&mut (__tl_dyn-array u8))]
  [policy : Policy]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : graph.Status
  (let
    [size : i64 (array-length image)]
    (unless
      (and (>= size 64) (<= size max-image))
      (return (Err "invalid build ID image size")))
    (let
      [elf-type : i64
        (match (required-type policy)
          [(Ok value) value]
          [(Err failure) (return (Err (failure-message (& failure))))])]
      [offset : i64
        (let
          [cursor : Cursor (Cursor 0 (__tl_make-array u8 0))]
          (match (locate-frozen image (&mut cursor) size elf-type)
            [(Ok descriptor) descriptor.offset]
            [(Err failure) (return (Err (failure-message (& failure))))]))]
      (for [i (iterator.range 0 descriptor-size)]
        (unless
          (= (array-ref image (+ offset i)) (cast 0 : u8))
          (return (Err "GNU build ID descriptor is not zero"))))
      (let
        [digest : sha.Sha256Digest
          (try (semantic-digest image offset manifest profile))]
        (for [i (iterator.range 0 descriptor-size)]
          (set! (array-ref image (+ offset i)) (sha.digest-byte (& digest) i)))
        ;; Hashing the unchanged image again would reproduce this digest, so
        ;; the seal checks only its own write: the note must still parse and
        ;; hold the digest. verify-frozen stays the independent recompute.
        (let
          [cursor : Cursor (Cursor 0 (__tl_make-array u8 0))]
          (match (locate-frozen image (&mut cursor) size elf-type)
            [(Ok sealed)
              (unless
                (= sealed.offset offset)
                (return (Err "GNU build ID descriptor moved while sealing")))
              (verify-digest (& sealed.bytes) 16 (& digest))]
            [(Err failure) (Err (failure-message (& failure)))]))))))

(define (compare-descriptor
  [state : (&mut sha.Sha256State)]
  [descriptor : (& Descriptor)]) : Verification
  (match (finish-digest! state)
    [(Err msg) (Err (ImageFailure msg))]
    [(Ok digest)
      (match (verify-digest (& descriptor.bytes) 16 (& digest))
        [(Err msg) (Err (ImageFailure msg))]
        [(Ok) (Ok)])]))

(define (verify-frozen
  [image : (& (__tl_dyn-array u8))]
  [policy : Policy]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : Verification
  (let
    [elf-type : i64 (try (required-type policy))]
    [n : i64 (array-length image)]
    [state : sha.Sha256State (sha.new)]
    (when (< n 64) (return (Err (ImageFailure "invalid build ID image size"))))
    (match (begin-transcript! (&mut state) manifest profile n)
      [(Err msg) (return (Err (ImageFailure msg)))]
      [(Ok) unit])
    (let
      [cursor : Cursor (Cursor 0 (__tl_make-array u8 0))]
      [descriptor (try (locate-frozen image (&mut cursor) n elf-type))]
      (match (hash-image! (&mut state) image descriptor.offset)
        [(Err msg) (return (Err (ImageFailure msg)))]
        [(Ok) unit])
      (compare-descriptor (&mut state) (& descriptor)))))

(define (verify-semantic
  [image : (& (__tl_dyn-array u8))]
  [policy : Policy]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : graph.Status
  (match (verify-frozen image policy manifest profile)
    [(Ok) (Ok)]
    [(Err failure) (Err (failure-message (& failure)))]))

(cfg
  test
  (define (assert-transcript
    [image : (& (__tl_dyn-array u8))]
    [manifest : (& str)]
    [profile : (& str)]
    [expected : (& str)]) : unit
    (match (semantic-digest
      image
      56
      (byte_buf.str-as-bytes manifest)
      (byte_buf.str-as-bytes profile))
      [(Err reason) (test.assert-true false reason)]
      [(Ok digest)
        (test.assert-string-eq
          (& (sha.to-hex (& digest)))
          expected
          "ELF transcript")])))

(test
  semantic-transcript-goldens
  (let
    [image : (__tl_dyn-array u8) (__tl_make-array u8 100)]
    (for [i (iterator.range 0 100)]
      (set! (array-ref image i) (cast i : u8)))
    ;; Independent SHA-256 vectors. The zero span crosses a compression block.
    (assert-transcript
      (& image)
      "ABC"
      "DE"
      "1671cb45d891ca644a89d9f8f86f27d11fe54b88968007bb3253730104196abc")
    (assert-transcript
      (& image)
      "AB"
      "CDE"
      "ded63af82552e039066d6dac39a336365daa0da374cef6bb4af69388b334dfcb")
    (assert-transcript
      (& image)
      ""
      ""
      "5d42818252b1d778def8d6479013dc8a8bc4d37e5542f8341a2acfd826832bf5")))

(test
  semantic-transcript-image-limit
  (let
    [state : sha.Sha256State (sha.new)]
    [empty (byte_buf.str-as-bytes "")]
    (match (begin-transcript! (&mut state) empty empty (+ max-image 1))
      [(Ok) (test.assert-true false "oversize image accepted")]
      [(Err _) unit])
    (test.assert-i64-eq
      (cast (sha.state-byte-length (& state)) : i64)
      0
      "rejected before hashing")
    (match (begin-transcript! (&mut state) empty empty max-image)
      [(Ok) unit]
      [(Err reason) (test.assert-true false reason)])))