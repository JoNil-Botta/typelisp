;# Bounded RFC 8308 snapshots. Consume the wire decoder's temporary entry spans.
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

;: Restore the max heap after promoting a child. Sorting reuses the consumed wire array.
(define (sift!
  [body : (&mut kex.Extensions)]
  [raw : (& bytes)]
  [root : i64]
  [end : i64]) : unit
  (while (< (+ (* 2 root) 1) end)
    (let
      [child (+ (* 2 root) 1)]
      (when
        (and
          (< (+ child 1) end)
          (<
            (proposal.compare-names
              raw
              (& (array-ref body.entries child).name)
              (& (array-ref body.entries (+ child 1)).name))
            0))
        (+= child 1))
      (when
        (>=
          (proposal.compare-names
            raw
            (& (array-ref body.entries root).name)
            (& (array-ref body.entries child).name))
          0)
        (return unit))
      (let
        [saved (array-ref body.entries root)]
        (set! (array-ref body.entries root) (array-ref body.entries child))
        (set! (array-ref body.entries child) saved))
      (set! root child))))

;: Sort extension names for exact duplicate detection in O(n log n) comparisons and O(1) scratch.
(define (sort-names! [body : (&mut kex.Extensions)] [raw : (& bytes)]) : unit
  (let
    [end (array-length body.entries)]
    [i (/ end 2)]
    (while (> i 0)
      (-= i 1)
      (sift! body raw i end))
    (while (> end 1)
      (-= end 1)
      (let
        [saved (array-ref body.entries 0)]
        (set! (array-ref body.entries 0) (array-ref body.entries end))
        (set! (array-ref body.entries end) saved))
      (sift! body raw 0 end))))

;: A complete replacement or a malformed extension list.
(defenum Read
  (SnapshotReady Snapshot)
  (InvalidExtensions))

;: Consume an already-decoded EXT_INFO. Sorting changes the order of its temporary
;: descriptors only. Unknown values stay in the packet, and the sole retained
;: allocation occurs after every name and the recognized value have passed validation.
(define (snapshot
  [body : kex.Extensions]
  [raw : (& bytes)]
  [generation : i64]
  [lim : (& wire.SshWireLimits)]) : Read
  (let
    [size (buf.bytes-length raw)]
    [count (array-length body.entries)]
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
    (sort-names! (&mut body) raw)
    (for [i (iterator.range 0 count)]
      (let
        [entry (array-ref body.entries i)]
        (when
          (and
            (> i 0)
            (=
              (proposal.compare-names
                raw
                (& entry.name)
                (& (array-ref body.entries (- i 1)).name))
              0))
          (return (InvalidExtensions)))
        (when
          (wire.span-equals? raw (& entry.name) "server-sig-algs")
          (set! present true)
          (set! value entry.value))))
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
    [source (buf.from-string "ext-info-in-auth@openssh.com0")]
    [n (- (buf.len (& source)) 1)]
    [entries (__tl_make-array kex.Extension 1)]
    [ctx (codec.initial-context)]
    (set!
      (array-ref entries 0)
      (kex.Extension (wire.SshSpan 0 n) (wire.SshSpan n 1)))
    (set! ctx.ext-info true)
    (let
      [m (codec.ExtInfo (kex.Extensions entries))]
      (codec.encode (& m) (buf.as-bytes (& source)) (& ctx) lim))))