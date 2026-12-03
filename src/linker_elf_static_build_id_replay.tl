;; Sequential verification over a replayable, immutable ELF acquisition.
(import linker_elf_static_build_id as build_id)
(import stdlib.byte_le as le)
(import stdlib.crypto_sha256 as sha)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.sort)
(import stdlib.vector)
(import (stdlib.vector.vector i64) as offsets)
(import (stdlib.sort.vec i64) as sort_offsets)

;; A sequential adapter retains one immutable acquisition across resets. Reads
;; fill at most count bytes starting at dst-offset, return 0 at EOF and a
;; negative value on failure. Short positive reads are allowed.
(defstruct ReplayStream
  (size i64)
  (reset (-> bool))
  (read (-> (&mut (__tl_dyn-array u8)) i64 i64 i64)))

(defenum ReplaySource
  (:lifetimes image)
  (Frozen (& image (__tl_dyn-array u8)))
  (Sequential ReplayStream))

(define (rewind! [source : (& ReplayStream)] [cursor : (&mut build_id.Cursor)]) : build_id.Verification
  (unless
    (source.reset)
    (return (Err (build_id.SourceFailure "cannot reset build ID source"))))
  (set! cursor.offset 0)
  (Ok))

(define (read-some!
  [source : (& ReplayStream)]
  [offset : (&mut i64)]
  [dst : (&mut (__tl_dyn-array u8))]
  [start : i64]
  [count : i64]) : build_id.CountResult
  (let
    [read : i64 (source.read dst start count)]
    (unless
      (and (>= read 0) (<= read count))
      (return (Err (build_id.SourceFailure "invalid build ID source read"))))
    (set! (deref offset) (+ (deref offset) read))
    (Ok read)))

(define (read-exact!
  [source : (& ReplayStream)]
  [offset : (&mut i64)]
  [dst : (&mut (__tl_dyn-array u8))]
  [count : i64]) : build_id.Verification
  (let
    [done : i64 0]
    (while (< done count)
      (let
        [n : i64 (try (read-some! source offset dst done (- count done)))]
        (when
          (= n 0)
          (return (Err (build_id.SourceFailure "short build ID source"))))
        (+= done n)))
    (Ok)))

;; Read only the bounded metadata used by the decoder. Each backward
;; transition starts a new sequential pass. Frozen memory can skip directly.
(define (read-range!
  [source : (& ReplayStream)]
  [cursor : (&mut build_id.Cursor)]
  [start : i64]
  [count : i64]) : build_id.RangeResult
  (when (< start cursor.offset) (try (rewind! source cursor)))
  (while (< cursor.offset start)
    (let
      [n : i64
        (try
          (read-some!
            source
            (&mut cursor.offset)
            (&mut cursor.chunk)
            0
            (math.i64-min build_id.chunk-size (- start cursor.offset))))]
      (when
        (= n 0)
        (return (Err (build_id.SourceFailure "short build ID source"))))))
  (let
    [data : (__tl_dyn-array u8) (__tl_make-array u8 count)]
    (try (read-exact! source (&mut cursor.offset) (&mut data) count))
    (Ok data)))

;; The static writer shares its section-name table with symbol names.
;; Read only the referenced name prefixes and the required NUL endpoints.
;; Sorting and coalescing overlaps keeps these reads in one forward pass.
(define (read-stream-name
  [source : (& ReplayStream)]
  [cursor : (&mut build_id.Cursor)]
  [sections : (& (__tl_dyn-array u8))]
  [sh-count : i64]
  [str-offset : i64]
  [str-size : i64]) : build_id.CountResult
  (let
    [positions : offsets.Vec (offsets.with-capacity (- sh-count 1))]
    [width : i64 (+ (string-length (& build_id.note-name)) 1)]
    (for [i (iterator.range 1 sh-count)]
      (let
        [position : i64 (le.read-u32 sections (* i 64))]
        (when
          (>= position str-size)
          (return
            (build_id.CountResult.Err
              (build_id.ImageFailure "invalid build ID section name offset"))))
        (when
          (and (> position 0) (<= position (- str-size width)))
          (offsets.push-ref! (&mut positions) position))))
    (sort_offsets.sort! (&mut positions))
    (let
      [first (try (read-range! source cursor str-offset 1))]
      [end : i64 1]
      [index : i64 0]
      [named : i64 -1]
      [count : i64 (offsets.len (& positions))]
      (unless
        (= (array-ref first 0) (cast 0 : u8))
        (return
          (build_id.CountResult.Err
            (build_id.ImageFailure "invalid build ID section names"))))
      (while (< index count)
        (let
          [start : i64 (offsets.get (& positions) index 0)]
          [next : i64 (+ index 1)]
          (set! end (+ start width))
          (while (and
            (< next count)
            (<= (offsets.get (& positions) next 0) end))
            (set! end (+ (offsets.get (& positions) next 0) width))
            (+= next 1))
          (let
            [data
              (try
                (read-range! source cursor (+ str-offset start) (- end start)))]
            (when
              (and
                (= end str-size)
                (!=
                  (array-ref data (- (array-length (& data)) 1))
                  (cast 0 : u8)))
              (return
                (build_id.CountResult.Err
                  (build_id.ImageFailure "invalid build ID section names"))))
            (while (< index next)
              (let
                [at : i64 (offsets.get (& positions) index 0)]
                (when
                  (build_id.note-name? (& data) (- at start) (- end start))
                  (when
                    (>= named 0)
                    (return
                      (build_id.CountResult.Err
                        (build_id.ImageFailure
                          "invalid or duplicate GNU build ID section"))))
                  (set! named at)))
              (+= index 1)))))
      (when
        (< end str-size)
        (let
          [last
            (try (read-range! source cursor (+ str-offset (- str-size 1)) 1))]
          (unless
            (= (array-ref last 0) (cast 0 : u8))
            (return
              (build_id.CountResult.Err
                (build_id.ImageFailure "invalid build ID section names"))))))
      (build_id.CountResult.Ok named))))

(build_id.define-locator
  locate-stream
  ReplayStream
  read-range!
  read-stream-name)

;; The only whole-image pass reads through EOF, comparing the original
;; descriptor as it zeroes that range in the reusable hash buffer.
(define (hash-replay!
  [state : (&mut sha.Sha256State)]
  [source : (& ReplayStream)]
  [cursor : (&mut build_id.Cursor)]
  [descriptor : (& build_id.Descriptor)]
  [n : i64]) : build_id.Verification
  (let
    [end : i64 (+ descriptor.offset build_id.descriptor-size)]
    (try (rewind! source cursor))
    (while (< cursor.offset n)
      (let
        [start : i64 cursor.offset]
        [count : i64 (math.i64-min build_id.chunk-size (- n start))]
        (try
          (read-exact! source (&mut cursor.offset) (&mut cursor.chunk) count))
        (for [i
          (iterator.range
            (math.i64-max start descriptor.offset)
            (math.i64-min cursor.offset end))]
          (unless
            (=
              (array-ref cursor.chunk (- i start))
              (array-ref descriptor.bytes (+ 16 (- i descriptor.offset))))
            (return
              (Err
                (build_id.SourceFailure
                  "build ID source changed across replays"))))
          (set! (array-ref cursor.chunk (- i start)) (cast 0 : u8)))
        (match (unsafe
          (sha.update-from-pointer!
            state
            (ptr-cast (__tl_array-data cursor.chunk) : (Ptr u8))
            count))
          [(Sha256UpdateErr _)
            (return
              (Err
                (build_id.ImageFailure "cannot hash ELF build ID transcript")))]
          [(Sha256UpdateOk) unit])))
    (unless
      (=
        (try (read-some! source (&mut cursor.offset) (&mut cursor.chunk) 0 1))
        0)
      (return
        (Err (build_id.SourceFailure "build ID source exceeds declared length"))))
    (Ok)))

(define (verify-stream
  [source : (& ReplayStream)]
  [policy : build_id.Policy]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : build_id.Verification
  (let
    [elf-type : i64 (try (build_id.required-type policy))]
    [n : i64 source.size]
    [state : sha.Sha256State (sha.new)]
    (when
      (< n 64)
      (return (Err (build_id.ImageFailure "invalid build ID image size"))))
    (match (build_id.begin-transcript! (&mut state) manifest profile n)
      [(Err msg) (return (Err (build_id.ImageFailure msg)))]
      [(Ok) unit])
    (let
      [cursor : build_id.Cursor
        (build_id.Cursor 0 (__tl_make-array u8 build_id.chunk-size))]
      [_ : unit (try (rewind! source (&mut cursor)))]
      [descriptor (try (locate-stream source (&mut cursor) n elf-type))]
      (try (hash-replay! (&mut state) source (&mut cursor) (& descriptor) n))
      (build_id.compare-descriptor (&mut state) (& descriptor)))))

(define (verify-source
  [source : (& s (ReplaySource image))]
  [policy : build_id.Policy]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : build_id.Verification
  (match source
    [(Frozen bytes) (build_id.verify-frozen bytes policy manifest profile)]
    [(Sequential stream) (verify-stream (& stream) policy manifest profile)]))