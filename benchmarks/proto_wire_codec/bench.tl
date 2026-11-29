;# benchmarks/proto_wire_codec/bench.tl - Protobuf-style binary wire codec.
;#
;# Equivalent to benchmarks/proto_wire_codec/baseline.c. Allocates reusable
;# batches of nested structured messages (TelemetryEnvelope -> RequestHeader +
;# repeated MetricSample) and reusable wire byte buffers. Each round perturbs
;# the batch deterministically, encodes all messages into a framed protobuf wire
;# stream covering LEB128 u64/i64 varints, ZigZag sint64, fixed64 and IEEE-754
;# f64 (via math.f64-to-bits / math.f64-from-bits), packed repeated i32,
;# length-delimited strings and raw bytes, and nested submessages, decodes the
;# wire stream into a zeroed destination batch, re-encodes the decoded batch into
;# a second reusable buffer, asserts field-exact and byte-exact roundtrip
;# invariants, and prints a wrapping 64-bit FNV-1a checksum.
(import stdlib.io)
(import stdlib.math)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector u8 core) as u8vec)

(define pw-hash-basis : u64
  0xcbf29ce484222325)
(define pw-hash-prime : u64
  1099511628211)
(define pw-wt-varint : u64
  0)
(define pw-wt-fixed64 : u64
  1)
(define pw-wt-len : u64
  2)
(define pw-max-str : i64
  32)
(define pw-max-tok : i64
  32)
(define pw-max-pay : i64
  40)
(define pw-max-packed : i64
  12)
(define pw-wire-stride : i64
  768)

(defstruct MetricSample
  (sample-id u64)
  (delta-ns i64)
  (value f64)
  (flags-mask u64)
  (bucket-len i32)
  (sample-tag i32)
  (buckets (Array i32 12)))

(defstruct RequestHeader
  (seq-num i64)
  (clock-skew i64)
  (svc-len i32)
  (tok-len i32)
  (svc (Array u8 32))
  (tok (Array u8 32)))

(defstruct TelemetryEnvelope
  (envelope-id u64)
  (tenant-offset i64)
  (priority-bias i64)
  (cpu-load f64)
  (trace-hash u64)
  (header RequestHeader)
  (sample0 MetricSample)
  (sample1 MetricSample)
  (code-len i32)
  (region-len i32)
  (payload-len i32)
  (sample-count i32)
  (codes (Array i32 12))
  (region (Array u8 32))
  (payload (Array u8 40)))

(import (vector.vector TelemetryEnvelope core) as envvec)

(defstruct Cursor
  (pos i64))

(define (pw-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) pw-hash-prime))

(define (pw-next-rng [state : u64]) : u64
  (+ (* state 6364136223846793005) 1442695040888963407))

(define (pw-zigzag-encode [v : i64]) : u64
  (let
    [uv : u64 (cast v : u64)]
    (bit-xor (shl uv 1) (- (cast 0 : u64) (shr uv 63)))))

(define (pw-zigzag-decode [zz : u64]) : i64
  (cast (bit-xor (shr zz 1) (- (cast 0 : u64) (bit-and zz 1))) : i64))

(define (pw-encode-varint [buf : (&mut (Slice u8))] [pos : i64] [val : u64]) : i64
  (let
    [v : u64 val]
    [p : i64 pos]
    (while (>= v 128)
      (set! (array-ref buf p) (cast (bit-or (bit-and v 127) 128) : u8))
      (set! v (shr v 7))
      (set! p (+ p 1)))
    (set! (array-ref buf p) (cast v : u8))
    (+ p 1)))

(define (pw-decode-varint
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]) : u64
  (let
    [res : u64 0]
    [shift : u64 0]
    (while (< cur.pos end)
      (let
        [b : u8 (array-ref buf cur.pos)]
        (set! cur.pos (+ cur.pos 1))
        (when
          (and (= shift 63) (> b 1))
          (io.panic "proto_wire_codec: varint overflow"))
        (set! res (bit-or res (shl (cast (bit-and b 127) : u64) shift)))
        (when (= (bit-and b 128) 0) (return res))
        (set! shift (+ shift 7))
        (when (>= shift 64) (io.panic "proto_wire_codec: varint too long"))))
    (io.panic "proto_wire_codec: truncated varint")))

(define (pw-encode-fixed64 [buf : (&mut (Slice u8))] [pos : i64] [val : u64]) : i64
  (set! (array-ref buf pos) (cast (bit-and val 255) : u8))
  (set! (array-ref buf (+ pos 1)) (cast (bit-and (shr val 8) 255) : u8))
  (set! (array-ref buf (+ pos 2)) (cast (bit-and (shr val 16) 255) : u8))
  (set! (array-ref buf (+ pos 3)) (cast (bit-and (shr val 24) 255) : u8))
  (set! (array-ref buf (+ pos 4)) (cast (bit-and (shr val 32) 255) : u8))
  (set! (array-ref buf (+ pos 5)) (cast (bit-and (shr val 40) 255) : u8))
  (set! (array-ref buf (+ pos 6)) (cast (bit-and (shr val 48) 255) : u8))
  (set! (array-ref buf (+ pos 7)) (cast (bit-and (shr val 56) 255) : u8))
  (+ pos 8))

(define (pw-decode-fixed64
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]) : u64
  (let
    [p : i64 cur.pos]
    (when (> (+ p 8) end) (io.panic "proto_wire_codec: truncated fixed64"))
    (set! cur.pos (+ p 8))
    (bit-or
      (cast (array-ref buf p) : u64)
      (bit-or
        (shl (cast (array-ref buf (+ p 1)) : u64) 8)
        (bit-or
          (shl (cast (array-ref buf (+ p 2)) : u64) 16)
          (bit-or
            (shl (cast (array-ref buf (+ p 3)) : u64) 24)
            (bit-or
              (shl (cast (array-ref buf (+ p 4)) : u64) 32)
              (bit-or
                (shl (cast (array-ref buf (+ p 5)) : u64) 40)
                (bit-or
                  (shl (cast (array-ref buf (+ p 6)) : u64) 48)
                  (shl (cast (array-ref buf (+ p 7)) : u64) 56))))))))))

(define (pw-encode-tag
  [buf : (&mut (Slice u8))]
  [pos : i64]
  [field-num : u64]
  [wt : u64]) : i64
  (pw-encode-varint buf pos (bit-or (shl field-num 3) wt)))

(define (pw-skip-unknown
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]
  [wt : u64]) : unit
  (cond
    [(= wt pw-wt-varint)
      (let
        [_ : u64 (pw-decode-varint buf end cur)]
        unit)]
    [(= wt pw-wt-fixed64)
      (let
        [_ : u64 (pw-decode-fixed64 buf end cur)]
        unit)]
    [(= wt pw-wt-len)
      (let
        [slen : i64 (cast (pw-decode-varint buf end cur) : i64)]
        (when
          (or (< slen 0) (> (+ cur.pos slen) end))
          (io.panic "proto_wire_codec: truncated skip field"))
        (set! cur.pos (+ cur.pos slen)))]
    [else (io.panic "proto_wire_codec: unsupported wire type")]))

(define (pw-encode-bytes-field
  [buf : (&mut (Slice u8))]
  [pos : i64]
  [field-num : u64]
  [src : (& (Slice u8))]
  [slen : i64]) : i64
  (let
    [p : i64 (pw-encode-tag buf pos field-num pw-wt-len)]
    [i : i64 0]
    (set! p (pw-encode-varint buf p (cast slen : u64)))
    (while (< i slen)
      (set! (array-ref buf p) (array-ref src i))
      (set! p (+ p 1))
      (set! i (+ i 1)))
    p))

(define (pw-decode-bytes-field
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]
  [dst : (&mut (Slice u8))]
  [max-len : i64]) : i32
  (let
    [slen : i64 (cast (pw-decode-varint buf end cur) : i64)]
    [i : i64 0]
    (when
      (or (< slen 0) (> slen max-len) (> (+ cur.pos slen) end))
      (io.panic "proto_wire_codec: invalid bytes length"))
    (while (< i slen)
      (set! (array-ref dst i) (array-ref buf cur.pos))
      (set! cur.pos (+ cur.pos 1))
      (set! i (+ i 1)))
    (cast slen : i32)))

(define (pw-encode-packed-i32
  [buf : (&mut (Slice u8))]
  [pos : i64]
  [field-num : u64]
  [pack-buf : (&mut (Slice u8))]
  [vals : (& (Slice i32))]
  [count : i64]) : i64
  (let
    [plen : i64 0]
    [i : i64 0]
    [p : i64 0]
    (while (< i count)
      (set!
        plen
        (pw-encode-varint
          pack-buf
          plen
          (cast (cast (array-ref vals i) : i64) : u64)))
      (set! i (+ i 1)))
    (set! p (pw-encode-tag buf pos field-num pw-wt-len))
    (set! p (pw-encode-varint buf p (cast plen : u64)))
    (set! i 0)
    (while (< i plen)
      (set! (array-ref buf p) (array-ref pack-buf i))
      (set! p (+ p 1))
      (set! i (+ i 1)))
    p))

(define (pw-decode-packed-i32
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]
  [dst : (&mut (Slice i32))]
  [max-count : i64]) : i32
  (let
    [plen : i64 (cast (pw-decode-varint buf end cur) : i64)]
    [sub-end : i64 (+ cur.pos plen)]
    [cnt : i64 0]
    (when
      (or (< plen 0) (> sub-end end))
      (io.panic "proto_wire_codec: invalid packed length"))
    (while (< cur.pos sub-end)
      (let
        [u : u64 (pw-decode-varint buf sub-end cur)]
        (when
          (>= cnt max-count)
          (io.panic "proto_wire_codec: packed i32 overflow"))
        (set! (array-ref dst cnt) (cast u : i32))
        (set! cnt (+ cnt 1))))
    (cast cnt : i32)))

(define (pw-encode-sample
  [smp : (& MetricSample)]
  [dst : (&mut (Slice u8))]
  [pack-buf : (&mut (Slice u8))]) : i64
  (let
    [p : i64 0]
    (set! p (pw-encode-tag dst p 1 pw-wt-varint))
    (set! p (pw-encode-varint dst p smp.sample-id))
    (set! p (pw-encode-tag dst p 2 pw-wt-varint))
    (set! p (pw-encode-varint dst p (pw-zigzag-encode smp.delta-ns)))
    (set! p (pw-encode-tag dst p 3 pw-wt-fixed64))
    (set! p (pw-encode-fixed64 dst p (math.f64-to-bits smp.value)))
    (set! p (pw-encode-tag dst p 4 pw-wt-fixed64))
    (set! p (pw-encode-fixed64 dst p smp.flags-mask))
    (set!
      p
      (pw-encode-packed-i32
        dst
        p
        5
        pack-buf
        (& smp.buckets)
        (cast smp.bucket-len : i64)))
    (set! p (pw-encode-tag dst p 6 pw-wt-varint))
    (set! p (pw-encode-varint dst p (cast (cast smp.sample-tag : i64) : u64)))
    p))

(define (pw-decode-sample
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]
  [smp : (&mut MetricSample)]) : unit
  (while (< cur.pos end)
    (let
      [tag : u64 (pw-decode-varint buf end cur)]
      [field-num : u64 (shr tag 3)]
      [wt : u64 (bit-and tag 7)]
      (cond
        [(and (= field-num 1) (= wt pw-wt-varint))
          (set! smp.sample-id (pw-decode-varint buf end cur))]
        [(and (= field-num 2) (= wt pw-wt-varint))
          (set! smp.delta-ns (pw-zigzag-decode (pw-decode-varint buf end cur)))]
        [(and (= field-num 3) (= wt pw-wt-fixed64))
          (set! smp.value (math.f64-from-bits (pw-decode-fixed64 buf end cur)))]
        [(and (= field-num 4) (= wt pw-wt-fixed64))
          (set! smp.flags-mask (pw-decode-fixed64 buf end cur))]
        [(and (= field-num 5) (= wt pw-wt-len))
          (set!
            smp.bucket-len
            (pw-decode-packed-i32 buf end cur (&mut smp.buckets) pw-max-packed))]
        [(and (= field-num 6) (= wt pw-wt-varint))
          (set! smp.sample-tag (cast (pw-decode-varint buf end cur) : i32))]
        [else (pw-skip-unknown buf end cur wt)]))))

(define (pw-encode-header [hdr : (& RequestHeader)] [dst : (&mut (Slice u8))]) : i64
  (let
    [p : i64 0]
    (set! p (pw-encode-tag dst p 1 pw-wt-varint))
    (set! p (pw-encode-varint dst p (cast hdr.seq-num : u64)))
    (set!
      p
      (pw-encode-bytes-field dst p 2 (& hdr.svc) (cast hdr.svc-len : i64)))
    (set!
      p
      (pw-encode-bytes-field dst p 3 (& hdr.tok) (cast hdr.tok-len : i64)))
    (set! p (pw-encode-tag dst p 4 pw-wt-varint))
    (set! p (pw-encode-varint dst p (pw-zigzag-encode hdr.clock-skew)))
    p))

(define (pw-decode-header
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]
  [hdr : (&mut RequestHeader)]) : unit
  (while (< cur.pos end)
    (let
      [tag : u64 (pw-decode-varint buf end cur)]
      [field-num : u64 (shr tag 3)]
      [wt : u64 (bit-and tag 7)]
      (cond
        [(and (= field-num 1) (= wt pw-wt-varint))
          (set! hdr.seq-num (cast (pw-decode-varint buf end cur) : i64))]
        [(and (= field-num 2) (= wt pw-wt-len))
          (set!
            hdr.svc-len
            (pw-decode-bytes-field buf end cur (&mut hdr.svc) pw-max-str))]
        [(and (= field-num 3) (= wt pw-wt-len))
          (set!
            hdr.tok-len
            (pw-decode-bytes-field buf end cur (&mut hdr.tok) pw-max-tok))]
        [(and (= field-num 4) (= wt pw-wt-varint))
          (set!
            hdr.clock-skew
            (pw-zigzag-decode (pw-decode-varint buf end cur)))]
        [else (pw-skip-unknown buf end cur wt)]))))

(define (pw-encode-envelope
  [env : (& TelemetryEnvelope)]
  [msg-buf : (&mut (Slice u8))]
  [sub-buf : (&mut (Slice u8))]
  [leaf-buf : (&mut (Slice u8))]
  [pack-buf : (&mut (Slice u8))]) : i64
  (let
    [p : i64 0]
    (set! p (pw-encode-tag msg-buf p 1 pw-wt-varint))
    (set! p (pw-encode-varint msg-buf p env.envelope-id))
    (set! p (pw-encode-tag msg-buf p 2 pw-wt-varint))
    (set! p (pw-encode-varint msg-buf p (cast env.tenant-offset : u64)))
    (set! p (pw-encode-tag msg-buf p 3 pw-wt-varint))
    (set! p (pw-encode-varint msg-buf p (pw-zigzag-encode env.priority-bias)))
    (set! p (pw-encode-tag msg-buf p 4 pw-wt-fixed64))
    (set! p (pw-encode-fixed64 msg-buf p (math.f64-to-bits env.cpu-load)))
    (set! p (pw-encode-tag msg-buf p 5 pw-wt-fixed64))
    (set! p (pw-encode-fixed64 msg-buf p env.trace-hash))
    (let
      [hlen : i64 (pw-encode-header (& env.header) sub-buf)]
      (set!
        p
        (pw-encode-bytes-field msg-buf p 6 (slice-view sub-buf 0 hlen) hlen)))
    (set!
      p
      (pw-encode-packed-i32
        msg-buf
        p
        7
        pack-buf
        (& env.codes)
        (cast env.code-len : i64)))
    (set!
      p
      (pw-encode-bytes-field
        msg-buf
        p
        8
        (& env.region)
        (cast env.region-len : i64)))
    (set!
      p
      (pw-encode-bytes-field
        msg-buf
        p
        9
        (& env.payload)
        (cast env.payload-len : i64)))
    (when
      (>= env.sample-count 1)
      (let
        [slen : i64 (pw-encode-sample (& env.sample0) leaf-buf pack-buf)]
        (set!
          p
          (pw-encode-bytes-field msg-buf p 10 (slice-view leaf-buf 0 slen) slen))))
    (when
      (>= env.sample-count 2)
      (let
        [slen : i64 (pw-encode-sample (& env.sample1) leaf-buf pack-buf)]
        (set!
          p
          (pw-encode-bytes-field msg-buf p 10 (slice-view leaf-buf 0 slen) slen))))
    p))

(define (pw-decode-envelope
  [buf : (& (Slice u8))]
  [end : i64]
  [cur : (&mut Cursor)]
  [env : (&mut TelemetryEnvelope)]) : unit
  (set! env.sample-count 0)
  (while (< cur.pos end)
    (let
      [tag : u64 (pw-decode-varint buf end cur)]
      [field-num : u64 (shr tag 3)]
      [wt : u64 (bit-and tag 7)]
      (cond
        [(and (= field-num 1) (= wt pw-wt-varint))
          (set! env.envelope-id (pw-decode-varint buf end cur))]
        [(and (= field-num 2) (= wt pw-wt-varint))
          (set! env.tenant-offset (cast (pw-decode-varint buf end cur) : i64))]
        [(and (= field-num 3) (= wt pw-wt-varint))
          (set!
            env.priority-bias
            (pw-zigzag-decode (pw-decode-varint buf end cur)))]
        [(and (= field-num 4) (= wt pw-wt-fixed64))
          (set!
            env.cpu-load
            (math.f64-from-bits (pw-decode-fixed64 buf end cur)))]
        [(and (= field-num 5) (= wt pw-wt-fixed64))
          (set! env.trace-hash (pw-decode-fixed64 buf end cur))]
        [(and (= field-num 6) (= wt pw-wt-len))
          (let
            [hlen : i64 (cast (pw-decode-varint buf end cur) : i64)]
            [sub-end : i64 (+ cur.pos hlen)]
            (when
              (or (< hlen 0) (> sub-end end))
              (io.panic "proto_wire_codec: invalid header length"))
            (pw-decode-header buf sub-end cur (&mut env.header)))]
        [(and (= field-num 7) (= wt pw-wt-len))
          (set!
            env.code-len
            (pw-decode-packed-i32 buf end cur (&mut env.codes) pw-max-packed))]
        [(and (= field-num 8) (= wt pw-wt-len))
          (set!
            env.region-len
            (pw-decode-bytes-field buf end cur (&mut env.region) pw-max-str))]
        [(and (= field-num 9) (= wt pw-wt-len))
          (set!
            env.payload-len
            (pw-decode-bytes-field buf end cur (&mut env.payload) pw-max-pay))]
        [(and (= field-num 10) (= wt pw-wt-len))
          (let
            [slen : i64 (cast (pw-decode-varint buf end cur) : i64)]
            [sub-end : i64 (+ cur.pos slen)]
            (when
              (or (< slen 0) (> sub-end end))
              (io.panic "proto_wire_codec: invalid sample length"))
            (cond
              [(= env.sample-count 0)
                (pw-decode-sample buf sub-end cur (&mut env.sample0))
                (set! env.sample-count 1)]
              [(= env.sample-count 1)
                (pw-decode-sample buf sub-end cur (&mut env.sample1))
                (set! env.sample-count 2)]
              [else (io.panic "proto_wire_codec: too many samples")]))]
        [else (pw-skip-unknown buf end cur wt)]))))

(define (pw-encode-batch
  [batch : (& (Slice TelemetryEnvelope))]
  [m : i64]
  [wire : (&mut (Slice u8))]
  [msg-buf : (&mut (Slice u8))]
  [sub-buf : (&mut (Slice u8))]
  [leaf-buf : (&mut (Slice u8))]
  [pack-buf : (&mut (Slice u8))]) : i64
  (let
    [wpos : i64 0]
    [i : i64 0]
    (while (< i m)
      (let
        [mlen : i64
          (pw-encode-envelope
            (& (array-ref batch i))
            msg-buf
            sub-buf
            leaf-buf
            pack-buf)]
        [k : i64 0]
        (set! wpos (pw-encode-varint wire wpos (cast mlen : u64)))
        (while (< k mlen)
          (set! (array-ref wire wpos) (array-ref msg-buf k))
          (set! wpos (+ wpos 1))
          (set! k (+ k 1))))
      (set! i (+ i 1)))
    wpos))

(define (pw-clear-sample [smp : (&mut MetricSample)]) : unit
  (let
    [i : i64 0]
    [n : i64 (cast smp.bucket-len : i64)]
    (while (< i n)
      (set! (array-ref smp.buckets i) 0)
      (set! i (+ i 1))))
  (set! smp.sample-id 0)
  (set! smp.delta-ns 0)
  (set! smp.value 0.0)
  (set! smp.flags-mask 0)
  (set! smp.bucket-len 0)
  (set! smp.sample-tag 0))

(define (pw-clear-envelope [env : (&mut TelemetryEnvelope)]) : unit
  (set! env.envelope-id 0)
  (set! env.tenant-offset 0)
  (set! env.priority-bias 0)
  (set! env.cpu-load 0.0)
  (set! env.trace-hash 0)
  (set! env.header.seq-num 0)
  (set! env.header.clock-skew 0)
  (set! env.header.svc-len 0)
  (set! env.header.tok-len 0)
  (pw-clear-sample (&mut env.sample0))
  (pw-clear-sample (&mut env.sample1))
  (set! env.code-len 0)
  (set! env.region-len 0)
  (set! env.payload-len 0)
  (set! env.sample-count 0))

(define (pw-decode-batch
  [wire : (& (Slice u8))]
  [wlen : i64]
  [batch : (&mut (Slice TelemetryEnvelope))]
  [m : i64]) : unit
  (let
    [cur : Cursor (Cursor 0)]
    [i : i64 0]
    (while (< i m)
      (let
        [mlen : i64 (cast (pw-decode-varint wire wlen (&mut cur)) : i64)]
        [sub-end : i64 (+ cur.pos mlen)]
        (when
          (or (< mlen 0) (> sub-end wlen))
          (io.panic "proto_wire_codec: invalid message frame length"))
        (pw-clear-envelope (&mut (array-ref batch i)))
        (pw-decode-envelope wire sub-end (&mut cur) (&mut (array-ref batch i)))
        (when
          (!= cur.pos sub-end)
          (io.panic "proto_wire_codec: envelope frame underrun")))
      (set! i (+ i 1)))
    (when (!= cur.pos wlen) (io.panic "proto_wire_codec: trailing wire bytes"))))

(define (pw-assert-sample-eq [a : (& MetricSample)] [b : (& MetricSample)]) : unit
  (when
    (or
      (!= a.sample-id b.sample-id)
      (!= a.delta-ns b.delta-ns)
      (!= (math.f64-to-bits a.value) (math.f64-to-bits b.value))
      (!= a.flags-mask b.flags-mask)
      (!= a.bucket-len b.bucket-len)
      (!= a.sample-tag b.sample-tag))
    (io.panic "proto_wire_codec: sample field mismatch"))
  (let
    [i : i64 0]
    [n : i64 (cast a.bucket-len : i64)]
    (while (< i n)
      (when
        (!= (array-ref a.buckets i) (array-ref b.buckets i))
        (io.panic "proto_wire_codec: sample bucket mismatch"))
      (set! i (+ i 1)))))

(define (pw-assert-bytes-eq [a : (& (Slice u8))] [b : (& (Slice u8))] [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (when
        (!= (array-ref a i) (array-ref b i))
        (io.panic "proto_wire_codec: byte slice mismatch"))
      (set! i (+ i 1)))))

(define (pw-assert-envelope-eq
  [a : (& TelemetryEnvelope)]
  [b : (& TelemetryEnvelope)]) : unit
  (when
    (or
      (!= a.envelope-id b.envelope-id)
      (!= a.tenant-offset b.tenant-offset)
      (!= a.priority-bias b.priority-bias)
      (!= (math.f64-to-bits a.cpu-load) (math.f64-to-bits b.cpu-load))
      (!= a.trace-hash b.trace-hash)
      (!= a.header.seq-num b.header.seq-num)
      (!= a.header.clock-skew b.header.clock-skew)
      (!= a.header.svc-len b.header.svc-len)
      (!= a.header.tok-len b.header.tok-len)
      (!= a.code-len b.code-len)
      (!= a.region-len b.region-len)
      (!= a.payload-len b.payload-len)
      (!= a.sample-count b.sample-count))
    (io.panic "proto_wire_codec: envelope field mismatch"))
  (pw-assert-bytes-eq
    (& a.header.svc)
    (& b.header.svc)
    (cast a.header.svc-len : i64))
  (pw-assert-bytes-eq
    (& a.header.tok)
    (& b.header.tok)
    (cast a.header.tok-len : i64))
  (pw-assert-bytes-eq (& a.region) (& b.region) (cast a.region-len : i64))
  (pw-assert-bytes-eq (& a.payload) (& b.payload) (cast a.payload-len : i64))
  (let
    [i : i64 0]
    [n : i64 (cast a.code-len : i64)]
    (while (< i n)
      (when
        (!= (array-ref a.codes i) (array-ref b.codes i))
        (io.panic "proto_wire_codec: envelope packed i32 mismatch"))
      (set! i (+ i 1))))
  (when (>= a.sample-count 1) (pw-assert-sample-eq (& a.sample0) (& b.sample0)))
  (when (>= a.sample-count 2) (pw-assert-sample-eq (& a.sample1) (& b.sample1))))

(define (pw-copy-str [dst : (&mut (Slice u8))] [s : (& str)]) : i32
  (let
    [n : i64 (string.string-length s)]
    [i : i64 0]
    (while (< i n)
      (set! (array-ref dst i) (cast (string.string-ref s i) : u8))
      (set! i (+ i 1)))
    (cast n : i32)))

(define (pw-fill-sample [smp : (&mut MetricSample)] [seed : u64] [idx : i64]) : u64
  (let
    [st : u64 (pw-next-rng seed)]
    [st2 : u64 (pw-next-rng st)]
    [st3 : u64 (pw-next-rng st2)]
    [sign : u64 (shl (bit-and st 1) 63)]
    [exp : u64 (shl (+ 1015 (bit-and (shr st 1) 15)) 52)]
    [mant : u64 (bit-and st2 0x000fffffffffffff)]
    [blen : i64 (+ 4 (cast (bit-and (shr st3 40) 7) : i64))]
    [k : i64 0]
    (set! smp.sample-id (shr st (cast (* (bit-and idx 3) 12) : u64)))
    (set!
      smp.delta-ns
      (if (= (bit-and idx 1) 0)
        (cast (bit-and (shr st2 8) 0x0000000fffffffff) : i64)
        (neg (cast (+ 1 (bit-and (shr st2 8) 0x0000000fffffffff)) : i64))))
    (set! smp.value (math.f64-from-bits (bit-or sign (bit-or exp mant))))
    (set! smp.flags-mask st3)
    (set! smp.bucket-len (cast blen : i32))
    (set!
      smp.sample-tag
      (cast (- (cast (bit-and (shr st3 16) 1023) : i64) 512) : i32))
    (while (< k blen)
      (set! st3 (pw-next-rng st3))
      (let
        [raw : i64 (cast (bit-and (shr st3 24) 65535) : i64)]
        (set!
          (array-ref smp.buckets k)
          (if (= (bit-and k 3) 0)
            (cast (neg (+ 1 raw)) : i32)
            (cast raw : i32))))
      (set! k (+ k 1)))
    st3))

(define (pw-init-envelope
  [env : (&mut TelemetryEnvelope)]
  [seed : u64]
  [i : i64]
  [svc : (& str)]
  [region : (& str)]) : u64
  (let
    [r0 : u64 (pw-next-rng seed)]
    [r1 : u64 (pw-next-rng r0)]
    [r2 : u64 (pw-next-rng r1)]
    [st : u64 r2]
    [clen : i64 (+ 4 (cast (bit-and (shr r2 44) 7) : i64))]
    [tlen : i64 (+ 8 (cast (bit-and (shr r2 36) 15) : i64))]
    [plen : i64 (+ 12 (cast (bit-and (shr r2 28) 23) : i64))]
    [k : i64 0]
    (set! env.envelope-id (shr r0 (cast (* (bit-and i 3) 14) : u64)))
    (set!
      env.tenant-offset
      (if (= (bit-and i 2) 0)
        (cast (bit-and (shr r1 16) 0x000000ffffff) : i64)
        (neg (cast (+ 1 (bit-and (shr r1 16) 0x000000ffffff)) : i64))))
    (set!
      env.priority-bias
      (if (= (bit-and i 1) 0)
        (cast (bit-and (shr r1 4) 0x000fffff) : i64)
        (neg (cast (+ 1 (bit-and (shr r1 4) 0x000fffff)) : i64))))
    (set!
      env.cpu-load
      (*
        (cast (- (cast (bit-and (shr r2 12) 16383) : i64) 8192) : f64)
        0.0078125))
    (set! env.trace-hash (bit-xor r0 r2))
    (set!
      env.header.seq-num
      (if (= (bit-and i 3) 0)
        (neg (cast (+ i 1000) : i64))
        (cast (+ (* i 97) 17) : i64)))
    (set!
      env.header.clock-skew
      (- (cast (bit-and (shr r1 24) 4095) : i64) 2048))
    (set! env.header.svc-len (pw-copy-str (&mut env.header.svc) svc))
    (set! env.header.tok-len (cast tlen : i32))
    (set! k 0)
    (while (< k tlen)
      (set! st (pw-next-rng st))
      (set! (array-ref env.header.tok k) (cast (bit-and (shr st 48) 255) : u8))
      (set! k (+ k 1)))
    (set! env.code-len (cast clen : i32))
    (set! k 0)
    (while (< k clen)
      (set! st (pw-next-rng st))
      (let
        [v : i64 (cast (bit-and (shr st 32) 4095) : i64)]
        (set!
          (array-ref env.codes k)
          (if (= (bit-and k 3) 1)
            (cast (neg (+ 1 v)) : i32)
            (cast (+ 200 v) : i32))))
      (set! k (+ k 1)))
    (set! env.region-len (pw-copy-str (&mut env.region) region))
    (set! env.payload-len (cast plen : i32))
    (set! k 0)
    (while (< k plen)
      (set! st (pw-next-rng st))
      (set! (array-ref env.payload k) (cast (bit-and (shr st 40) 255) : u8))
      (set! k (+ k 1)))
    (set!
      env.sample-count
      (if (= (bit-and i 3) 3)
        1
        2))
    (set! st (pw-fill-sample (&mut env.sample0) st (* i 2)))
    (if (>= env.sample-count 2)
      (set! st (pw-fill-sample (&mut env.sample1) st (+ (* i 2) 1)))
      (pw-clear-sample (&mut env.sample1)))
    st))

(define (pw-init-batch [batch : (&mut (Slice TelemetryEnvelope))] [m : i64]) : u64
  (let
    [svcs : (Array String 4)
      (array
        "ingest-gateway"
        "billing-ledger"
        "trace-collector"
        "auth-verifier")]
    [regions : (Array String 4)
      (array "us-east-1a" "eu-west-1b" "ap-south-1c" "us-west-2d")]
    [st : u64 0x243f6a8885a308d3]
    [i : i64 0]
    (while (< i m)
      (set!
        st
        (pw-init-envelope
          (&mut (array-ref batch i))
          st
          i
          (array-ref svcs (bit-and i 3))
          (array-ref regions (bit-and (shr i 2) 3))))
      (set! i (+ i 1)))
    st))

(define (pw-zero-u8 [n : i64]) : u8vec.Vec
  (let
    [v : u8vec.Vec (u8vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u8vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (pw-make-empty-sample) : MetricSample
  (MetricSample 0 0 0.0 0 0 0 (make-array i32 12)))

(define (pw-make-empty-header) : RequestHeader
  (RequestHeader 0 0 0 0 (make-array u8 32) (make-array u8 32)))

(define (pw-make-empty-envelope) : TelemetryEnvelope
  (TelemetryEnvelope
    0
    0
    0
    0.0
    0
    (pw-make-empty-header)
    (pw-make-empty-sample)
    (pw-make-empty-sample)
    0
    0
    0
    0
    (make-array i32 12)
    (make-array u8 32)
    (make-array u8 40)))

(define (pw-zero-envs [m : i64]) : envvec.Vec
  (let
    [v : envvec.Vec (envvec.with-capacity m)]
    [i : i64 0]
    (while (< i m)
      (envvec.push! v (pw-make-empty-envelope))
      (set! i (+ i 1)))
    v))

(define (pw-perturb-envelope
  [env : (&mut TelemetryEnvelope)]
  [i : i64]
  [round : i64]) : unit
  (let
    [ru : u64 (cast round : u64)]
    [iu : u64 (cast i : u64)]
    [delta : i64 (- (cast (bit-and (+ (* round 31) (* i 17)) 1023) : i64) 512)]
    (set! env.envelope-id (+ env.envelope-id (+ (* ru 131) iu 1)))
    (set! env.tenant-offset (+ env.tenant-offset delta))
    (set! env.priority-bias (neg (+ env.priority-bias delta)))
    (set! env.cpu-load (+ env.cpu-load (* (cast delta : f64) 0.0078125)))
    (set!
      env.trace-hash
      (bit-xor env.trace-hash (* (+ ru iu 1) 0x9e3779b97f4a7c15)))
    (set! env.header.seq-num (+ env.header.seq-num (- delta 7)))
    (set! env.header.clock-skew (neg (+ env.header.clock-skew 13)))
    (when
      (> env.header.tok-len 0)
      (let
        [ti : i64 (% (+ round i) (cast env.header.tok-len : i64))]
        (set!
          (array-ref env.header.tok ti)
          (bit-xor
            (array-ref env.header.tok ti)
            (cast (bit-and (+ round 29) 255) : u8)))))
    (when
      (> env.code-len 0)
      (let
        [ci : i64 (% (+ round i) (cast env.code-len : i64))]
        (set!
          (array-ref env.codes ci)
          (+ (array-ref env.codes ci) (cast delta : i32)))))
    (when
      (> env.payload-len 0)
      (let
        [pi : i64 (% (+ (* round 3) i) (cast env.payload-len : i64))]
        (set!
          (array-ref env.payload pi)
          (bit-xor
            (array-ref env.payload pi)
            (cast (bit-and (+ i 73) 255) : u8)))))
    (set! env.sample0.sample-id (+ env.sample0.sample-id (+ ru 7)))
    (set! env.sample0.delta-ns (- env.sample0.delta-ns delta))
    (set!
      env.sample0.value
      (math.f64-from-bits
        (bit-xor
          (math.f64-to-bits env.sample0.value)
          (bit-and (* (+ ru 1) 0x0000123456789abc) 0x000fffffffffffff))))
    (when
      (>= env.sample-count 2)
      (set!
        env.sample1.flags-mask
        (bit-xor env.sample1.flags-mask (+ ru (* iu 17))))
      (when
        (> env.sample1.bucket-len 0)
        (let
          [bi : i64 (% (+ round i) (cast env.sample1.bucket-len : i64))]
          (set!
            (array-ref env.sample1.buckets bi)
            (neg (array-ref env.sample1.buckets bi))))))))

(define (pw-perturb-batch
  [batch : (&mut (Slice TelemetryEnvelope))]
  [m : i64]
  [round : i64]) : unit
  (let
    [i : i64 0]
    (while (< i m)
      (pw-perturb-envelope (&mut (array-ref batch i)) i round)
      (set! i (+ i 1)))))

(define (pw-bench [m : i64] [rounds : i64]) : u64
  (let
    [src : envvec.Vec (pw-zero-envs m)]
    [dec : envvec.Vec (pw-zero-envs m)]
    [wire : u8vec.Vec (pw-zero-u8 (* m pw-wire-stride))]
    [wire2 : u8vec.Vec (pw-zero-u8 (* m pw-wire-stride))]
    [msg-buf : u8vec.Vec (pw-zero-u8 1024)]
    [sub-buf : u8vec.Vec (pw-zero-u8 512)]
    [leaf-buf : u8vec.Vec (pw-zero-u8 512)]
    [pack-buf : u8vec.Vec (pw-zero-u8 256)]
    [acc : u64 pw-hash-basis]
    [round : i64 0]
    (let
      [_ : u64 (pw-init-batch (envvec.view-mut (&mut src)) m)]
      unit)
    (while (< round rounds)
      (pw-perturb-batch (envvec.view-mut (&mut src)) m round)
      (let
        [wlen : i64
          (pw-encode-batch
            (envvec.view (& src))
            m
            (u8vec.view-mut (&mut wire))
            (u8vec.view-mut (&mut msg-buf))
            (u8vec.view-mut (&mut sub-buf))
            (u8vec.view-mut (&mut leaf-buf))
            (u8vec.view-mut (&mut pack-buf)))]
        [wlen2 : i64 0]
        (pw-decode-batch
          (u8vec.view (& wire))
          wlen
          (envvec.view-mut (&mut dec))
          m)
        (let
          [sv : (& src (Slice TelemetryEnvelope)) (envvec.view (& src))]
          [dv : (& dec (Slice TelemetryEnvelope)) (envvec.view (& dec))]
          [i : i64 0]
          (while (< i m)
            (pw-assert-envelope-eq (& (array-ref sv i)) (& (array-ref dv i)))
            (set! i (+ i 1))))
        (set!
          wlen2
          (pw-encode-batch
            (envvec.view (& dec))
            m
            (u8vec.view-mut (&mut wire2))
            (u8vec.view-mut (&mut msg-buf))
            (u8vec.view-mut (&mut sub-buf))
            (u8vec.view-mut (&mut leaf-buf))
            (u8vec.view-mut (&mut pack-buf))))
        (when
          (!= wlen wlen2)
          (io.panic "proto_wire_codec: wire length mismatch"))
        (set! acc (pw-mix acc (cast wlen : u64)))
        (let
          [wv1 : (& wire (Slice u8)) (u8vec.view (& wire))]
          [wv2 : (& wire2 (Slice u8)) (u8vec.view (& wire2))]
          [i : i64 0]
          (while (< i wlen)
            (let
              [b : u8 (array-ref wv1 i)]
              (when
                (!= b (array-ref wv2 i))
                (io.panic "proto_wire_codec: wire byte roundtrip mismatch"))
              (set! acc (pw-mix acc (cast b : u64))))
            (set! i (+ i 1)))))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [m : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (pw-bench m rounds))
    0))