;; Build identity for the owned Linux x86-64 static ET_EXEC row.
(import linker_elf_static_layout as layout)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.crypto_sha256 as sha)
(import stdlib.iterator)
(import stdlib.string)

(define note-name : String
  ".note.gnu.build-id")
(define note-size : i64
  48)
(define note-alignment : i64
  4)
(define descriptor-size : i64
  32)

(defenum DescriptorResult
  (Ok i64)
  (Err String))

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

(define (locate [image : (& (__tl_dyn-array u8))]) : DescriptorResult
  (let
    [n : i64 (array-length image)]
    (unless
      (and (>= n 64) (<= n layout.max-image))
      (return (Err "invalid build ID image size")))
    (unless
      (and
        (= (le.read-u64 image 0) 282584257676671)
        (= (le.read-u16 image 16) 2)
        (= (le.read-u16 image 18) 62)
        (= (le.read-u32 image 20) 1)
        (= (le.read-u16 image 52) 64)
        (= (le.read-u16 image 54) 56)
        (= (le.read-u16 image 58) 64))
      (return (Err "unsupported build ID ELF header")))
    (let
      [ph : i64 (le.read-u64 image 32)]
      [ph-count : i64 (le.read-u16 image 56)]
      [sh : i64 (le.read-u64 image 40)]
      [sh-count : i64 (le.read-u16 image 60)]
      [str-index : i64 (le.read-u16 image 62)]
      [ph-size : i64 (* ph-count 56)]
      [sh-size : i64 (* sh-count 64)]
      (unless
        (and
          (or (= ph-count 6) (= ph-count 7))
          (= sh-count 10)
          (> str-index 0)
          (< str-index sh-count)
          (>= ph 64)
          (>= sh 64)
          (= (% ph 8) 0)
          (= (% sh 8) 0)
          (reader.range-present? n ph ph-size)
          (reader.range-present? n sh sh-size)
          (disjoint? ph ph-size sh sh-size))
        (return (Err "invalid build ID header tables")))
      (let
        [str : i64 (+ sh (* str-index 64))]
        [str-offset : i64 (le.read-u64 image (+ str 24))]
        [str-size : i64 (le.read-u64 image (+ str 32))]
        [note : i64 -1]
        [address : i64 0]
        (unless
          (and
            (= (le.read-u32 image (+ str 4)) 3)
            (> str-size 0)
            (reader.range-present? n str-offset str-size)
            (= (le.byte-le-at image str-offset) 0)
            (= (le.byte-le-at image (- (+ str-offset str-size) 1)) 0)
            (= (le.read-u32 image (+ sh 4)) 0))
          (return (Err "invalid build ID section names")))
        (for [i (iterator.range 1 sh-count)]
          (let
            [at : i64 (+ sh (* i 64))]
            [name : i64 (le.read-u32 image at)]
            [kind : i64 (le.read-u32 image (+ at 4))]
            (when
              (>= name str-size)
              (return (Err "invalid build ID section name offset")))
            (let
              [named : bool
                (note-name? image (+ str-offset name) (+ str-offset str-size))]
              (when
                (or named (= kind 7))
                (unless
                  (and
                    named
                    (= kind 7)
                    (< note 0)
                    (= (le.read-u64 image (+ at 8)) 2)
                    (= (le.read-u64 image (+ at 32)) note-size)
                    (= (le.read-u64 image (+ at 48)) note-alignment))
                  (return (Err "invalid or duplicate GNU build ID section")))
                (set! note (le.read-u64 image (+ at 24)))
                (set! address (le.read-u64 image (+ at 16)))
                (unless
                  (and
                    (>= note 64)
                    (= (% note note-alignment) 0)
                    (reader.range-present? n note note-size)
                    (disjoint? note note-size ph ph-size)
                    (disjoint? note note-size sh sh-size))
                  (return (Err "invalid GNU build ID section range")))))))
        (when (< note 0) (return (Err "missing GNU build ID section")))
        (for [i (iterator.range 1 sh-count)]
          (let
            [at : i64 (+ sh (* i 64))]
            [kind : i64 (le.read-u32 image (+ at 4))]
            (unless
              (or (= kind 7) (= kind 8))
              (let
                [offset : i64 (le.read-u64 image (+ at 24))]
                [size : i64 (le.read-u64 image (+ at 32))]
                (unless
                  (and
                    (reader.range-present? n offset size)
                    (disjoint? note note-size offset size))
                  (return (Err "invalid section range near GNU build ID")))))))
        (let
          [segments : i64 0]
          (for [i (iterator.range 0 ph-count)]
            (let
              [at : i64 (+ ph (* i 56))]
              (when
                (= (le.read-u32 image at) 4)
                (unless
                  (and
                    (= segments 0)
                    (= (le.read-u32 image (+ at 4)) 4)
                    (= (le.read-u64 image (+ at 8)) note)
                    (= (le.read-u64 image (+ at 16)) address)
                    (= (le.read-u64 image (+ at 24)) address)
                    (= (le.read-u64 image (+ at 32)) note-size)
                    (= (le.read-u64 image (+ at 40)) note-size)
                    (= (le.read-u64 image (+ at 48)) note-alignment))
                  (return (Err "invalid or duplicate GNU build ID segment")))
                (+= segments 1))))
          (unless (= segments 1) (return (Err "missing GNU build ID segment"))))
        (unless
          (and
            (= (le.read-u32 image note) 4)
            (= (le.read-u32 image (+ note 4)) descriptor-size)
            (= (le.read-u32 image (+ note 8)) 3)
            (= (le.read-u32 image (+ note 12)) 5590599))
          (return (Err "invalid GNU build ID note")))
        (Ok (+ note 16))))))

(define (hash-status [result : sha.Sha256UpdateResult]) : graph.Status
  (match result
    [(Sha256UpdateOk) (Ok)]
    [(Sha256UpdateErr _) (Err "cannot hash ELF build ID transcript")]))

(define (hash-image!
  [state : (&mut sha.Sha256State)]
  [image : (& (__tl_dyn-array u8))]
  [descriptor : i64]) : DigestResult
  (let
    [size : i64 (array-length image)]
    (unless
      (reader.range-present? size descriptor descriptor-size)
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
          (try
            (hash-status
              (sha.update-from-pointer!
                state
                (ptr-offset bytes after)
                (- size after))))))
      (match (sha.finalize! state)
        [(Sha256FinalizeErr _) (Err "cannot finalize ELF build ID")]
        [(Sha256FinalizeOk digest) (Ok digest)]))))

(define (hash-u64! [state : (&mut sha.Sha256State)] [value : i64]) : graph.Status
  (let
    [bytes : (Array u8 8) (make-array u8 8)]
    (for [i (iterator.range 0 8)]
      (set! (array-ref bytes i) (le.byte-le-byte value (* i 8))))
    (hash-status
      (unsafe
        (sha.update-from-pointer!
          state
          (ptr-cast (ptr-addr-of bytes) : (Ptr u8))
          8)))))

(define (hash-frame! [state : (&mut sha.Sha256State)] [bytes : (& bytes)]) : graph.Status
  (try (hash-u64! state (buf.bytes-length bytes)))
  (hash-status (sha.update! state bytes)))

;; The caller supplies exact, validated semantic bytes from the link codec.
(define (canonical-digest
  [image : (& (__tl_dyn-array u8))]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : DigestResult
  (let
    [descriptor : i64 (try (locate image))]
    [state : sha.Sha256State (sha.new)]
    (try (hash-frame! (&mut state) (buf.str-as-bytes "typelisp-elf-build-id")))
    (try (hash-u64! (&mut state) 1))
    (try (hash-frame! (&mut state) manifest))
    (try (hash-frame! (&mut state) profile))
    (try (hash-u64! (&mut state) (array-length image)))
    (hash-image! (&mut state) image descriptor)))

(define (content-digest [image : (& (__tl_dyn-array u8))] [descriptor : i64]) : DigestResult
  (let
    [state : sha.Sha256State (sha.new)]
    (hash-image! (&mut state) image descriptor)))

(define (verify-content [image : (& (__tl_dyn-array u8))]) : graph.Status
  (let
    [descriptor : i64 (try (locate image))]
    [digest : sha.Sha256Digest (try (content-digest image descriptor))]
    (for [i (iterator.range 0 descriptor-size)]
      (unless
        (= (array-ref image (+ descriptor i)) (sha.digest-byte (& digest) i))
        (return (Err "GNU build ID digest mismatch"))))
    (Ok)))

(define (seal-content! [image : (&mut (__tl_dyn-array u8))]) : graph.Status
  (let
    [descriptor : i64 (try (locate image))]
    (for [i (iterator.range 0 descriptor-size)]
      (unless
        (= (le.byte-le-at image (+ descriptor i)) 0)
        (return (Err "GNU build ID placeholder is not zero"))))
    (let
      [digest : sha.Sha256Digest (try (content-digest image descriptor))]
      (for [i (iterator.range 0 descriptor-size)]
        (set! (array-ref image (+ descriptor i)) (sha.digest-byte (& digest) i))))
    (verify-content image)))