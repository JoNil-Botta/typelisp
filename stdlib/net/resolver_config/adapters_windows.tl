;# Checked Windows x64 GetAdaptersAddresses buffer decoder.
;# Absolute addresses in the image are used only to compute checked array offsets.
(import stdlib.byte_buf)
(import stdlib.net.dns_name)
(import stdlib.net.ip)
(import stdlib.net.resolver_config as config)

;: The logical extent excludes round-up padding. One byte tracks each aligned
;: eight-byte node slot, shared across every linked-list kind.
(defstruct Image
  (words (__tl_dyn-array u64))
  (base u64)
  (capacity i64)
  (occupied (__tl_dyn-array u8))
  (nodes i64)
  (units i64)
  (output-status config.ConfigStatus))

;: Resolve an aligned span without adding to an untrusted absolute address.
(define (offset
  [img : (& Image)]
  [address : u64]
  [size : i64]
  [alignment : u64]) : i64
  (when
    (or
      (< address img.base)
      (!= (bit-and address (- alignment 1)) 0)
      (< size 1)
      (> size img.capacity))
    (return -1))
  (let
    [delta : u64 (- address img.base)]
    (if (> delta (cast (- img.capacity size) : u64))
      -1
      (cast delta : i64))))

;: Naturally aligned scalar fields never straddle a backing word.
(define (field [img : (& Image)] [pos : i64] [mask : u64]) : u64
  (bit-and
    (shr (array-ref img.words (/ pos 8)) (cast (* (% pos 8) 8) : u64))
    mask))

;: Read a little-endian 32-bit unsigned field from a validated span.
(define (dword [img : (& Image)] [pos : i64]) : i64
  (cast (field img pos 0xffffffff) : i64))

;: Read a native pointer word without dereferencing it.
(define (edge [img : (& Image)] [pos : i64]) : u64
  (array-ref img.words (/ pos 8)))

;: ConfigMalformedAdapter denotes a structurally invalid adapter image.
(define (malformed [pos : i64]) : config.ConfigStatus
  (ConfigInvalid
    (config.error-at
      (ConfigAdapters)
      0
      (if (< pos 0)
        0
        pos)
      (ConfigMalformedAdapter))))

;: Bounded traversal exhaustion.
(define (limit [pos : i64]) : config.ConfigStatus
  (ConfigInvalid (config.error-at (ConfigAdapters) 0 pos (ConfigAdapterLimit))))

;: Claim a checked, complete node interval before following any of its edges.
(define (claim! [img : (&mut Image)] [pos : i64] [size : i64]) : config.ConfigStatus
  (when (>= img.nodes 4096) (return (limit pos)))
  (let
    [slot : i64 (/ pos 8)]
    [end : i64 (/ (+ pos size 7) 8)]
    (while (< slot end)
      (when (!= (array-ref img.occupied slot) 0) (return (malformed pos)))
      (set! (array-ref img.occupied slot) (cast 1 : u8))
      (set! slot (+ slot 1))))
  (set! img.nodes (+ img.nodes 1))
  (ConfigValid))

;: Versioned node prefixes may be followed by unknown, in-buffer fields.
(define (node-size [img : (& Image)] [pos : i64] [minimum : i64]) : i64
  (if (< pos 0)
    -1
    (let
      [size : i64 (dword img pos)]
      (if (or (< size minimum) (> size (- img.capacity pos)))
        -1
        size))))

;: Validate the complete unicast or DNS list. A unicast list returns its
;: eligibility separately so later invalid entries still reject the image.
(define (addresses!
  [img : (&mut Image)]
  [first : u64]
  [unicast : bool]
  [eligible : (&mut bool)]
  [builder : (&mut config.ConfigBuilder)]) : config.ConfigStatus
  (let
    [link : u64 first]
    (while (!= link 0)
      (let
        [pos : i64 (offset img link 4 8)]
        [size : i64
          (node-size
            img
            pos
            (if unicast
              44
              32))]
        (when (< size 0) (return (malformed pos)))
        (match (claim! img pos size)
          [(ConfigInvalid e) (return (ConfigInvalid e))]
          [_ unit])
        (let
          [length : i64 (cast (cast (dword img (+ pos 24)) : i32) : i64)]
          [addr : i64 (offset img (edge img (+ pos 16)) length 4)]
          (when
            (or (< addr 0) (and (!= length 16) (!= length 28)))
            (return (malformed pos)))
          (let
            [family : u64 (field img addr 65535)]
            (when
              (not
                (or
                  (and (= family 2) (= length 16))
                  (and (= family 23) (= length 28))))
              (return (malformed addr)))
            (if unicast
              (let
                [dad : i64 (dword img (+ pos 40))]
                (when (or (= dad 3) (= dad 4)) (set! (deref eligible) true)))
              (let
                [count : i64
                  (if (= family 2)
                    4
                    16)]
                [start : i64
                  (+
                    addr
                    (if (= family 2)
                      4
                      8))]
                [octets : byte_buf.ByteBuf (byte_buf.with-capacity count)]
                [i : i64 0]
                (while (< i count)
                  (set!
                    (array-ref octets.slots i)
                    (cast (field img (+ start i) 255) : u8))
                  (set! i (+ i 1)))
                (set! octets.len count)
                (match (ip.ip-from-bytes (byte_buf.as-bytes (& octets)))
                  [(IpOk ip-address)
                    (let
                      [scope : u32
                        (cast
                          (if (= family 2)
                            0
                            (dword img (+ addr 24)))
                          : u32)]
                      (match (config.add-server!
                        builder
                        (config.Nameserver ip-address (cast 53 : u16) scope)
                        (ConfigAdapters)
                        0
                        addr)
                        [(ConfigInvalid e)
                          (set! img.output-status (ConfigInvalid e))]
                        [_ unit]))]
                  [_ (return (malformed addr))])))))
        (set! link (edge img (+ pos 8)))))
    (ConfigValid)))

;: Read at most 256 WCHARs including the terminator. The empty primary suffix
;: means the adapter has no connection-specific suffix.
(define (suffix!
  [img : (&mut Image)]
  [pos : i64]
  [primary : bool]
  [builder : (&mut config.ConfigBuilder)]) : config.ConfigStatus
  (let
    [value : byte_buf.ByteBuf (byte_buf.with-capacity 255)]
    [i : i64 0]
    (while (< i 256)
      (let
        [at : i64 (+ pos (* i 2))]
        (when (or (< pos 0) (> at (- img.capacity 2))) (return (malformed at)))
        (when (>= img.units 65536) (return (limit at)))
        (set! img.units (+ img.units 1))
        (let
          [ch : u64 (field img at 65535)]
          (when
            (= ch 0)
            (when (and primary (= i 0)) (return (ConfigValid)))
            (match (dns_name.parse-bytes (byte_buf.as-bytes (& value)))
              [(DnsNameErr e)
                (return
                  (ConfigInvalid
                    (config.error-at
                      (ConfigAdapters)
                      0
                      at
                      (ConfigInvalidName e.kind))))]
              [(DnsNameOk name)
                (let
                  [j : i64 0]
                  (while (< j builder.suffix-len)
                    (when
                      (dns_name.equal?
                        (& name)
                        (& (array-ref builder.suffixes j)))
                      (return (ConfigValid)))
                    (set! j (+ j 1))))
                (match (config.add-suffix! builder name (ConfigAdapters) 0 pos)
                  [(ConfigInvalid e) (set! img.output-status (ConfigInvalid e))]
                  [_ unit])
                (return (ConfigValid))]))
          (when (or (> ch 127) (= i 255)) (return (malformed at)))
          (set! (array-ref value.slots i) (cast ch : u8))
          (set! value.len (+ i 1))))
      (set! i (+ i 1)))
    (malformed pos)))

;: Decode selected adapters in encounter order into an unpublished builder.
(define (walk! [img : (&mut Image)] [builder : (&mut config.ConfigBuilder)]) : config.ConfigStatus
  (let
    [link : u64 img.base]
    [adapters : i64 0]
    (while (!= link 0)
      (let
        [pos : i64 (offset img link 4 8)]
        [size : i64 (node-size img pos 108)]
        (when (< size 0) (return (malformed pos)))
        (when (= adapters 256) (return (limit pos)))
        (set! adapters (+ adapters 1))
        (match (claim! img pos size)
          [(ConfigInvalid e) (return (ConfigInvalid e))]
          [_ unit])
        (when
          (= (dword img (+ pos 104)) 1)
          (let
            [eligible : bool false]
            (match (addresses!
              img
              (edge img (+ pos 24))
              true
              (&mut eligible)
              builder)
              [(ConfigInvalid e) (return (ConfigInvalid e))]
              [_ unit])
            (when
              eligible
              (match (addresses!
                img
                (edge img (+ pos 48))
                false
                (&mut eligible)
                builder)
                [(ConfigInvalid e) (return (ConfigInvalid e))]
                [_ unit])
              (let
                [primary : u64 (edge img (+ pos 56))]
                (when
                  (!= primary 0)
                  (match (suffix! img (offset img primary 2 2) true builder)
                    [(ConfigInvalid e) (return (ConfigInvalid e))]
                    [_ unit])))
              (when
                (>= size 448)
                (let
                  [suffix : u64 (edge img (+ pos 440))]
                  (while (!= suffix 0)
                    (let
                      [s : i64 (offset img suffix 520 8)]
                      (when (< s 0) (return (malformed s)))
                      (match (claim! img s 520)
                        [(ConfigInvalid e) (return (ConfigInvalid e))]
                        [_ unit])
                      (match (suffix! img (+ s 8) false builder)
                        [(ConfigInvalid e) (return (ConfigInvalid e))]
                        [_ unit])
                      (set! suffix (edge img s)))))))))
        (set! link (edge img (+ pos 8)))))
    (match img.output-status
      [(ConfigInvalid _) img.output-status]
      [(ConfigValid)
        (if (= builder.server-len 0)
          (ConfigInvalid
            (config.ConfigError (ConfigAdapters) 0 0 (ConfigAdapterNoData) 0))
          (ConfigValid))])))

;: Ownership of the returned image is separate from the snapshot. No caller
;: can observe a valid prefix through this factory when later validation fails.
(define (decode
  [words : (__tl_dyn-array u64)]
  [base : u64]
  [capacity : i64]
  [hosts : config.HostsSnapshot]) : config.ResolverConfigResult
  (when
    (or
      (= base 0)
      (< capacity 108)
      (> capacity 1048576)
      (< (array-length words) (/ (+ capacity 7) 8)))
    (return
      (ResolverConfigErr
        (config.error-at (ConfigAdapters) 0 0 (ConfigMalformedAdapter)))))
  (let
    [img : Image
      (Image
        words
        base
        capacity
        (__tl_make-array u8 (/ (+ capacity 7) 8))
        0
        0
        (ConfigValid))]
    [builder : config.ConfigBuilder (config.empty-config hosts)]
    (match (walk! (&mut img) (&mut builder))
      [(ConfigInvalid e) (ResolverConfigErr e)]
      [_ (ResolverConfigOk (config.finish-config builder))])))