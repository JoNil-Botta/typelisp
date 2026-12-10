;; Indexed catalog deployment: one stored model, one surface, independently
;; loadable native images, and one token stream split into groups so a reader
;; expands only the group holding the frame it needs.
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.byte_buf_core as buf)
(import compiler_embedded_stdlib_tlci_codec as codec)
(import compiler_lzss as lzss)
(import compiler_tli_codec as tli_codec)
(import tlci_core as tlci)

(defstruct CompilerEmbeddedStdlibTlciFrames
  (raw-len i64)
  (count i64)
  (index-end i64)
  (groups i64)
  (directory i64)
  ;; The shared dictionary's length, stored raw at stream offset zero; its
  ;; stream length equals it.
  (dictionary-len i64)
  (dictionary-stream i64))

(defenum ResultCompilerEmbeddedStdlibTlciFrames
  (:must-use)
  (Err String)
  (Ok CompilerEmbeddedStdlibTlciFrames))

(defenum ResultCompilerEmbeddedStdlibTlciFramesImages
  (:must-use)
  (Err String)
  (Ok (__tl_dyn-array (__tl_dyn-array u8))))

;; One group's expanded bytes, starting at its first frame.
(defenum ResultCompilerEmbeddedStdlibTlciFramesGroup
  (:must-use)
  (Err String)
  (Ok (__tl_dyn-array u8)))

(define (compiler-embedded-stdlib-tlci-frames-prefix) : String
  (codec.compiler-embedded-stdlib-tlci-codec-prefix))

(define (compiler-embedded-stdlib-tlci-frames-record-bytes) : i64
  (codec.compiler-embedded-stdlib-tlci-codec-record-bytes))

(define (compiler-embedded-stdlib-tlci-frames-group-record [group : i64]) : i64
  (+
    (codec.compiler-embedded-stdlib-tlci-codec-group-table)
    (* group (codec.compiler-embedded-stdlib-tlci-codec-group-bytes))))

(define (compiler-embedded-stdlib-tlci-frames-group-of [index : i64]) : i64
  (codec.compiler-embedded-stdlib-tlci-codec-group-of index))

(define (compiler-embedded-stdlib-tlci-frames-record
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [index : i64]) : i64
  (+
    catalog.directory
    (* index (compiler-embedded-stdlib-tlci-frames-record-bytes))))

(define (compiler-embedded-stdlib-tlci-frames-index-hash
  [payload : (& payload (__tl_dyn-array u8))]
  [end : i64]) : i64
  (let
    [hash : i64 (tlci.tlci-hash-extend payload 1 0 60)]
    (for [_i (iterator.range 0 8)]
      (set! hash (% (* hash 131) 2147483647)))
    (tlci.tlci-hash-extend payload hash 68 end)))

(define (compiler-embedded-stdlib-tlci-frames-name-compare
  [payload : (& payload (__tl_dyn-array u8))]
  [left : i64]
  [left-len : i64]
  [right : i64]
  [right-len : i64]) : i64
  (let
    [i : i64 0]
    [order : i64 0]
    (while (and (= order 0) (< i left-len) (< i right-len))
      (set!
        order
        (-
          (cast (array-ref payload (+ left i)) : i64)
          (cast (array-ref payload (+ right i)) : i64)))
      (+= i 1))
    (if (= order 0)
      (- left-len right-len)
      order)))

;; Validate the whole index and the group table before allocating anything: the
;; group ranges must be contiguous, byte-aligned, and cover exactly the frames
;; and the stream. The runtime envelope is the compiler's own `.rodata`, so the
;; build-time verifier runs this and `-expand` (index hash, frame digests) and
;; the compiler reads only `-header`.
(define (compiler-embedded-stdlib-tlci-frames-parse
  [payload : (& payload (__tl_dyn-array u8))]
  [raw-limit : i64]) : ResultCompilerEmbeddedStdlibTlciFrames
  (let
    [len : i64 (array-length payload)]
    (when
      (or
        (< raw-limit 0)
        (< len (codec.compiler-embedded-stdlib-tlci-codec-group-table)))
      (return
        (Err "embedded stdlib tlci frames: truncated header or invalid limit")))
    (unless
      (codec.compiler-embedded-stdlib-tlci-codec-prefix?
        payload
        (compiler-embedded-stdlib-tlci-frames-prefix))
      (return (Err "embedded stdlib tlci frames: bad prefix or version")))
    (let
      [raw-len : i64 (tlci.tlci-read-u64 payload 36)]
      [index-end : i64 (tlci.tlci-read-u64 payload 44)]
      [count : i64 (tlci.tlci-read-u64 payload 52)]
      [stream-bytes : i64 (tlci.tlci-read-u64 payload 68)]
      [groups : i64 (tlci.tlci-read-u64 payload 76)]
      [dictionary-len : i64
        (tlci.tlci-read-u64
          payload
          (codec.compiler-embedded-stdlib-tlci-codec-dictionary-field))]
      [dictionary-stream : i64
        (tlci.tlci-read-u64
          payload
          (codec.compiler-embedded-stdlib-tlci-codec-dictionary-stream-field))]
      [directory : i64
        (codec.compiler-embedded-stdlib-tlci-codec-directory groups)]
      (when
        (or
          (< raw-len 0)
          (> raw-len raw-limit)
          (< count 1)
          (!=
            groups
            (codec.compiler-embedded-stdlib-tlci-codec-group-count count))
          (< index-end directory)
          (> index-end len)
          (< stream-bytes 1)
          (> stream-bytes (- len index-end))
          (< dictionary-len 0)
          (> dictionary-len raw-limit)
          (< dictionary-stream 0)
          (> dictionary-stream stream-bytes)
          (!= dictionary-stream dictionary-len)
          (>
            count
            (/
              (- index-end directory)
              (compiler-embedded-stdlib-tlci-frames-record-bytes))))
        (return (Err "embedded stdlib tlci frames: invalid index bounds")))
      ;; Group table: contiguous byte ranges after the dictionary, contiguous
      ;; raw ranges, the first group exactly frame zero, and the last group
      ;; ending at the stream end.
      (let
        [stream-cursor : i64 dictionary-stream]
        [raw-cursor : i64 0]
        [group : i64 0]
        (while (< group groups)
          (let
            [record : i64
              (compiler-embedded-stdlib-tlci-frames-group-record group)]
            [stream : i64 (tlci.tlci-read-u64 payload record)]
            [stream-len : i64 (tlci.tlci-read-u64 payload (+ record 8))]
            [raw : i64 (tlci.tlci-read-u64 payload (+ record 16))]
            [raw-group-len : i64 (tlci.tlci-read-u64 payload (+ record 24))]
            (when
              (or
                (< stream-len 1)
                (!= stream stream-cursor)
                (> (+ stream stream-len) stream-bytes)
                (< raw-group-len 0)
                (!= raw raw-cursor)
                (> (+ raw raw-group-len) raw-len)
                (if (= group 0)
                  (= raw-group-len 0)
                  false))
              (return (Err "embedded stdlib tlci frames: invalid group table")))
            (+= stream-cursor stream-len)
            (+= raw-cursor raw-group-len))
          (set! group (+ group 1)))
        (unless
          (and (= stream-cursor stream-bytes) (= raw-cursor raw-len))
          (return
            (Err
              "embedded stdlib tlci frames: group ranges do not cover the stream"))))
      (let
        [name-cursor : i64
          (+
            directory
            (* count (compiler-embedded-stdlib-tlci-frames-record-bytes)))]
        [total : i64 0]
        [previous-name : i64 0]
        [previous-len : i64 0]
        (for [index (iterator.range 0 count)]
          (let
            [record : i64
              (+
                directory
                (* index (compiler-embedded-stdlib-tlci-frames-record-bytes)))]
            [name : i64 (tlci.tlci-read-u64 payload record)]
            [name-len : i64 (tlci.tlci-read-u64 payload (+ record 8))]
            [raw-offset : i64 (tlci.tlci-read-u64 payload (+ record 16))]
            [raw : i64 (tlci.tlci-read-u64 payload (+ record 24))]
            [group : i64 (tlci.tlci-read-u64 payload (+ record 32))]
            [checksum : i64 (tlci.tlci-read-u64 payload (+ record 40))]
            (when
              (or
                (!= name name-cursor)
                (< name-len 0)
                (> name-len (- index-end name-cursor))
                (if (= index 0)
                  (!= name-len 0)
                  (= name-len 0))
                (< raw tlci.tlci-header-size)
                (> raw (- raw-limit total))
                (!= raw-offset total)
                (!= group (compiler-embedded-stdlib-tlci-frames-group-of index))
                (< checksum 0)
                (> checksum 2147483647))
              (return (Err "embedded stdlib tlci frames: invalid frame bounds")))
            (when
              (and
                (> index 1)
                (>=
                  (compiler-embedded-stdlib-tlci-frames-name-compare
                    payload
                    previous-name
                    previous-len
                    name
                    name-len)
                  0))
              (return
                (Err
                  "embedded stdlib tlci frames: unsorted or duplicate identity")))
            (+= total raw)
            (+= name-cursor name-len)
            (set! previous-name name)
            (set! previous-len name-len)))
        (unless
          (and (= name-cursor index-end) (= total raw-len))
          (return
            (Err
              "embedded stdlib tlci frames: trailing bytes or raw length mismatch")))
        (Ok (compiler-embedded-stdlib-tlci-frames-header payload))))))

;; The header of an envelope `-parse` has accepted, read without checking it
;; again: the compiler's own `.rodata` was parsed when the build verified it.
(define (compiler-embedded-stdlib-tlci-frames-header
  [payload : (& payload (__tl_dyn-array u8))]) : CompilerEmbeddedStdlibTlciFrames
  (let
    [groups : i64 (tlci.tlci-read-u64 payload 76)]
    (CompilerEmbeddedStdlibTlciFrames
      (tlci.tlci-read-u64 payload 36)
      (tlci.tlci-read-u64 payload 52)
      (tlci.tlci-read-u64 payload 44)
      groups
      (codec.compiler-embedded-stdlib-tlci-codec-directory groups)
      (tlci.tlci-read-u64
        payload
        (codec.compiler-embedded-stdlib-tlci-codec-dictionary-field))
      (tlci.tlci-read-u64
        payload
        (codec.compiler-embedded-stdlib-tlci-codec-dictionary-stream-field)))))

;; The shared dictionary every group is coded after. It is stored raw at the
;; start of the stream, so a reader copies it instead of expanding it.
(define (compiler-embedded-stdlib-tlci-frames-dictionary
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]) : (__tl_dyn-array
    u8)
  (tlci.tlci-slice-bytes payload catalog.index-end catalog.dictionary-len))

(define (compiler-embedded-stdlib-tlci-frames-name
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [index : i64]) : String
  (let
    [record : i64 (compiler-embedded-stdlib-tlci-frames-record catalog index)]
    (tlci.tlci-bytes->string
      payload
      (tlci.tlci-read-u64 payload record)
      (tlci.tlci-read-u64 payload (+ record 8)))))

;; Compare frame `index`'s stored name with `name`: negative, zero or positive,
;; as the catalog's sorted order defines it.
(define (compiler-embedded-stdlib-tlci-frames-name-order
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [index : i64]
  [name : (& name str)]) : i64
  (let
    [record : i64 (compiler-embedded-stdlib-tlci-frames-record catalog index)]
    [offset : i64 (tlci.tlci-read-u64 payload record)]
    [name-len : i64 (tlci.tlci-read-u64 payload (+ record 8))]
    [len : i64 (string.string-length name)]
    [i : i64 0]
    [order : i64 0]
    (while (and (= order 0) (< i name-len) (< i len))
      (set!
        order
        (-
          (cast (array-ref payload (+ offset i)) : i64)
          (cast (string.string-ref name i) : i64)))
      (+= i 1))
    (if (= order 0)
      (- name-len len)
      order)))

(define (compiler-embedded-stdlib-tlci-frames-find
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [name : (& name str)]) : i64
  (let
    [lo : i64 1]
    [hi : i64 catalog.count]
    (while (< lo hi)
      (let
        [mid : i64 (+ lo (/ (- hi lo) 2))]
        [order : i64
          (compiler-embedded-stdlib-tlci-frames-name-order
            payload
            catalog
            mid
            name)]
        (cond
          [(= order 0) (return mid)]
          [(< order 0) (set! lo (+ mid 1))]
          [else (set! hi mid)])))
    -1))

;; Frame `index`'s raw length and offset inside its group.
(define (compiler-embedded-stdlib-tlci-frames-frame-offset
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [index : i64]) : i64
  (let
    [record : i64 (compiler-embedded-stdlib-tlci-frames-record catalog index)]
    [group-record : i64
      (compiler-embedded-stdlib-tlci-frames-group-record
        (compiler-embedded-stdlib-tlci-frames-group-of index))]
    (-
      (tlci.tlci-read-u64 payload (+ record 16))
      (tlci.tlci-read-u64 payload (+ group-record 16)))))

(define (compiler-embedded-stdlib-tlci-frames-frame-length
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [index : i64]) : i64
  (let
    [record : i64 (compiler-embedded-stdlib-tlci-frames-record catalog index)]
    (tlci.tlci-read-u64 payload (+ record 24))))

;; The SHA-256 of frame `index`'s expanded image, as the encoder recorded it.
(define (compiler-embedded-stdlib-tlci-frames-frame-sha256
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [index : i64]) : (Array u8 32)
  (let
    [start : i64
      (+
        (compiler-embedded-stdlib-tlci-frames-record catalog index)
        (codec.compiler-embedded-stdlib-tlci-codec-record-sha256-offset))]
    [digest : (Array u8 32) (make-array u8 32)]
    (for [byte (iterator.range 0 32)]
      (set! (array-ref digest byte) (array-ref payload (+ start byte))))
    digest))

;; Expand one group of frames, or only the prefix of it that ends at
;; `raw-limit` (a caller that needs one early frame then pays for that frame).
(define (compiler-embedded-stdlib-tlci-frames-decode-group-prefix
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [group : i64]
  [dictionary : (& dictionary (__tl_dyn-array u8))]
  [raw-limit : i64]
  [model : (& model lzss.CompilerLzssModel)]) : ResultCompilerEmbeddedStdlibTlciFramesGroup
  (when
    (or (< group 0) (>= group catalog.groups))
    (return (Err "embedded stdlib tlci frames: invalid group")))
  (let
    [record : i64 (compiler-embedded-stdlib-tlci-frames-group-record group)]
    [stream : i64 (tlci.tlci-read-u64 payload record)]
    [stream-len : i64 (tlci.tlci-read-u64 payload (+ record 8))]
    [raw-group-len : i64 (tlci.tlci-read-u64 payload (+ record 24))]
    [raw-needed : i64
      (if (and (> raw-limit 0) (< raw-limit raw-group-len))
        raw-limit
        raw-group-len)]
    (when
      (> (+ stream stream-len) (- (array-length payload) catalog.index-end))
      (return (Err "embedded stdlib tlci frames: truncated group")))
    (match (codec.compiler-embedded-stdlib-tlci-codec-decode-group-prefix
      payload
      (+ catalog.index-end stream)
      dictionary
      raw-needed
      (> raw-limit 0)
      model)
      [(Err message) (Err message)]
      [(Ok bytes)
        ;; A soft prefix holds at least its length; the token that crossed the
        ;; limit may have written up to a whole match past it.
        (when
          (if (> raw-limit 0)
            (< (array-length bytes) raw-needed)
            (!= (array-length bytes) raw-needed))
          (return (Err "embedded stdlib tlci frames: group length mismatch")))
        (Ok bytes)])))

;; Expand every frame once, in index order, checking each checksum.
(define (compiler-embedded-stdlib-tlci-frames-decode-images
  [payload : (& payload (__tl_dyn-array u8))]
  [catalog : (& catalog CompilerEmbeddedStdlibTlciFrames)]
  [model : (& model lzss.CompilerLzssModel)]) : ResultCompilerEmbeddedStdlibTlciFramesImages
  (let
    [images : (__tl_dyn-array (__tl_dyn-array u8))
      (__tl_make-array (__tl_dyn-array u8) catalog.count)]
    [dictionary : (__tl_dyn-array u8)
      (compiler-embedded-stdlib-tlci-frames-dictionary payload catalog)]
    [index : i64 0]
    [group : i64 0]
    (while (< group catalog.groups)
      (let
        [bytes
          (try
            (compiler-embedded-stdlib-tlci-frames-decode-group-prefix
              payload
              catalog
              group
              (& dictionary)
              0
              model))]
        [first : i64
          (codec.compiler-embedded-stdlib-tlci-codec-group-first group)]
        [last : i64
          (let
            [end : i64
              (if (= group 0)
                (+ first 1)
                (+
                  first
                  (codec.compiler-embedded-stdlib-tlci-codec-group-frames)))]
            (if (< end catalog.count)
              end
              catalog.count))]
        (set! index first)
        (while (< index last)
          (let
            [offset : i64
              (compiler-embedded-stdlib-tlci-frames-frame-offset
                payload
                catalog
                index)]
            [raw : i64
              (compiler-embedded-stdlib-tlci-frames-frame-length
                payload
                catalog
                index)]
            [record : i64
              (compiler-embedded-stdlib-tlci-frames-record catalog index)]
            [expected : i64 (tlci.tlci-read-u64 payload (+ record 40))]
            [frame : (__tl_dyn-array u8)
              (tlci.tlci-slice-bytes (& bytes) offset raw)]
            (unless
              (= (tlci.tlci-read-u64 (& frame) 48) expected)
              (return
                (Err
                  "embedded stdlib tlci frames: frame checksum identity mismatch")))
            (unless
              (tli_codec.tli-digest-eq?
                (&
                  (tli_codec.tli-module-digest
                    (& frame)
                    0
                    (array-length (& frame))))
                (&
                  (compiler-embedded-stdlib-tlci-frames-frame-sha256
                    payload
                    catalog
                    index)))
              (return
                (Err "embedded stdlib tlci frames: frame SHA-256 mismatch")))
            (set! (array-ref images index) frame))
          (set! index (+ index 1))))
      (set! group (+ group 1)))
    (Ok images)))

;; Parse the envelope, check its index hash, expand every frame and rebuild the
;; ordinary catalog.
(define (compiler-embedded-stdlib-tlci-frames-expand
  [payload : (& payload (__tl_dyn-array u8))]
  [raw-limit : i64]) : tlci.ResultTlciBytes
  (let
    [catalog
      (try (compiler-embedded-stdlib-tlci-frames-parse payload raw-limit))]
    [_
      (unless
        (=
          (tlci.tlci-read-u64 payload 60)
          (compiler-embedded-stdlib-tlci-frames-index-hash
            payload
            catalog.index-end))
        (return (Err "embedded stdlib tlci frames: index hash mismatch")))]
    [model (try (codec.compiler-embedded-stdlib-tlci-codec-model payload))]
    [images
      (try
        (compiler-embedded-stdlib-tlci-frames-decode-images
          payload
          catalog
          (& model)))]
    [names : (__tl_dyn-array String)
      (__tl_make-array String (- catalog.count 1))]
    (for [index (iterator.range 0 (- catalog.count 1))]
      (set!
        (array-ref names index)
        (compiler-embedded-stdlib-tlci-frames-name payload catalog (+ index 1))))
    (compiler-embedded-stdlib-tlci-frames-aggregate (& images) (& names))))

;; Recreate a canonical ordinary TLCI catalog for inspection and byte parity.
;; Runtime macro lookup maps just one original frame, never this aggregate.
(define (compiler-embedded-stdlib-tlci-frames-aggregate
  [images : (& images (__tl_dyn-array (__tl_dyn-array u8)))]
  [names : (& names (__tl_dyn-array String))]) : tlci.ResultTlciBytes
  (unless
    (and
      (> (array-length images) 0)
      (= (array-length images) (+ (array-length names) 1)))
    (return (Err "embedded stdlib tlci frames: inconsistent image/name count")))
  (let
    [surface (try (tlci.tlci-parse-image (& (array-ref images 0)) false))]
    [count : i64 (array-length names)]
    [code : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [fixups : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [import-records : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [import-names : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [import-count : i64 0]
    [fixup-count : i64 0]
    [entries : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (unless
      (and
        (= (array-length surface.code) 0)
        (= (array-length surface.fixups) 0)
        (= (array-length surface.entries) 0)
        (= (array-length surface.symbols) 0)
        (= (array-length surface.imports) 0))
      (return
        (Err "embedded stdlib tlci frames: surface contains native sections")))
    (for [index (iterator.range 0 count)]
      (let
        [raw : (& images (__tl_dyn-array u8))
          (& (array-ref images (+ index 1)))]
        [image (try (tlci.tlci-parse-image raw false))]
        [old-base : i64 (tlci.tlci-read-u64 raw 88)]
        [new-base : i64 code.len]
        [table : i64
          (if (=
            (array-length image.entries)
            tlci.tlci-section-entry-record-size)
            (tlci.tlci-read-u64 (& image.entries) 16)
            -1)]
        (unless
          (and
            (= image.host-platform surface.host-platform)
            (= image.callback-abi-version surface.callback-abi-version)
            (string.eq image.compiler-build-hash surface.compiler-build-hash)
            (string.eq image.metadata.version surface.metadata.version)
            (string.eq
              image.metadata.package-name
              surface.metadata.package-name)
            (string.eq
              image.metadata.package-version
              surface.metadata.package-version)
            (= (array-length image.rodata) 0)
            (= (array-length image.entries) tlci.tlci-section-entry-record-size)
            (>= table 0)
            (<= table (- (array-length image.code) 40))
            (= (tlci.tlci-read-u64 (& image.code) table) 1))
          (return
            (Err "embedded stdlib tlci frames: inconsistent native image")))
        (let
          [name-offset : i64
            (- (tlci.tlci-read-u64 (& image.code) (+ table 8)) old-base)]
          [name-len : i64 (tlci.tlci-read-u64 (& image.code) (+ table 16))]
          [function : i64
            (- (tlci.tlci-read-u64 (& image.code) (+ table 24)) old-base)]
          (unless
            (and
              (>= function 0)
              (< function (array-length image.code))
              (>= name-offset 0)
              (>= name-len 0)
              (<= name-offset (array-length image.code))
              (<= name-len (- (array-length image.code) name-offset))
              (string.eq
                (tlci.tlci-bytes->string (& image.code) name-offset name-len)
                (array-ref names index)))
            (return
              (Err "embedded stdlib tlci frames: native identity mismatch"))))
        (set!
          (array-ref entries index)
          (+
            new-base
            (- (tlci.tlci-read-u64 (& image.code) (+ table 24)) old-base)))
        (for [slot (iterator.range 0 (/ (array-length image.fixups) 8))]
          (let
            [old-slot : i64
              (- (tlci.tlci-read-u64 (& image.fixups) (* slot 8)) old-base)]
            (unless
              (and
                (>= old-slot 0)
                (<= old-slot (- (array-length image.code) 8)))
              (return
                (Err "embedded stdlib tlci frames: fixup outside native code")))
            (let
              [target : i64
                (- (tlci.tlci-read-u64 (& image.code) old-slot) old-base)]
              (unless
                (and (>= target 0) (< target (array-length image.code)))
                (return
                  (Err
                    "embedded stdlib tlci frames: fixup target outside native code")))
              (tlci.tlci-set-u64!
                (&mut image.code)
                old-slot
                (+ new-base target)))
            (tlci.tlci-push-u64! (&mut fixups) (+ new-base old-slot))
            (+= fixup-count 1)))
        (for [slot
          (iterator.range 0 (tlci.tlci-import-section-count (& image.imports)))]
          (let
            [record : i64 (+ 8 (* slot 24))]
            [offset : i64 (tlci.tlci-read-u64 (& image.imports) (+ record 8))]
            [len : i64 (tlci.tlci-read-u64 (& image.imports) (+ record 16))]
            (tlci.tlci-push-u64!
              (&mut import-records)
              (+
                new-base
                (- (tlci.tlci-read-u64 (& image.imports) record) old-base)))
            (tlci.tlci-push-u64! (&mut import-records) import-names.len)
            (tlci.tlci-push-u64! (&mut import-records) len)
            (buf.byte-buf-builder-append-array-range
              (&mut import-names)
              (& image.imports)
              offset
              len)
            (+= import-count 1)))
        (buf.byte-buf-builder-append-array-range
          (&mut code)
          (& image.code)
          0
          (array-length image.code))
        (while (!= (% code.len 8) 0)
          (buf.byte-buf-builder-push (&mut code) (cast 0 : u8)))))
    (let
      [imports : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
      [records : (__tl_dyn-array u8)
        (buf.byte-buf-builder-to-array (& import-records))]
      (when
        (> import-count 0)
        (tlci.tlci-push-u64! (&mut imports) import-count)
        (for [index (iterator.range 0 import-count)]
          (let
            [record : i64 (* index 24)]
            (tlci.tlci-set-u64!
              (&mut records)
              (+ record 8)
              (+
                8
                (* import-count 24)
                (tlci.tlci-read-u64 (& records) (+ record 8))))))
        (buf.byte-buf-builder-append-array-range
          (&mut imports)
          (& records)
          0
          (array-length records))
        (buf.byte-buf-builder-append-array-range
          (&mut imports)
          (& import-names.slots)
          0
          import-names.len))
      (let
        [fixup-bytes : (__tl_dyn-array u8)
          (buf.byte-buf-builder-to-array (& fixups))]
        [offsets : (__tl_dyn-array i64) (__tl_make-array i64 fixup-count)]
        (for [index (iterator.range 0 fixup-count)]
          (set!
            (array-ref offsets index)
            (tlci.tlci-read-u64 (& fixup-bytes) (* index 8))))
        (tlci.tlci-emit-native-package-image
          (& surface.metadata)
          surface.compiler-build-hash
          surface.host-platform
          (&
            (tlci.TlciNativePackageInput
              surface.rodata
              (buf.byte-buf-builder-to-array (& code))
              (buf.byte-buf-builder-to-array (& imports))
              offsets
              fixup-count
              (clone.deep (deref names))
              entries
              count)))))))