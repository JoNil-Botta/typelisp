;; The private PE oracle uses a fresh MSF 7.00 container with 4 KiB blocks.
;; Keep the full image and directory bounded before allocating either.
(import stdlib.byte_buf_core as bytes)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)

(define magic-prefix
  "Microsoft C/C++ MSF 7.00\r\n")
(define magic-suffix : (Array u8 6)
  (array 0x1a 0x44 0x53 0 0 0))

(define (magic-byte [at : i64]) : u8
  (if (< at 26)
    (cast (string.string-ref magic-prefix at) : u8)
    (array-ref magic-suffix (- at 26))))

(define block-bytes : i64
  4096)

;; LLVM and MSVC cap an MSF with 4 KiB blocks at 4 GiB.
(define max-blocks : i64
  1048576)

;; PDB streams are named by u16 indices, and 0xffff means none.
(define max-streams : i64
  65535)

;; The superblock names one block-map block. Its u32 entries list every
;; directory block.
(define max-directory-bytes : i64
  (* block-bytes (/ block-bytes 4)))

;; Each FPM block carries the bits for this many blocks. Later FPM blocks sit
;; at the same offset in each following 4096-block interval.
(define fpm-span : i64
  (* 8 block-bytes))

;; A failed PDB build. `capacity` marks a format limit rather than malformed
;; input, so the public route can hand the link to a host linker.
;; `host` is true when a host linker may still link the inputs: a format
;; limit was reached, or a user's native library holds input this linker
;; does not take.
(defstruct Failure
  (message String)
  (host bool))

(define (failed [message : String]) : Failure
  (Failure message false))

(define (capacity [what : (& str)]) : Failure
  (Failure (string.copy what) true))

(define (unsupported [message : String]) : Failure
  (Failure message true))

;; Byte of active FPM `fpm` (1 or 2) holding the bit for `block`.
(define (fpm-byte [fpm : i64] [block : i64]) : i64
  (+
    (* (+ fpm (* (/ block fpm-span) block-bytes)) block-bytes)
    (/ (% block fpm-span) 8)))

(define absent-size : i64
  0xffffffff)

(defenum Stream
  (Absent)
  (Present (__tl_dyn-array u8)))

(defenum Packed
  (Ok (__tl_dyn-array u8))
  (Err Failure))

(define (block-count [size : i64]) : i64
  (/ (+ size (- block-bytes 1)) block-bytes))

(define (fpm-block? [block : i64]) : bool
  (let
    [offset (% block block-bytes)]
    (or (= offset 1) (= offset 2))))

(define (next-data-block [block : i64]) : i64
  (if (= (% block block-bytes) 1)
    (+ block 2)
    block))

(define (stream-size [stream : (& Stream)]) : i64
  (match stream
    [(Present raw) (array-length raw)]
    [(Absent) absent-size]))

(defenum Blocks
  (Ok i64)
  (Err Failure))

;; Total blocks for `count` streams with `payload-blocks` data blocks: the
;; superblock, both FPM copies, the block map and directory, then payload
;; around each later interval's reserved FPM pair.
(define (image-blocks [count : i64] [payload-blocks : i64]) : Blocks
  (when
    (> count max-streams)
    (return (Err (capacity "MSF stream count exceeds 65535"))))
  (when
    (> payload-blocks max-blocks)
    (return (Err (capacity "MSF payload exceeds 4 GiB"))))
  (when
    (> (* 4 (+ 1 count payload-blocks)) max-directory-bytes)
    (return (Err (capacity "MSF directory exceeds one block map"))))
  (let
    [blocks (+ 4 (block-count (* 4 (+ 1 count payload-blocks))))]
    (for [_i (iterator.range 0 payload-blocks)]
      (set! blocks (+ (next-data-block blocks) 1)))
    (if (> blocks max-blocks)
      (Err (capacity "MSF image exceeds 4 GiB"))
      (Ok blocks))))

(define (pack [streams : (& streams (__tl_dyn-array Stream))]) : Packed
  (let
    [count (array-length streams)]
    [payload-blocks : i64 0]
    (for [i (iterator.range 0 count)]
      (match (& (array-ref streams i))
        [(Absent) unit]
        [(Present raw)
          (+= payload-blocks (block-count (array-length raw)))
          (when (> payload-blocks max-blocks) (break))]))
    (let
      [blocks (try (image-blocks count payload-blocks))]
      [dir-size (* 4 (+ 1 count payload-blocks))]
      [dir-blocks (block-count dir-size)]
      ;; Block 3 holds the directory's block list. Its at most 1024 blocks
      ;; fit before the second interval's reserved FPM blocks.
      [dir-start (* 4 block-bytes)]
      [first-data (+ 4 dir-blocks)]
      [out (__tl_make-array u8 (* blocks block-bytes))]
      [page first-data]
      [list-at (+ dir-start (* 4 (+ count 1)))]
      (for [i (iterator.range 0 32)]
        (set! (array-ref out i) (magic-byte i)))
      (le.set-u32! (&mut out) 32 block-bytes)
      (le.set-u32! (&mut out) 36 2)
      (le.set-u32! (&mut out) 40 blocks)
      (le.set-u32! (&mut out) 44 dir-size)
      (le.set-u32! (&mut out) 52 3)
      (for [i (iterator.range 0 dir-blocks)]
        (le.set-u32! (&mut out) (+ (* 3 block-bytes) (* 4 i)) (+ 4 i)))
      (le.set-u32! (&mut out) dir-start count)
      (for [i (iterator.range 0 count)]
        (let
          [stream : (& streams Stream) (& (array-ref streams i))]
          (le.set-u32!
            (&mut out)
            (+ dir-start (* 4 (+ i 1)))
            (stream-size stream))
          (match stream
            [(Absent) unit]
            [(Present raw)
              (let
                [size (array-length raw)]
                (for [j (iterator.range 0 (block-count size))]
                  (set! page (next-data-block page))
                  (let
                    [at (* j block-bytes)]
                    [remaining (- size at)]
                    (bytes.byte-buf-builder-copy-array-range-into
                      (&mut out)
                      (* page block-bytes)
                      raw
                      at
                      (if (< remaining block-bytes)
                        remaining
                        block-bytes)))
                  (le.set-u32! (&mut out) list-at page)
                  (+= list-at 4)
                  (+= page 1)))])))
      ;; Readers take the bitmap as the concatenation of the FPM blocks the
      ;; image needs. Each needed block precedes the blocks it describes.
      ;; Later reserved FPM blocks stay zero. One means free, including
      ;; beyond EOF.
      (for [k (iterator.range 0 (+ 1 (/ (- blocks 1) fpm-span)))]
        (for [i (iterator.range 0 block-bytes)]
          (let
            [first (* k fpm-span)]
            [bit (+ first (* i 8))]
            [mask
              (cond
                [(<= blocks bit) 255]
                [(>= blocks (+ bit 8)) 0]
                [else (bit-and 255 (shl 255 (- blocks bit)))])]
            (set! (array-ref out (+ (fpm-byte 1 first) i)) (cast mask : u8))
            (set! (array-ref out (+ (fpm-byte 2 first) i)) (cast mask : u8)))))
      (Ok out))))

(defstruct Entry
  (size i64)
  (blocks-at i64))

(defstruct Directory
  (entries (__tl_dyn-array Entry))
  (raw (__tl_dyn-array u8)))

(defenum Status
  (Ok)
  (Err String))

(defenum Opened
  (Ok Directory)
  (Err String))

(define (claim! [used : (&mut (__tl_dyn-array u8))] [page : i64]) : bool
  (if (or
    (>= page (array-length used))
    (!= (array-ref used page) (cast 0 : u8)))
    false
    (begin
      (set! (array-ref used page) (cast 1 : u8))
      true)))

;; Decode the directory and all block owners from the wire. The reader does
;; not assume the writer's directory position or ordering of payload blocks.
(define (open [image : (& (__tl_dyn-array u8))]) : Opened
  (let
    [size (array-length image)]
    (unless
      (and (>= size (* 4 block-bytes)) (<= size (* max-blocks block-bytes)))
      (return (Err "MSF file extent outside limits")))
    (for [i (iterator.range 0 32)]
      (unless
        (= (le.byte-le-at image i) (cast (magic-byte i) : i64))
        (return (Err "invalid MSF signature"))))
    (let
      [fpm (le.read-u32 image 36)]
      [blocks (le.read-u32 image 40)]
      [dir-size (le.read-u32 image 44)]
      [map (le.read-u32 image 52)]
      (unless
        (and
          (= (le.read-u32 image 32) block-bytes)
          (= (* blocks block-bytes) size)
          (or (= fpm 1) (= fpm 2))
          (>= dir-size 4)
          (= (% dir-size 4) 0)
          (<= dir-size max-directory-bytes))
        (return (Err "invalid MSF superblock")))
      (let
        [used (__tl_make-array u8 blocks)]
        [directory (__tl_make-array u8 dir-size)]
        (set! (array-ref used 0) (cast 1 : u8))
        (for [i (iterator.range 1 blocks)]
          (when (fpm-block? i) (set! (array-ref used i) (cast 1 : u8))))
        (unless
          (claim! (&mut used) map)
          (return (Err "invalid MSF directory map block")))
        (for [i (iterator.range 0 (block-count dir-size))]
          (let
            [page (le.read-u32 image (+ (* map block-bytes) (* 4 i)))]
            [at (* i block-bytes)]
            [remaining (- dir-size at)]
            (unless
              (claim! (&mut used) page)
              (return (Err "invalid MSF directory block")))
            (bytes.byte-buf-builder-copy-array-range-into
              (&mut directory)
              at
              image
              (* page block-bytes)
              (if (< remaining block-bytes)
                remaining
                block-bytes))))
        (let
          [count (le.read-u32 (& directory) 0)]
          [at (* 4 (+ count 1))]
          (unless
            (and (<= count max-streams) (<= at dir-size))
            (return (Err "invalid MSF directory stream count")))
          (let
            [entries (__tl_make-array Entry count)]
            (for [i (iterator.range 0 count)]
              (let
                [length (le.read-u32 (& directory) (* 4 (+ i 1)))]
                (set! (array-ref entries i) (Entry length at))
                (unless
                  (= length absent-size)
                  (let
                    [pages (block-count length)]
                    (when
                      (> (* 4 pages) (- dir-size at))
                      (return (Err "short MSF stream block list")))
                    (for [_j (iterator.range 0 pages)]
                      (unless
                        (claim! (&mut used) (le.read-u32 (& directory) at))
                        (return
                          (Err "invalid or multiply owned MSF stream block")))
                      (+= at 4))))))
            (unless
              (= at dir-size)
              (return (Err "trailing MSF directory data")))
            (for [i (iterator.range 0 blocks)]
              (let
                [bitmap (le.byte-le-at image (fpm-byte fpm i))]
                [free (!= (bit-and bitmap (shl 1 (% i 8))) 0)]
                (unless
                  (= free (= (array-ref used i) (cast 0 : u8)))
                  (return (Err "MSF allocation disagrees with active FPM")))))
            (Ok (Directory entries directory))))))))

;; Compare with the original payloads without allocating a second image.
(define (verify
  [image : (& (__tl_dyn-array u8))]
  [streams : (& streams (__tl_dyn-array Stream))]) : Status
  (let
    [dir (try (open image))]
    [count (array-length dir.entries)]
    (unless
      (= count (array-length streams))
      (return (Err "MSF stream count changed")))
    (for [i (iterator.range 0 count)]
      (let
        [entry (& (array-ref dir.entries i))]
        [stream : (& streams Stream) (& (array-ref streams i))]
        (unless
          (= entry.size (stream-size stream))
          (return (Err "MSF stream size changed")))
        (match stream
          [(Absent) unit]
          [(Present raw)
            (for [j (iterator.range 0 (block-count entry.size))]
              (let
                [page (le.read-u32 (& dir.raw) (+ entry.blocks-at (* 4 j)))]
                [start (* j block-bytes)]
                [end (+ start block-bytes)]
                [length
                  (if (< entry.size end)
                    entry.size
                    end)]
                (for [k (iterator.range start length)]
                  (unless
                    (=
                      (array-ref raw k)
                      (array-ref image (+ (* page block-bytes) (- k start))))
                    (return (Err "MSF stream contents changed"))))))])))
    (Ok)))