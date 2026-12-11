;; Count LZSS source frames and TLCH catalog envelopes in a linked binary. A
;; source frame marked `+` is coded after the embedded stdlib source
;; dictionary: the binary's only unmarked frame or, beside other unmarked
;; compiler payloads such as the explain catalog, the one that decodes to this
;; tree's dictionary. Compressed bytes cannot identify it, since the compiler
;; that built this scanner may parse differently from the one that wrote the
;; binary.
(import compiler_embedded_stdlib_payload_dictionary as tree_dictionary)
(import compiler_lzss as lzss)
(import compiler_embedded_stdlib_tlci_frames as frames)
(import compiler_embedded_stdlib_tlci_codec as codec)
(import tlci_core as tlci)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core)
(import stdlib.byte_le)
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
  (Valid i64 i64 i64)
  ;; raw length and token start of a frame coded after the dictionary
  (After i64 i64))

(clone.gen-clone Frame)

(defenum Tokens
  (Invalid String)
  ;; token bytes, and the output: `history` followed by the decoded bytes
  (Valid i64 (__tl_dyn-array u8)))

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
  [raw : i64]
  [history : (& (__tl_dyn-array u8))]) : Tokens
  (if (= raw 0)
    (Valid 0 (__tl_make-array u8 0))
    (let
      [base : i64 (array-length history)]
      [room : i64
        (if (< raw 65536)
          raw
          65536)]
      [out : (__tl_dyn-array u8) (__tl_make-array u8 (+ base room))]
      [reader : lzss.CompilerLzssReader
        (lzss.compiler-lzss-reader start (- (array-length data) start))]
      (byte_buf.byte-buf-copy-slots-range-into (&mut out) 0 history 0 base)
      (set! reader.produced base)
      (lzss.compiler-lzss-fixed-model-ensure!)
      (while true
        (let
          [need : i64
            (if (= room raw)
              (+ base raw)
              (- (+ base room) (lzss.compiler-lzss-max-match)))]
          [error : String
            (lzss.compiler-lzss-decode-through!
              data
              (&mut reader)
              (&mut out)
              need
              (& (array-ref lzss.compiler-lzss-fixed-model-cell 0)))]
          (when (> (string.string-length (& error)) 0) (return (Invalid error)))
          (when
            (= room raw)
            (let
              [used : i64 (/ (+ reader.consumed 7) 8)]
              (set! reader.len used)
              (return
                (if (lzss.compiler-lzss-tail-ok? data (& reader))
                  (Valid used out)
                  (Invalid "nonzero padding bits")))))
          (set!
            room
            (if (> room (/ raw 2))
              raw
              (* room 2)))
          (let
            [bigger : (__tl_dyn-array u8) (__tl_make-array u8 (+ base room))]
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
          [(and
              (= byte 43)
              (> pos header)
              (< (+ pos 1) size)
              (= (array-ref data (+ pos 1)) (cast 10 : u8)))
            (return (After raw (+ pos 2)))]
          [(and (= byte 10) (> pos header))
            (return
              (match (decode-tokens
                data
                (+ pos 1)
                raw
                (& (__tl_make-array u8 0)))
                [(Invalid message) (Invalid message)]
                [(Valid used _) (Valid raw used (+ pos 1 used))]))]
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
  [groups : i64]
  [dictionary-stream : i64]) : String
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
      [stream-cursor : i64 dictionary-stream]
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
      [dictionary : i64
        (tlci.tlci-read-u64
          data
          (+ start (codec.compiler-embedded-stdlib-tlci-codec-dictionary-field)))]
      [dictionary-stream : i64
        (tlci.tlci-read-u64
          data
          (+
            start
            (codec.compiler-embedded-stdlib-tlci-codec-dictionary-stream-field)))]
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
          (> count (/ (- index-size model-end) record-bytes))
          (< dictionary 0)
          (> dictionary 268435456)
          (< dictionary-stream 0)
          (>= dictionary-stream stream)
          (!= (= dictionary 0) (= dictionary-stream 0)))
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
            groups
            dictionary-stream)]
        (if (> (string.string-length (& error)) 0)
          (Invalid error)
          (Valid raw stream (+ start index-size stream)))))))

;; The decoded dictionary among the binary's `unmarked` frames, whose raw
;; lengths and token starts are `rows`: the only frame, or the only one that
;; decodes to this tree's dictionary.
(define (find-dictionary
  [data : (& (__tl_dyn-array u8))]
  [rows : (& (__tl_dyn-array u8))]
  [unmarked : i64]
  [after-count : i64]) : Tokens
  (let
    [none : (__tl_dyn-array u8) (__tl_make-array u8 0)]
    [dictionary : (__tl_dyn-array u8) (__tl_make-array u8 0)]
    [found : i64 0]
    [tree : (__tl_dyn-array u8)
      (match (lzss.compiler-lzss-decode
        (& tree_dictionary.payload-dictionary)
        (& none)
        1048576)
        [(lzss.CompilerLzssBytes.Ok bytes) bytes]
        [(lzss.CompilerLzssBytes.Err message) (return (Invalid message))])]
    (for [index (iterator.range 0 unmarked)]
      (match (decode-tokens
        data
        (byte_le.read-u64 rows (+ (* index 16) 8))
        (byte_le.read-u64 rows (* index 16))
        (& none))
        [(Invalid error) (return (Invalid error))]
        [(Valid _ bytes)
          (when
            (or
              (= unmarked 1)
              (and
                (= (array-length (& bytes)) (array-length (& tree)))
                (all? [k (iterator.range 0 (array-length (& tree)))]
                  (= (array-ref bytes k) (array-ref tree k)))))
            (+= found 1)
            (set! dictionary bytes))]))
    (if (= found 1)
      (Valid 0 dictionary)
      (Invalid
        (format.format
          "{} frames coded after a dictionary need one dictionary frame, found {} among {} unmarked frames"
          after-count
          found
          unmarked)))))

(define (scan
  [data : (& (__tl_dyn-array u8))]
  [source : bool]
  [totals : (&mut Totals)]) : String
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
    ;; The raw length and token start of every unmarked frame, and the frame
    ;; start, raw length and token start of every frame coded after the
    ;; dictionary.
    [unmarked : i64 0]
    [plain : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
    [after : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
    [after-count : i64 0]
    (while true
      (let
        [start : i64 (find-marker data cursor (& magic))]
        (when (< start 0) (break))
        (match (if source
          (with-scratch (scan-lzss-frame data (+ start header)))
          (scan-tlch-frame data start))
          [(Marker) (set! cursor (+ start header))]
          [(Invalid error)
            (return
              (if source
                (format.format
                  "embedded stdlib LZSS at byte {}: {}"
                  (+ start 1)
                  error)
                (format.format "TLCH scanner: {}" error)))]
          [(After raw tokens)
            (byte_le.push-u64! (&mut after) start)
            (byte_le.push-u64! (&mut after) raw)
            (byte_le.push-u64! (&mut after) tokens)
            (+= after-count 1)
            (set! cursor tokens)]
          [(Valid raw tokens end)
            (+= totals.count 1)
            (+= totals.raw raw)
            (+= totals.tokens tokens)
            (+= totals.static-bytes (- end start))
            (+= unmarked 1)
            (byte_le.push-u64! (&mut plain) raw)
            (byte_le.push-u64! (&mut plain) (- end tokens))
            (set! cursor end)])))
    (when (= after-count 0) (return ""))
    (match (find-dictionary
      data
      (& (byte_buf_core.byte-buf-builder-to-array (& plain)))
      unmarked
      after-count)
      [(Invalid error)
        (return (format.format "embedded stdlib LZSS: {}" error))]
      [(Valid _ dictionary)
        (let
          [rows : (__tl_dyn-array u8)
            (byte_buf_core.byte-buf-builder-to-array (& after))]
          [index : i64 0]
          (while (< index after-count)
            (let
              [start : i64 (byte_le.read-u64 (& rows) (* index 24))]
              [raw : i64 (byte_le.read-u64 (& rows) (+ (* index 24) 8))]
              [tokens : i64 (byte_le.read-u64 (& rows) (+ (* index 24) 16))]
              (match (decode-tokens data tokens raw (& dictionary))
                [(Invalid error)
                  (return
                    (format.format
                      "embedded stdlib LZSS at byte {}: {}"
                      (+ start 1)
                      error))]
                [(Valid used _)
                  (+= totals.count 1)
                  (+= totals.raw raw)
                  (+= totals.tokens used)
                  (+= totals.static-bytes (- (+ tokens used) start))]))
            (+= index 1))
          "")])))

(defenum ScanResult
  (Counts String)
  (ScanError String))

(define (scan-data
  [data : (& (__tl_dyn-array u8))]
  [source : bool]
  [catalog : bool]) : ScanResult
  (let
    [lzss-totals : Totals (Totals 0 0 0 0)]
    [tlch-totals : Totals (Totals 0 0 0 0)]
    (when
      source
      (let
        [error : String (scan data true (&mut lzss-totals))]
        (unless (string.eq (& error) "") (return (ScanError error)))))
    (when
      catalog
      (let
        [error : String (scan data false (&mut tlch-totals))]
        (unless (string.eq (& error) "") (return (ScanError error)))))
    (cond
      [(and source catalog)
        (Counts
          (format.format
            "{} {} {} {} {} {} {} {} {}"
            lzss-totals.count
            lzss-totals.tokens
            lzss-totals.static-bytes
            lzss-totals.count
            lzss-totals.raw
            tlch-totals.count
            tlch-totals.raw
            tlch-totals.tokens
            tlch-totals.static-bytes))]
      [source
        (Counts
          (format.format
            "{} {} {} {} {}"
            lzss-totals.count
            lzss-totals.tokens
            lzss-totals.static-bytes
            lzss-totals.count
            lzss-totals.raw))]
      [else
        (Counts
          (format.format
            "{} {} {} {}"
            tlch-totals.count
            tlch-totals.raw
            tlch-totals.tokens
            tlch-totals.static-bytes))])))

(define (scan-file [path : (& str)] [source : bool] [catalog : bool]) : ScanResult
  (match (io.try-read-file path)
    [(OkIoBytes bytes)
      (let
        [data : (__tl_dyn-array u8) (byte_buf.to-array bytes)]
        (scan-data (& data) source catalog))]
    [_
      (ScanError
        (format.format
          "stage0 payload scanner: could not read {}"
          (string.copy path)))]))

;; One result per manifest row. Scanner errors belong to their row, while a
;; malformed manifest fails the whole invocation.
(define (scan-batch-row [line : (& str)] [root : (& str)]) : bool
  (let
    [tab : i64 (string.index-of-byte line 0 (cast 9 : u8))]
    [length : i64 (string.string-length line)]
    (when
      (or
        (<= tab 0)
        (>= tab (- length 1))
        (>= (string.index-of-byte line (+ tab 1) (cast 9 : u8)) 0))
      (return false))
    (let
      [id : String (string.substring line 0 tab)]
      [name : String (string.substring line (+ tab 1) (- length (+ tab 1)))]
      [path : String (format.format "{}/{}" (string.copy root) name)]
      (match (scan-file (& path) true true)
        [(Counts counts) (io.println "{}\tok\t{}" id counts)]
        [(ScanError diagnostic) (io.println "{}\terror\t{}" id diagnostic)]))
    true))

(define (scan-batch [manifest : (& str)] [root : (& str)]) : i64
  (match (io.try-read-file manifest)
    [(OkIoBytes bytes)
      (let
        [text : String (byte_buf.to-string bytes)]
        [length : i64 (string.string-length (& text))]
        [start : i64 0]
        (while (< start length)
          (let
            [end : i64 (string.index-of-byte (& text) start (cast 10 : u8))]
            (unless
              (and
                (>= end 0)
                (with-scratch
                  (scan-batch-row
                    (string.substring-view (& text) start (- end start))
                    root)))
              (io.print-error
                "stage0 payload scanner: malformed batch manifest\n")
              (return 2))
            (set! start (+ end 1))))
        0)]
    [_
      (io.print-error
        (format.format
          "stage0 payload scanner: could not read {}\n"
          (string.copy manifest)))
      1]))

(define (fixture-fail [message : String]) : never
  (io.panic (& message)))

(define (fixture-counts
  [label : (& str)]
  [data : (& (__tl_dyn-array u8))]
  [source : bool]
  [expected : (& str)]) : unit
  (match (scan-data data source (not source))
    [(Counts actual)
      (unless
        (string.eq (& actual) expected)
        (fixture-fail
          (format.format
            "scanner fixture {}: expected {}, got {}"
            (string.copy label)
            (string.copy expected)
            actual)))]
    [(ScanError diagnostic)
      (fixture-fail
        (format.format "scanner fixture {}: {}" (string.copy label) diagnostic))]))

(define (fixture-reject
  [label : (& str)]
  [data : (& (__tl_dyn-array u8))]
  [source : bool]
  [expected : (& str)]) : unit
  (match (scan-data data source (not source))
    [(Counts _)
      (fixture-fail (format.format "scanner accepted {}" (string.copy label)))]
    [(ScanError diagnostic)
      (unless
        (string.contains (& diagnostic) expected)
        (fixture-fail
          (format.format
            "scanner fixture {}: expected {}, got {}"
            (string.copy label)
            (string.copy expected)
            diagnostic)))]))

(define (fixture-read [root : (& str)] [name : (& str)]) : (__tl_dyn-array u8)
  (let
    [path : String
      (format.format "{}/{}" (string.copy root) (string.copy name))]
    (match (io.try-read-file (& path))
      [(OkIoBytes bytes) (byte_buf.to-array bytes)]
      [_
        (fixture-fail (format.format "scanner fixture could not read {}" path))])))

(define (fixture-write
  [root : (& str)]
  [name : (& str)]
  [data : (__tl_dyn-array u8)]) : unit
  (let
    [path : String
      (format.format "{}/{}" (string.copy root) (string.copy name))]
    [bytes : byte_buf.ByteBuf (byte_buf.from-array data)]
    (match (io.try-write-file (& path) (byte_buf.as-bytes (& bytes)))
      [(OkIoUnit) unit]
      [(ErrIoUnit error) (fixture-fail (io.error-message error))])))

(define (fixture-prefix [data : (& (__tl_dyn-array u8))] [length : i64]) : (__tl_dyn-array
    u8)
  (let
    [prefix : (__tl_dyn-array u8) (__tl_make-array u8 length)]
    (byte_buf.byte-buf-copy-slots-range-into (&mut prefix) 0 data 0 length)
    prefix))

(define (fixture-concat
  [left : (& (__tl_dyn-array u8))]
  [right : (& (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [left-size : i64 (array-length left)]
    [right-size : i64 (array-length right)]
    [data : (__tl_dyn-array u8) (__tl_make-array u8 (+ left-size right-size))]
    (byte_buf.byte-buf-copy-slots-range-into (&mut data) 0 left 0 left-size)
    (byte_buf.byte-buf-copy-slots-range-into
      (&mut data)
      left-size
      right
      0
      right-size)
    data))

(define (fixture-bytes [text : (& str)]) : (__tl_dyn-array u8)
  (byte_buf.to-array (byte_buf.from-bytes (byte_buf.str-as-bytes text))))

(define (fixture-marker) : (__tl_dyn-array u8)
  (let
    [prefix : (__tl_dyn-array u8)
      (fixture-bytes (& "__typelisp_embedded_stdlib_tlss_v3__"))]
    [zero : (__tl_dyn-array u8) (__tl_make-array u8 1)]
    (fixture-concat (& prefix) (& zero))))

(define (fixture-lzss
  [first : (& (__tl_dyn-array u8))]
  [text : (& (__tl_dyn-array u8))]) : unit
  (let
    [first-size : i64 (array-length first)]
    [text-size : i64 (array-length text)]
    [first-counts : String
      (format.format "1 {} {} 1 1" (- first-size 38) first-size)]
    [text-counts : String
      (format.format "1 {} {} 1 23" (- text-size 39) text-size)]
    [two : (__tl_dyn-array u8) (fixture-concat first text)]
    [two-size : i64 (array-length (& two))]
    [two-counts : String
      (format.format "2 {} {} 2 24" (- two-size 77) two-size)]
    [marker : (__tl_dyn-array u8) (fixture-marker)]
    [constant : (__tl_dyn-array u8) (fixture-concat (& marker) first)]
    (fixture-counts (& "accept-one") first true (& first-counts))
    (fixture-counts (& "accept-text") text true (& text-counts))
    (fixture-counts (& "accept-two") (& two) true (& two-counts))
    (fixture-counts (& "marker-constant") (& constant) true (& first-counts))
    (for [cut (iterator.range 36 text-size)]
      (let
        [label : String (format.format "truncated-at-{}" cut)]
        [prefix : (__tl_dyn-array u8) (fixture-prefix text cut)]
        (fixture-reject (& label) (& prefix) true (& "truncated"))))
    (let
      [invalid : (__tl_dyn-array u8)
        (fixture-bytes
          (& "__typelisp_embedded_stdlib_tlss_v3__99999999999999999999\n"))]
      (fixture-reject
        (& "impossible-raw-length")
        (& invalid)
        true
        (& "impossible raw length")))
    (let
      [invalid : (__tl_dyn-array u8)
        (fixture-bytes (& "__typelisp_embedded_stdlib_tlss_v3__12x\n"))]
      (fixture-reject
        (& "malformed-raw-length")
        (& invalid)
        true
        (& "malformed raw length")))
    (let
      [padding : (__tl_dyn-array u8) (fixture-prefix text text-size)]
      [last : i64 (- text-size 1)]
      [byte : u8 (array-ref (& padding) last)]
      (set! (array-ref (&mut padding) last) (bit-or byte (cast 1 : u8)))
      (fixture-reject (& "nonzero-padding") (& padding) true (& "padding bits")))))

;; The header bytes of one source frame.
(define (fixture-token-start [frame : (& (__tl_dyn-array u8))]) : i64
  (match (lzss.compiler-lzss-frame frame 1048576)
    [(lzss.CompilerLzssFrame.Ok _ start _) start]
    [(lzss.CompilerLzssFrame.Err message) (fixture-fail message)]))

;; `text` as a frame of literals alone: valid bytes no encoder here writes, as
;; from a compiler whose parse differs from the one that built this scanner.
(define (fixture-literal-frame [text : (& str)]) : (__tl_dyn-array u8)
  (let
    [size : i64 (string.string-length text)]
    [tokens : (__tl_dyn-array lzss.CompilerLzssToken)
      (__tl_make-array lzss.CompilerLzssToken size)]
    [writer : lzss.CompilerLzssWriter (lzss.compiler-lzss-writer)]
    (for [k (iterator.range 0 size)]
      (set!
        (array-ref tokens k)
        (lzss.CompilerLzssToken (cast (string.string-ref text k) : i64) 1 0)))
    (lzss.compiler-lzss-fixed-model-ensure!)
    (lzss.compiler-lzss-emit
      text
      0
      (& tokens)
      (& (array-ref lzss.compiler-lzss-fixed-model-cell 0))
      (&mut writer))
    (let
      [header : String
        (format.format
          "{}{}\n"
          (lzss.compiler-lzss-envelope-prefix)
          (string.int->string size))]
      (fixture-concat
        (& (fixture-bytes (& header)))
        (& (fixture-bytes (& (lzss.compiler-lzss-finish-writer (&mut writer)))))))))

;; A frame coded after a dictionary decodes after the binary's one unmarked
;; frame, wherever that frame lies, and is rejected without exactly one unless
;; one of several unmarked frames decodes to this tree's dictionary.
(define (fixture-dictionary [first : (& (__tl_dyn-array u8))]) : unit
  (let
    [window : String (string.copy "(define (dictionary-window) : i64 42)\n")]
    [text : String (string.copy "(define (after) : i64 (dictionary-window))\n")]
    [window-frame : String (lzss.compiler-lzss-encode "" (& window))]
    [text-frame : String (lzss.compiler-lzss-encode (& window) (& text))]
    [dictionary : (__tl_dyn-array u8) (fixture-bytes (& window-frame))]
    [after : (__tl_dyn-array u8) (fixture-bytes (& text-frame))]
    [raw : i64
      (+ (string.string-length (& window)) (string.string-length (& text)))]
    [header : i64
      (+ (fixture-token-start (& dictionary)) (fixture-token-start (& after)))]
    [static : i64 (+ (array-length (& dictionary)) (array-length (& after)))]
    [counts : String
      (format.format "2 {} {} 2 {}" (- static header) static raw)]
    (fixture-counts
      (& "dictionary-before")
      (& (fixture-concat (& dictionary) (& after)))
      true
      (& counts))
    (fixture-counts
      (& "dictionary-after")
      (& (fixture-concat (& after) (& dictionary)))
      true
      (& counts))
    (fixture-reject
      (& "dictionary-missing")
      (& after)
      true
      (& "need one dictionary frame"))
    (fixture-reject
      (& "dictionary-ambiguous")
      (& (fixture-concat (& (fixture-concat (& dictionary) first)) (& after)))
      true
      (& "need one dictionary frame"))
    (let
      [own (& tree_dictionary.payload-dictionary)]
      [own-window : String
        (match (lzss.compiler-lzss-decode
          own
          (& (__tl_make-array u8 0))
          1048576)
          [(lzss.CompilerLzssBytes.Ok bytes)
            (byte_buf.to-string (byte_buf.from-array bytes))]
          [(lzss.CompilerLzssBytes.Err message) (fixture-fail message)])]
      [own-after : (__tl_dyn-array u8)
        (fixture-bytes (& (lzss.compiler-lzss-encode (& own-window) (& text))))]
      [literal : (__tl_dyn-array u8) (fixture-literal-frame (& own-window))]
      (fixture-tree-dictionary
        (& "dictionary-tree")
        (& dictionary)
        own
        (& own-after)
        (+ raw (string.string-length (& own-window))))
      ;; The scanner's own compiler need not parse as the binary's did.
      (fixture-tree-dictionary
        (& "dictionary-tree-other-parse")
        (& dictionary)
        (& literal)
        (& own-after)
        (+ raw (string.string-length (& own-window))))
      ;; Beside another unmarked frame, a duplicated dictionary and one with a
      ;; single changed byte are both rejected.
      (fixture-reject
        (& "dictionary-duplicated")
        (& (fixture-concat (& (fixture-concat own (& literal))) (& own-after)))
        true
        (& "need one dictionary frame, found 2 among 2"))
      (let
        [altered : (__tl_dyn-array u8)
          (fixture-literal-frame
            (&
              (string.append
                (string.substring
                  (& own-window)
                  0
                  (- (string.string-length (& own-window)) 1))
                "~")))]
        (fixture-reject
          (& "dictionary-altered")
          (&
            (fixture-concat
              (& (fixture-concat (& dictionary) (& altered)))
              (& own-after)))
          true
          (& "need one dictionary frame, found 0 among 2"))))))

(define (fixture-tree-dictionary
  [label : (& str)]
  [other : (& (__tl_dyn-array u8))]
  [own : (& (__tl_dyn-array u8))]
  [after : (& (__tl_dyn-array u8))]
  [raw : i64]) : unit
  (let
    [frames : (__tl_dyn-array u8)
      (fixture-concat (& (fixture-concat other own)) after)]
    [header : i64
      (+
        (fixture-token-start other)
        (fixture-token-start own)
        (fixture-token-start after))]
    [size : i64 (array-length (& frames))]
    (fixture-counts
      label
      (& frames)
      true
      (& (format.format "3 {} {} 3 {}" (- size header) size raw)))))

;; Hand-write a minimal stored model, group table, directory, names and stream.
;; The scanner must accept all tested group widths and their final partial group.
(define (fixture-v3 [count : i64] [width : i64]) : (__tl_dyn-array u8)
  (let
    [ordinary : i64 (- count 1)]
    [groups : i64 (+ 1 (/ (+ ordinary (- width 1)) width))]
    [group-table : i64 (+ 100 2207)]
    [directory : i64 (+ group-table (* groups 32))]
    [names : i64 (+ directory (* count 80))]
    [index-end : i64 (+ names ordinary)]
    [data : (__tl_dyn-array u8) (__tl_make-array u8 (+ index-end groups))]
    [magic : (__tl_dyn-array u8)
      (fixture-bytes (& "__typelisp_embedded_stdlib_tlci_v5__"))]
    (byte_buf.byte-buf-copy-slots-range-into (&mut data) 0 (& magic) 0 36)
    (byte_le.set-u64! (&mut data) 36 (* count 176))
    (byte_le.set-u64! (&mut data) 44 index-end)
    (byte_le.set-u64! (&mut data) 52 count)
    (byte_le.set-u64! (&mut data) 68 groups)
    (byte_le.set-u64! (&mut data) 76 groups)
    (for [group (iterator.range 0 groups)]
      (let
        [record : i64 (+ group-table (* group 32))]
        [first : i64
          (if (= group 0)
            0
            (+ 1 (* (- group 1) width)))]
        [remaining : i64 (- count first)]
        [length : i64
          (if (= group 0)
            1
            (if (< remaining width)
              remaining
              width))]
        (byte_le.set-u64! (&mut data) record group)
        (byte_le.set-u64! (&mut data) (+ record 8) 1)
        (byte_le.set-u64! (&mut data) (+ record 16) (* first 176))
        (byte_le.set-u64! (&mut data) (+ record 24) (* length 176))
        (set! (array-ref (&mut data) (+ index-end group)) (cast 120 : u8))))
    (for [index (iterator.range 0 count)]
      (let
        [record : i64 (+ directory (* index 80))]
        [name : i64
          (if (= index 0)
            names
            (+ names (- index 1)))]
        [group : i64
          (if (= index 0)
            0
            (+ 1 (/ (- index 1) width)))]
        (byte_le.set-u64! (&mut data) record name)
        (unless
          (= index 0)
          (byte_le.set-u64! (&mut data) (+ record 8) 1)
          (set! (array-ref (&mut data) name) (cast (+ 96 index) : u8)))
        (byte_le.set-u64! (&mut data) (+ record 16) (* index 176))
        (byte_le.set-u64! (&mut data) (+ record 24) 176)
        (byte_le.set-u64! (&mut data) (+ record 32) group)
        (byte_le.set-u64! (&mut data) (+ record 40) 1)))
    (fixture-stamp-index (&mut data))
    data))

(define (fixture-stamp-index [data : (&mut (__tl_dyn-array u8))]) : unit
  (let
    [index-end : i64 (byte_le.read-u64 (& (deref data)) 44)]
    [hash : i64
      (frames.compiler-embedded-stdlib-tlci-frames-index-hash
        (& (deref data))
        index-end)]
    (byte_le.set-u64! data 60 hash)))

(define (fixture-v3-counts
  [data : (& (__tl_dyn-array u8))]
  [count : i64]
  [groups : i64]) : unit
  (let
    [size : i64 (+ 100 2207 (* groups 32) (* count 80) (- count 1) groups)]
    [expected : String (format.format "1 {} {} {}" (* count 176) groups size)]
    (fixture-counts (& "TLCH group layout") data false (& expected))))

(define (fixture-tlch [single : (& (__tl_dyn-array u8))]) : unit
  (fixture-v3-counts single 1 1)
  (let
    [bad-hash : (__tl_dyn-array u8)
      (fixture-prefix single (array-length single))]
    [directory : i64 (+ 100 2207 32)]
    (set! (array-ref (&mut bad-hash) directory) (cast 88 : u8))
    (fixture-reject
      (& "index-hash")
      (& bad-hash)
      false
      (& "index hash mismatch"))
    (set! (array-ref (&mut bad-hash) directory) (array-ref single directory))
    (set! (array-ref (&mut bad-hash) (+ directory 8)) (cast 88 : u8))
    (fixture-reject
      (& "index-hash-record")
      (& bad-hash)
      false
      (& "index hash mismatch")))
  (let
    [bad-stream : (__tl_dyn-array u8)
      (fixture-prefix single (array-length single))]
    (set! (array-ref (&mut bad-stream) 75) (cast 128 : u8))
    (fixture-stamp-index (&mut bad-stream))
    (fixture-reject
      (& "impossible-stream-length")
      (& bad-stream)
      false
      (& "group ranges do not cover the stream")))
  (let
    [partial : (__tl_dyn-array u8) (fixture-v3 18 16)]
    [singleton : (__tl_dyn-array u8) (fixture-v3 4 1)]
    [pairs : (__tl_dyn-array u8) (fixture-v3 6 2)]
    [directory : i64 (+ 100 2207 (* 4 32))]
    (fixture-v3-counts (& partial) 18 3)
    (fixture-v3-counts (& singleton) 4 4)
    (fixture-v3-counts (& pairs) 6 4)
    (byte_le.set-u64! (&mut pairs) (+ directory (* 4 80) 32) 3)
    (fixture-stamp-index (&mut pairs))
    (fixture-reject
      (& "nonuniform-frame-groups")
      (& pairs)
      false
      (& "invalid frame group"))
    (byte_le.set-u64! (&mut pairs) (+ directory (* 4 80) 32) 2)
    (byte_le.set-u64! (&mut pairs) (+ directory (* 3 80) 32) 1)
    (byte_le.set-u64! (&mut pairs) (+ directory (* 5 80) 32) 2)
    (fixture-stamp-index (&mut pairs))
    (fixture-reject
      (& "unreferenced-final-group")
      (& pairs)
      false
      (& "invalid group count"))))

(define (verify-fixtures [root : (& str)]) : i64
  (let
    [first : (__tl_dyn-array u8) (fixture-read root (& "frame-a"))]
    [text : (__tl_dyn-array u8) (fixture-read root (& "frame-text"))]
    [aaaa : (__tl_dyn-array u8) (fixture-read root (& "frame-aaaa"))]
    [second : (__tl_dyn-array u8) (fixture-read root (& "frame-b"))]
    [single : (__tl_dyn-array u8) (fixture-v3 1 16)]
    [two : (__tl_dyn-array u8) (fixture-concat (& first) (& aaaa))]
    [layout-missing : (__tl_dyn-array u8) (fixture-concat (& first) (& second))]
    (fixture-lzss (& first) (& text))
    (fixture-dictionary (& first))
    (fixture-tlch (& single))
    (fixture-write root (& "analyzer-extra") (fixture-concat (& two) (& first)))
    (fixture-write root (& "analyzer-zero") (fixture-marker))
    (fixture-write
      root
      (& "analyzer-layout-complete")
      (fixture-concat (& layout-missing) (& aaaa)))
    (fixture-write
      root
      (& "analyzer-envelope")
      (fixture-concat (& two) (& single)))
    (fixture-write root (& "analyzer-layout-missing") layout-missing)
    (fixture-write root (& "analyzer-two") two)
    0))

(define (main) : i64
  (let
    [path : String (io.arg 1)]
    [mode : String (io.arg 2)]
    [both : bool (string.eq (& mode) "both")]
    [source : bool (string.eq (& mode) "lzss")]
    [catalog : bool (string.eq (& mode) "tlch")]
    (when (string.eq (& mode) "fixtures") (return (verify-fixtures (& path))))
    (when
      (string.eq (& mode) "batch")
      (let
        [root : String (io.arg 3)]
        (return (scan-batch (& path) (& root)))))
    (unless
      (or both source catalog)
      (io.print-error
        (format.format "unknown stage0 payload scan mode: {}\n" mode))
      (return 2))
    (match (scan-file (& path) (or both source) (or both catalog))
      [(Counts counts)
        (io.println "{}" counts)
        0]
      [(ScanError diagnostic)
        (io.print-error (format.format "{}\n" diagnostic))
        1])))