(import linker_pdb_msf as msf)
(import linker_static_graph as graph)
(import stdlib.byte_buf_core as bytes)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)

(defenum Packed
  (Ok (__tl_dyn-array u8))
  (Err String))

(define (pack [streams : (& streams (__tl_dyn-array msf.Stream))]) : Packed
  (match (msf.pack streams)
    [(Ok raw) (Ok raw)]
    [(Err failure) (Err failure.message)]))

(define (reject-mutation!
  [raw : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [value : i64]
  [expected : (& str)]) : graph.Status
  (let
    [saved (le.read-u32 raw at)]
    (le.set-u32! raw at value)
    (let
      [result (msf.open raw)]
      (le.set-u32! raw at saved)
      (match result
        [(Ok _) (Err "MSF mutation accepted")]
        [(Err actual)
          (if (string.eq expected (& actual))
            (Ok)
            (Err actual))]))))

(define (small) : graph.Status
  (let
    [payload (__tl_make-array u8 8193)]
    [streams (__tl_make-array msf.Stream 4)]
    (for [i (iterator.range 0 (array-length payload))]
      (set! (array-ref payload i) (cast (% i 251) : u8)))
    (set! (array-ref streams 0) (msf.Stream.Present (__tl_make-array u8 0)))
    (set! (array-ref streams 1) (msf.Stream.Present payload))
    (set! (array-ref streams 2) (msf.Stream.Absent))
    (set! (array-ref streams 3) (msf.Stream.Present (__tl_make-array u8 1)))
    (let
      [raw (try (pack (& streams)))]
      [dir (try (msf.open (& raw)))]
      [size (array-length raw)]
      [map : i64 (* 3 4096)]
      [table : i64 (* 4 4096)]
      [extended (__tl_make-array u8 (+ size 4096))]
      (try (msf.verify (& raw) (& streams)))
      (unless
        (and
          (= (array-length dir.entries) 4)
          (= (array-ref dir.entries 0).size 0)
          (= (array-ref dir.entries 1).size 8193)
          (= (array-ref dir.entries 2).size 0xffffffff)
          (= (array-ref dir.entries 3).size 1)
          (= size (* 9 4096))
          (= (le.read-u16 (& raw) 4096) 0xfe00)
          (= (le.read-u16 (& raw) 8192) 0xfe00))
        (return (Err "MSF sizes or mirrored FPM bits differed")))
      (try (reject-mutation! (&mut raw) 0 0 "invalid MSF signature"))
      (try (reject-mutation! (&mut raw) 32 512 "invalid MSF superblock"))
      (try (reject-mutation! (&mut raw) 36 3 "invalid MSF superblock"))
      (try (reject-mutation! (&mut raw) 40 0xffffffff "invalid MSF superblock"))
      (try (reject-mutation! (&mut raw) 44 0xfffffffc "invalid MSF superblock"))
      (try (reject-mutation! (&mut raw) 52 2 "invalid MSF directory map block"))
      (try
        (reject-mutation!
          (&mut raw)
          map
          0xffffffff
          "invalid MSF directory block"))
      (try
        (reject-mutation!
          (&mut raw)
          table
          0xffffffff
          "invalid MSF directory stream count"))
      (try
        (reject-mutation!
          (&mut raw)
          (+ table 8)
          0xfffffffe
          "short MSF stream block list"))
      (try
        (reject-mutation!
          (&mut raw)
          (+ table 20)
          4
          "invalid or multiply owned MSF stream block"))
      (try
        (reject-mutation!
          (&mut raw)
          (+ table 24)
          5
          "invalid or multiply owned MSF stream block"))
      (try
        (reject-mutation!
          (&mut raw)
          (+ table 28)
          9
          "invalid or multiply owned MSF stream block"))
      (try
        (reject-mutation!
          (&mut raw)
          8192
          0xffffffff
          "MSF allocation disagrees with active FPM"))
      ;; Move the directory, select the other FPM, and free the old block.
      (bytes.byte-buf-builder-copy-array-range-into
        (&mut extended)
        0
        (& raw)
        0
        size)
      (bytes.byte-buf-builder-copy-array-range-into
        (&mut extended)
        size
        (& raw)
        table
        4096)
      (le.set-u32! (&mut extended) 36 1)
      (le.set-u32! (&mut extended) 40 10)
      (le.set-u32! (&mut extended) map 9)
      (le.set-u16! (&mut extended) 4096 0xfc10)
      (try (msf.verify (& extended) (& streams)))
      (try
        (reject-mutation!
          (&mut extended)
          4096
          0xffffff00
          "MSF allocation disagrees with active FPM"))
      (set! (array-ref raw (* 5 4096)) 1)
      (match (msf.verify (& raw) (& streams))
        [(Err actual)
          (if (string.eq (& actual) "MSF stream contents changed")
            (Ok)
            (Err actual))]
        [(Ok) (Err "MSF changed payload accepted")]))))

(define (large) : graph.Status
  (let
    [streams (__tl_make-array msf.Stream 1025)]
    [payload (__tl_make-array u8 (+ (* 4096 4096) 1))]
    (set! (array-ref payload (- (array-length payload) 1)) 251)
    (set! (array-ref streams 1024) (msf.Stream.Present payload))
    (let
      [raw (try (pack (& streams)))]
      [dir (try (msf.open (& raw)))]
      [entry (& (array-ref dir.entries 1024))]
      [hole (+ entry.blocks-at (* 4 (- 4097 10)))]
      (try (msf.verify (& raw) (& streams)))
      (unless
        (and
          (= (le.read-u32 (& raw) (+ (* 3 4096) 4)) 5)
          (= (le.read-u32 (& dir.raw) (- hole 4)) 4096)
          (= (le.read-u32 (& dir.raw) hole) 4099)
          (= (bit-and (le.byte-le-at (& raw) (+ 8192 512)) 7) 0))
        (return (Err "MSF directory or reserved FPM interval differed")))
      (Ok))))

(define (expect-capacity [failure : msf.Failure] [expected : (& str)]) : graph.Status
  (if (and failure.capacity (string.eq (& failure.message) expected))
    (Ok)
    (Err failure.message)))

(define (expect-blocks [result : msf.Blocks] [expected : (& str)]) : graph.Status
  (match result
    [(Ok _) (Err "oversize MSF extent accepted")]
    [(Err failure) (expect-capacity failure expected)]))

;; Exercise each format limit on its arithmetic, without a 4 GiB image.
(define (oversize) : graph.Status
  (match (msf.pack (& (__tl_make-array msf.Stream (+ msf.max-streams 1))))
    [(Ok _) (return (Err "oversize MSF stream count accepted"))]
    [(Err failure)
      (try (expect-capacity failure "MSF stream count exceeds 65535"))])
  (try
    (expect-blocks
      (msf.image-blocks 1 (+ msf.max-blocks 1))
      "MSF payload exceeds 4 GiB"))
  (try
    (expect-blocks
      (msf.image-blocks msf.max-streams (- msf.max-blocks msf.max-streams))
      "MSF directory exceeds one block map"))
  (try
    (expect-blocks
      (msf.image-blocks 10 (- msf.max-blocks 1100))
      "MSF image exceeds 4 GiB"))
  (match (msf.image-blocks 10 (- msf.max-blocks 2048))
    [(Ok blocks)
      (if (<= blocks msf.max-blocks)
        (Ok)
        (Err "MSF extent past 4 GiB accepted"))]
    [(Err failure) (Err failure.message)]))

;; Past 32768 blocks the bitmap continues in the next interval's FPM block.
(define (spanning) : graph.Status
  (let
    [streams (__tl_make-array msf.Stream 2)]
    [payload (__tl_make-array u8 (* (+ msf.fpm-span 1) msf.block-bytes))]
    (set! (array-ref payload (- (array-length payload) 1)) 251)
    (set! (array-ref streams 0) (msf.Stream.Present (__tl_make-array u8 0)))
    (set! (array-ref streams 1) (msf.Stream.Present payload))
    (let
      [raw (try (pack (& streams)))]
      [blocks (le.read-u32 (& raw) 40)]
      [tail (* 8 (/ (+ blocks 7) 8))]
      (try (msf.verify (& raw) (& streams)))
      (unless
        (and
          (> blocks msf.fpm-span)
          (< tail (* 2 msf.fpm-span))
          (= (le.byte-le-at (& raw) (msf.fpm-byte 1 msf.fpm-span)) 0)
          (= (le.byte-le-at (& raw) (msf.fpm-byte 2 msf.fpm-span)) 0)
          (= (le.byte-le-at (& raw) (msf.fpm-byte 2 tail)) 255))
        (return (Err "MSF second FPM block differed")))
      (reject-mutation!
        (&mut raw)
        (msf.fpm-byte 2 msf.fpm-span)
        0xffffffff
        "MSF allocation disagrees with active FPM"))))

(define (run) : graph.Status
  (try (small))
  (try (large))
  (try (spanning))
  (oversize))