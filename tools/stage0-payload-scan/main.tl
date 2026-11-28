;; Count LZSS source frames and TLCH catalog envelopes in a linked binary.
(import compiler_lzss as lzss)
(import compiler_embedded_stdlib_tlci_frames as frames)
(import compiler_embedded_stdlib_tlci_codec as codec)
(import tlci_core as tlci)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.format)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)

(defstruct Totals
  (count i64)
  (raw i64)
  (tokens i64)
  (static-bytes i64))

(defenum Frame
  (Marker)
  (Invalid String)
  (Valid i64 i64 i64))

(clone.gen-clone Frame)

(defenum Tokens
  (Invalid String)
  (Valid i64))

(define (find-marker
  [data : (& (__tl_dyn-array u8))]
  [start : i64]
  [magic : (& str)]) : i64
  (let
    [offset : i64 start]
    [width : i64 (string.string-length magic)]
    [last : i64 (- (array-length data) width)]
    (while (<= offset last)
      (when
        (= (array-ref data offset) (cast 95 : u8))
        (let
          [i : i64 1]
          (while (and
            (< i width)
            (=
              (array-ref data (+ offset i))
              (cast (string.string-ref magic i) : u8)))
            (+= i 1))
          (when (= i width) (return offset))))
      (+= offset 1))
    -1))

;; Grow with decoded output so an untrusted decimal header cannot cause a large
;; allocation before any tokens have been validated. Leave room for one match
;; across each intermediate boundary and enforce the exact length on the last.
(define (decode-tokens
  [data : (& (__tl_dyn-array u8))]
  [start : i64]
  [raw : i64]) : Tokens
  (if (= raw 0)
    (Valid 0)
    (let
      [room : i64
        (if (< raw 65536)
          raw
          65536)]
      [out : (__tl_dyn-array u8) (__tl_make-array u8 room)]
      [reader : lzss.CompilerLzssReader
        (lzss.compiler-lzss-reader start (- (array-length data) start))]
      (while true
        (let
          [need : i64
            (if (= room raw)
              raw
              (- room (lzss.compiler-lzss-max-match)))]
          [error : String
            (lzss.compiler-lzss-decode-through!
              data
              (&mut reader)
              (&mut out)
              need
              (& lzss.compiler-lzss-fixed-model))]
          (when (> (string.string-length (& error)) 0) (return (Invalid error)))
          (when
            (= room raw)
            (let
              [used : i64 (/ (+ reader.consumed 7) 8)]
              (set! reader.len used)
              (return
                (if (lzss.compiler-lzss-tail-ok? data (& reader))
                  (Valid used)
                  (Invalid "nonzero padding bits")))))
          (set!
            room
            (if (> room (/ raw 2))
              raw
              (* room 2)))
          (let
            [bigger : (__tl_dyn-array u8) (__tl_make-array u8 room)]
            (byte_buf.byte-buf-copy-slots-range-into
              (&mut bigger)
              0
              (& out)
              0
              reader.produced)
            (set! out bigger))))
      (Invalid "truncated token stream"))))

(define (scan-lzss-frame [data : (& (__tl_dyn-array u8))] [header : i64]) : Frame
  (let
    [size : i64 (array-length data)]
    [expansion : i64 (lzss.compiler-lzss-max-expansion)]
    [limit : i64
      (if (> size (/ 9223372036854775807 expansion))
        9223372036854775807
        (* size expansion))]
    [pos : i64 header]
    [raw : i64 0]
    (while (< pos size)
      (let
        [byte : i64 (cast (array-ref data pos) : i64)]
        (cond
          [(and (>= byte 48) (<= byte 57))
            (let
              [digit : i64 (- byte 48)]
              (when
                (> raw (/ (- limit digit) 10))
                (return (Invalid "impossible raw length")))
              (set! raw (+ (* raw 10) digit)))]
          [(and (= byte 0) (= pos header)) (return (Marker))]
          [(and (= byte 10) (> pos header))
            (return
              (match (decode-tokens data (+ pos 1) raw)
                [(Invalid message) (Invalid message)]
                [(Valid used) (Valid raw used (+ pos 1 used))]))]
          [else (return (Invalid "malformed raw length"))]))
      (+= pos 1))
    (Invalid "truncated header frame")))

;; Production uses one build-selected group width. The size report also admits
;; envelopes from other builds, where the first completed ordinary group fixes
;; the width. Validate the stored index and stream extent for any such width.
(define (check-tlch-index
  [data : (& (__tl_dyn-array u8))]
  [start : i64]
  [index-end : i64]
  [raw : i64]
  [stream : i64]
  [count : i64]
  [groups : i64]) : String
  (let
    [model-end : i64
      (+ start (codec.compiler-embedded-stdlib-tlci-codec-group-table))]
    [group-bytes : i64 (codec.compiler-embedded-stdlib-tlci-codec-group-bytes)]
    [record-bytes : i64
      (frames.compiler-embedded-stdlib-tlci-frames-record-bytes)]
    [hash : i64 (tlci.tlci-hash-extend data 1 start (+ start 60))]
    (for [_i (iterator.range 0 8)]
      (set! hash (% (* hash 131) 2147483647)))
    (set! hash (tlci.tlci-hash-extend data hash (+ start 68) index-end))
    (unless
      (= hash (tlci.tlci-read-u64 data (+ start 60)))
      (return "index hash mismatch"))
    (when
      (> groups (/ (- index-end model-end) group-bytes))
      (return "invalid group table"))
    (let
      [directory : i64 (+ model-end (* groups group-bytes))]
      [stream-cursor : i64 0]
      [raw-cursor : i64 0]
      [record : i64 model-end]
      (while (< record directory)
        (let
          [stream-offset : i64 (tlci.tlci-read-u64 data record)]
          [stream-len : i64 (tlci.tlci-read-u64 data (+ record 8))]
          [raw-offset : i64 (tlci.tlci-read-u64 data (+ record 16))]
          [raw-len : i64 (tlci.tlci-read-u64 data (+ record 24))]
          (when
            (or
              (< stream-len 1)
              (!= stream-offset stream-cursor)
              (> stream-len (- stream stream-cursor))
              (< raw-len 0)
              (!= raw-offset raw-cursor)
              (> raw-len (- raw raw-cursor))
              (and (= record model-end) (= raw-len 0)))
            (return "invalid group table"))
          (+= stream-cursor stream-len)
          (+= raw-cursor raw-len))
        (+= record group-bytes))
      (unless
        (and (= stream-cursor stream) (= raw-cursor raw))
        (return "group ranges do not cover the stream"))
      (when
        (> count (/ (- index-end directory) record-bytes))
        (return "invalid frame bounds"))
      (let
        [names : i64 (+ directory (* count record-bytes))]
        [previous : i64 0]
        [previous-len : i64 0]
        [total : i64 0]
        [width : i64 0]
        [i : i64 0]
        (while (< i count)
          (let
            [record : i64 (+ directory (* i record-bytes))]
            [name : i64 (tlci.tlci-read-u64 data record)]
            [name-len : i64 (tlci.tlci-read-u64 data (+ record 8))]
            [raw-offset : i64 (tlci.tlci-read-u64 data (+ record 16))]
            [expanded : i64 (tlci.tlci-read-u64 data (+ record 24))]
            [group : i64 (tlci.tlci-read-u64 data (+ record 32))]
            [checksum : i64 (tlci.tlci-read-u64 data (+ record 40))]
            (when
              (or (< checksum 0) (> checksum 2147483647))
              (return "invalid frame checksum"))
            (when (and (> i 1) (= width 0) (!= group 1)) (set! width (- i 1)))
            (let
              [expected : i64
                (cond
                  [(= i 0) 0]
                  [(= width 0) 1]
                  [else (+ 1 (/ (- i 1) width))])]
              (when
                (or (!= group expected) (>= group groups))
                (return "invalid frame group")))
            (when
              (or
                (!= name (- names start))
                (< name-len 0)
                (> name-len (- index-end names))
                (if (= i 0)
                  (!= name-len 0)
                  (= name-len 0))
                (< expanded tlci.tlci-header-size)
                (> expanded (- 268435456 total))
                (!= raw-offset total))
              (return "invalid frame bounds"))
            (when
              (and
                (> i 1)
                (>=
                  (frames.compiler-embedded-stdlib-tlci-frames-name-compare
                    data
                    previous
                    previous-len
                    names
                    name-len)
                  0))
              (return "unsorted or duplicate identity"))
            (set! previous names)
            (set! previous-len name-len)
            (+= names name-len)
            (+= total expanded))
          (+= i 1))
        (when (= width 0) (set! width (- count 1)))
        (unless
          (=
            groups
            (if (= count 1)
              1
              (+ 2 (/ (- count 2) width))))
          (return "invalid group count"))
        (unless
          (and
            (= names index-end)
            (= total raw)
            (<= stream (- (array-length data) index-end)))
          (return "inconsistent index length"))
        ""))))

(define (scan-tlch-frame [data : (& (__tl_dyn-array u8))] [start : i64]) : Frame
  (let
    [remaining : i64 (- (array-length data) start)]
    [header : i64 (codec.compiler-embedded-stdlib-tlci-codec-model-start)]
    [model-end : i64 (codec.compiler-embedded-stdlib-tlci-codec-group-table)]
    (when (< remaining header) (return (Invalid "truncated envelope")))
    (let
      [raw : i64 (tlci.tlci-read-u64 data (+ start 36))]
      [index-size : i64 (tlci.tlci-read-u64 data (+ start 44))]
      [count : i64 (tlci.tlci-read-u64 data (+ start 52))]
      [stream-word : i64 (tlci.tlci-read-u64 data (+ start 68))]
      ;; A high unsigned stream length still claims an envelope. Keep it
      ;; positive through admission so the index/extent checks reject it.
      [stream : i64
        (if (< stream-word 0)
          9223372036854775807
          stream-word)]
      [groups : i64 (tlci.tlci-read-u64 data (+ start 76))]
      [record-bytes : i64
        (frames.compiler-embedded-stdlib-tlci-frames-record-bytes)]
      (when
        (or
          (<= raw 0)
          (> raw 268435456)
          (< index-size model-end)
          (> index-size remaining)
          (< count 1)
          (< stream 1)
          (< groups 1)
          (> groups count)
          (> count (/ (- index-size model-end) record-bytes)))
        (return (Marker)))
      (let
        [error : String
          (check-tlch-index
            data
            start
            (+ start index-size)
            raw
            stream
            count
            groups)]
        (if (> (string.string-length (& error)) 0)
          (Invalid error)
          (Valid raw stream (+ start index-size stream)))))))

(define (scan
  [data : (& (__tl_dyn-array u8))]
  [source : bool]
  [totals : (&mut Totals)]) : bool
  (let
    [magic : String
      (if source
        (lzss.compiler-lzss-envelope-prefix)
        (frames.compiler-embedded-stdlib-tlci-frames-prefix))]
    [header : i64
      (if source
        (string.string-length (& magic))
        (codec.compiler-embedded-stdlib-tlci-codec-model-start))]
    [cursor : i64 0]
    (while true
      (let
        [start : i64 (find-marker data cursor (& magic))]
        (when (< start 0) (return true))
        (match (if source
          (with-scratch (scan-lzss-frame data (+ start header)))
          (scan-tlch-frame data start))
          [(Marker) (set! cursor (+ start header))]
          [(Invalid error)
            (if source
              (io.print-error
                (format.format
                  "embedded stdlib LZSS at byte {}: {}\n"
                  (+ start 1)
                  error))
              (io.print-error (format.format "TLCH scanner: {}\n" error)))
            (return false)]
          [(Valid raw tokens end)
            (+= totals.count 1)
            (+= totals.raw raw)
            (+= totals.tokens tokens)
            (+= totals.static-bytes (- end start))
            (set! cursor end)])))
    true))

(define (main) : i64
  (let
    [path : String (io.arg 1)]
    [mode : String (io.arg 2)]
    [both : bool (string.eq (& mode) "both")]
    [source : bool (string.eq (& mode) "lzss")]
    [catalog : bool (string.eq (& mode) "tlch")]
    (unless
      (or both source catalog)
      (io.print-error
        (format.format "unknown stage0 payload scan mode: {}\n" mode))
      (return 2))
    (match (io.try-read-file (& path))
      [(OkIoBytes bytes)
        (let
          [data : (__tl_dyn-array u8) (byte_buf.to-array bytes)]
          [lzss-totals : Totals (Totals 0 0 0 0)]
          [tlch-totals : Totals (Totals 0 0 0 0)]
          (when
            (and (or both source) (not (scan (& data) true (&mut lzss-totals))))
            (return 1))
          (when
            (and
              (or both catalog)
              (not (scan (& data) false (&mut tlch-totals))))
            (return 1))
          (cond
            [both
              (io.println
                "{} {} {} {} {} {} {} {} {}"
                lzss-totals.count
                lzss-totals.tokens
                lzss-totals.static-bytes
                lzss-totals.count
                lzss-totals.raw
                tlch-totals.count
                tlch-totals.raw
                tlch-totals.tokens
                tlch-totals.static-bytes)]
            [source
              (io.println
                "{} {} {} {} {}"
                lzss-totals.count
                lzss-totals.tokens
                lzss-totals.static-bytes
                lzss-totals.count
                lzss-totals.raw)]
            [else
              (io.println
                "{} {} {} {}"
                tlch-totals.count
                tlch-totals.raw
                tlch-totals.tokens
                tlch-totals.static-bytes)])
          0)]
      [_
        (io.print-error
          (format.format "stage0 payload scanner: could not read {}\n" path))
        1])))