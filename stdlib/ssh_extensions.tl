;# Bounded RFC 8308 snapshots. Read typed wire cursors over the original packet.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_kex as kex)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_proposal as proposal)

;: One complete generation. The ordered raw value is independent of local membership.
(defstruct Snapshot
  (generation i64)
  (present bool)
  (raw buf.ByteBuf)
  (ed25519 bool)
  (rsa-sha2-256 bool)
  (rsa-sha2-512 bool))

;: No EXT_INFO received yet.
(define (initial) : Snapshot
  (Snapshot 0 false (buf.from-array (__tl_make-array u8 0)) false false false))

;: Checked connection retention budget. Valid wire caps fit uint32, hence twice the cap fits i64.
(define (retained-budget [lim : (& wire.SshWireLimits)]) : i64
  (if (wire.limits-valid? lim)
    (* 2 lim.max-packet-length)
    -1))

;: Return the sorted insertion point, or -1 for an exact match.
(define (insertion-point
  [raw : (& bytes)]
  [batch : (& (Array wire.SshSpan 256))]
  [used : i64]
  [name : (& wire.SshSpan)]) : i64
  (let
    [lo : i64 0]
    [hi used]
    (while (< lo hi)
      (let
        [mid (+ lo (/ (- hi lo) 2))]
        [diff (proposal.compare-names raw name (& (array-ref batch mid)))]
        (cond
          [(= diff 0) (return -1)]
          [(< diff 0) (set! hi mid)]
          [else (set! lo (+ mid 1))])))
    lo))

;: A complete replacement or a malformed extension list.
(defenum Read
  (SnapshotReady Snapshot)
  (InvalidExtensions))

;: Keep a fixed-size sorted batch of names and replay the remaining cursor to
;: check cross-batch duplicates. Additional batches reuse the same storage.
;: Values stay in the original packet until all entries have been validated.
(define (snapshot
  [body : kex.Extensions]
  [raw : (& bytes)]
  [generation : i64]
  [lim : (& wire.SshWireLimits)]) : Read
  (let
    [size (buf.bytes-length raw)]
    [count body.count]
    [batch (make-array wire.SshSpan 256)]
    [value (wire.SshSpan 0 0)]
    [present false]
    (unless
      (and
        (>= size 5)
        (<= size lim.max-packet-length)
        (<= count (/ (- size 5) 8))
        (>= generation 1)
        (<= generation 2))
      (return (InvalidExtensions)))
    (let
      [done false]
      (while (not done)
        (let
          [used : i64 0]
          (while (and (not done) (< used (array-length batch)))
            (match (kex.next-extension! (&mut body) raw lim)
              [(Invalid _) (return (InvalidExtensions))]
              [(End) (set! done true)]
              [(Entry entry)
                (let
                  [at (insertion-point raw (& batch) used (& entry.name))]
                  [i used]
                  (when (< at 0) (return (InvalidExtensions)))
                  (while (> i at)
                    (set! (array-ref batch i) (array-ref batch (- i 1)))
                    (-= i 1))
                  (set! (array-ref batch at) entry.name)
                  (+= used 1))
                (when
                  (wire.span-equals? raw (& entry.name) "server-sig-algs")
                  (set! present true)
                  (set! value entry.value))]))
          (unless
            done
            (let
              [tail body]
              [more true]
              (while more
                (match (kex.next-extension! (&mut tail) raw lim)
                  [(End) (set! more false)]
                  [(Invalid _) (return (InvalidExtensions))]
                  [(Entry entry)
                    (when
                      (< (insertion-point raw (& batch) used (& entry.name)) 0)
                      (return (InvalidExtensions)))])))))))
    (let
      [d (wire.decoder-sub (& value))]
      [n
        (wire.name-list-scan!
          (&mut d)
          raw
          value.start
          value.count
          lim.max-packet-length)]
      [result (initial)]
      (set! result.generation generation)
      (set! result.present present)
      (when (< n 0) (return (InvalidExtensions)))
      (let
        [start value.start]
        [end (+ start value.count)]
        (for [i (iterator.range start (+ end 1))]
          (when
            (or (= i end) (= (cast (buf.bytes-ref raw i) : i64) 44))
            (let
              [name (wire.SshSpan start (- i start))]
              (cond
                [(wire.span-equals? raw (& name) "ssh-ed25519")
                  (set! result.ed25519 true)]
                [(wire.span-equals? raw (& name) "rsa-sha2-256")
                  (set! result.rsa-sha2-256 true)]
                [(wire.span-equals? raw (& name) "rsa-sha2-512")
                  (set! result.rsa-sha2-512 true)]
                [else unit]))
            (set! start (+ i 1)))))
      (when
        present
        (set! result.raw (buf.from-bytes-range raw value.start value.count)))
      (SnapshotReady result))))

;: Encode the OpenSSH client extension for the unique slot after the first sent NEWKEYS.
(define (announcement [lim : (& wire.SshWireLimits)]) : codec.Encoded
  (let
    [name "ext-info-in-auth@openssh.com"]
    [version "0"]
    [pairs
      (wire.push-string
        (wire.push-string (buf.new) (buf.str-as-bytes (& name)))
        (buf.str-as-bytes (& version)))]
    [ctx (codec.initial-context)]
    (set! ctx.ext-info true)
    (let
      [m
        (codec.ExtInfo (kex.Extensions 1 (wire.SshSpan 0 (buf.len (& pairs)))))]
      (codec.encode (& m) (buf.as-bytes (& pairs)) (& ctx) lim))))