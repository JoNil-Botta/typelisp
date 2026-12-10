;# SSH client v1 proposal and selection over decoded RFC 4253 name-lists.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_kex as kex)
(import stdlib.ssh_codec as codec)

;: The client's wire identification, including its line terminator.
(define (identification) : buf.ByteBuf
  (wire.encode-identification (buf.new) "TypeLisp_1" ""))

;: The ten ordered KEXINIT lists. Pseudo-algorithms occur only on the initial exchange.
(define (list-text [index : i64] [initial : bool]) : String
  (cond
    [(= index 0)
      (if initial
        "curve25519-sha256,ext-info-c,kex-strict-c,kex-strict-c-v00@openssh.com"
        "curve25519-sha256")]
    [(= index 1) "ssh-ed25519,rsa-sha2-256"]
    [(< index 4) "aes128-gcm@openssh.com"]
    [(< index 8) "none"]
    [else ""]))

;: Encode one proposal using the caller's fresh cookie. The encoder owns the exact transcript bytes.
(define (encode
  [cookie : (& bytes)]
  [initial : bool]
  [lim : (& wire.SshWireLimits)]) : codec.Encoded
  (unless
    (= (buf.bytes-length cookie) 16)
    (return (codec.EncodeError (wire.SshWireError wire.error-length-range 1))))
  (let
    [source (buf.from-bytes cookie)]
    [lists (make-array wire.SshNameList 10)]
    (for [i (iterator.range 0 10)]
      (let
        [start (buf.len (& source))]
        (set! source (buf.append-string source (list-text i initial)))
        (set!
          (array-ref lists i).data
          (wire.SshSpan start (- (buf.len (& source)) start)))))
    (let
      [body
        (codec.KexInit
          (kex.KexInit (wire.SshSpan 0 0) (wire.SshSpan 0 16) lists false 0))]
      (codec.encode
        (& body)
        (buf.as-bytes (& source))
        (& (codec.initial-context))
        lim))))

;: Compare two name spans in a decoded payload, without allocating strings.
(define (compare-names
  [raw : (& bytes)]
  [a : (& wire.SshSpan)]
  [b : (& wire.SshSpan)]) : i64
  (for [i
    (iterator.range
      0
      (if (< a.count b.count)
        a.count
        b.count))]
    (let
      [diff
        (-
          (cast (buf.bytes-ref raw (+ a.start i)) : i64)
          (cast (buf.bytes-ref raw (+ b.start i)) : i64))]
      (unless (= diff 0) (return diff))))
  (- a.count b.count))

;: Test membership in the peer's ordered wire list.
(define (offers?
  [raw : (& bytes)]
  [list : (& wire.SshNameList)]
  [name : String]) : bool
  (let
    [expected (buf.str-as-bytes (& name))]
    (any? [i (iterator.range 0 (array-length list.names))]
      (let
        [part (array-ref list.names i)]
        (and
          (= part.count (buf.bytes-length expected))
          (all? [j (iterator.range 0 part.count)]
            (= (buf.bytes-ref expected j) (buf.bytes-ref raw (+ part.start j)))))))))

;: Host signature algorithms permitted by the v1 suite, in local preference order.
(defenum HostKey
  (Ed25519)
  (RsaSha256))

;: A candidate intersection. Only transport policy can confirm the strict sequence/order facts.
(defstruct Intersection
  (host HostKey)
  (wrong-guess bool)
  (peer-ext-info bool))

;: Intersection or a policy failure.
(defenum Selection
  (:must-use)
  (Candidate Intersection)
  (NoMatch))

;: Keys reference validated names without moving the peer's ordered lists.
(defenum NameSource
  (:lifetimes a)
  (ListNames (& a wire.SshNameList))
  (ExtensionOffsets))

;: A KEX key indexes the decoder's spans. An extension key is a payload offset.
;: Validated SSH names are at most 64 bytes, so their length fits in the final
;: octet of the uint32 immediately preceding the name.
(define (indexed-name
  [source : (& (NameSource a))]
  [raw : (& bytes)]
  [key : u32]) : wire.SshSpan
  (let
    [i (cast key : i64)]
    (match source
      [(ListNames list) (array-ref list.names i)]
      [(ExtensionOffsets)
        (wire.SshSpan i (cast (buf.bytes-ref raw (- i 1)) : i64))])))

;: Restore the max-heap property along one descending path.
(define (sift!
  [source : (& (NameSource a))]
  [raw : (& bytes)]
  [keys : (&mut (Slice u32))]
  [root : i64]
  [end : i64]) : unit
  (let
    [key (array-ref keys root)]
    [name (indexed-name source raw key)]
    (while (< (+ (* 2 root) 1) end)
      (let
        [child (+ (* 2 root) 1)]
        [largest (indexed-name source raw (array-ref keys child))]
        (when
          (< (+ child 1) end)
          (let
            [right (indexed-name source raw (array-ref keys (+ child 1)))]
            (when
              (< (compare-names raw (& largest) (& right)) 0)
              (+= child 1)
              (set! largest right))))
        (when (>= (compare-names raw (& name) (& largest)) 0) (break))
        (set! (array-ref keys root) (array-ref keys child))
        (set! root child)))
    (set! (array-ref keys root) key)))

;: Heapify once, then check adjacent names as they leave the heap in order.
(define (duplicate-keys?
  [source : (& (NameSource a))]
  [raw : (& bytes)]
  [keys : (&mut (Slice u32))]) : bool
  (let
    [end (length keys)]
    [root (/ end 2)]
    (while (> root 0)
      (-= root 1)
      (sift! source raw keys root end))
    (while (> end 1)
      (let
        [last (indexed-name source raw (array-ref keys 0))]
        (-= end 1)
        (set! (array-ref keys 0) (array-ref keys end))
        (sift! source raw keys 0 end)
        (when
          (=
            (compare-names
              raw
              (& last)
              (& (indexed-name source raw (array-ref keys 0))))
            0)
          (return true))))
    false))

;: Check each list independently, releasing its index before the next list.
(define (duplicates? [raw : (& bytes)] [list : (& a wire.SshNameList)]) : bool
  (let
    [n (array-length list.names)]
    (when (< n 2) (return false))
    (with-arena
      scratch
      (let
        [keys (__tl_make-array u32 n)]
        [source : (NameSource a) (ListNames list)]
        (for [i (iterator.range 0 n)]
          (set! (array-ref keys i) (cast i : u32)))
        (duplicate-keys? (& source) raw (slice-mut-view keys 0 n))))))

;: Select the fixed Curve25519/AES128-GCM/no-compression suite in both directions.
;: AEAD provides integrity intrinsically, so neither MAC field has a negotiated value.
(define (select [raw : (& bytes)] [init : (& kex.KexInit)] [initial : bool]) : Selection
  (for [i (iterator.range 0 10)]
    (when (duplicates? raw (& (array-ref init.lists i))) (return (NoMatch))))
  (let
    [ed (offers? raw (& (array-ref init.lists 1)) "ssh-ed25519")]
    (unless
      (and
        (offers? raw (& (array-ref init.lists 0)) "curve25519-sha256")
        (or ed (offers? raw (& (array-ref init.lists 1)) "rsa-sha2-256"))
        (offers? raw (& (array-ref init.lists 2)) "aes128-gcm@openssh.com")
        (offers? raw (& (array-ref init.lists 3)) "aes128-gcm@openssh.com")
        (offers? raw (& (array-ref init.lists 6)) "none")
        (offers? raw (& (array-ref init.lists 7)) "none"))
      (return (NoMatch)))
    (when
      (and
        initial
        (or
          (offers? raw (& (array-ref init.lists 0)) "ext-info-c")
          (offers? raw (& (array-ref init.lists 0)) "kex-strict-c")
          (offers?
            raw
            (& (array-ref init.lists 0))
            "kex-strict-c-v00@openssh.com")
          (not
            (or
              (offers? raw (& (array-ref init.lists 0)) "kex-strict-s")
              (offers?
                raw
                (& (array-ref init.lists 0))
                "kex-strict-s-v00@openssh.com")))))
      (return (NoMatch)))
    (Candidate
      (Intersection
        (if ed
          (Ed25519)
          (RsaSha256))
        (and
          init.first-follows
          (not
            (and
              (wire.span-equals?
                raw
                (& (array-ref (array-ref init.lists 0).names 0))
                "curve25519-sha256")
              (wire.span-equals?
                raw
                (& (array-ref (array-ref init.lists 1).names 0))
                (if ed
                  "ssh-ed25519"
                  "rsa-sha2-256")))))
        (and initial (offers? raw (& (array-ref init.lists 0)) "ext-info-s"))))))