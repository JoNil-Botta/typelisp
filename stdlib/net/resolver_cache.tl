;# Bounded per-resolver cache over validated IN/A and IN/AAAA outcomes.
;# All mutations use caller-supplied monotonic milliseconds.
(import stdlib.net.dns.wire)
(import stdlib.net.ip)
(import stdlib.net.resolver_policy as policy)

;: A detached hit. The original question owns the first CNAME edge, and each
;: target owns the next edge. The final target (or the question) is the terminal.
(defstruct PositiveAnswer
  (addresses policy.Addresses)
  (targets (Array wire.DnsName 8))
  (target-count i64))

;: Negatives refer to the exact name looked up, which may be a CNAME terminal.
(defenum NegativeKind
  (NameError)
  (NoAddressData))

;: SOA metadata from the query validator. Invalid or absent SOA uses NoSoa.
(defenum NegativeSoa
  (NoSoa)
  (ValidatedSoa i64 i64))

;: A detached answer, a miss, or an invalid timestamp.
(defenum LookupResult
  (CacheMiss)
  (PositiveHit PositiveAnswer)
  (NegativeHit NegativeKind)
  (LookupTimeError))

;: Whether a validated response was retained, including typed time rejection.
(defenum InsertResult
  (Cached)
  (Uncached)
  (InsertTimeError))

;: Packed payload: key wire bytes, length-prefixed CNAME targets, address bytes.
;: QTYPE zero denotes NXDOMAIN. A nonzero QTYPE with no addresses denotes NODATA.
(defstruct CacheEntry
  (expiry i64)
  (offset i64)
  (chain-bytes u16)
  (terminal-delta u16)
  (qtype u16)
  (name-bytes u8)
  (address-count u8))

;: Inline storage, including all reserved capacity. No cache allocation or
;: allocator header: 24 bytes of counters + 256 * 24 bytes + 255976 bytes.
;: Table order is oldest to newest, independent of payload order.
(defstruct CacheStorage
  (:opaque)
  (count i64)
  (used i64)
  (last-now i64)
  (entries (Array CacheEntry 256))
  (payload (Array u8 255976)))

;: Store one value per Resolver and mutate it through an exclusive borrow.
(defstruct Cache
  (storage CacheStorage (:opaque)))

;: Construct an empty cache in the caller's inline storage.
(define (empty) : Cache
  (Cache
    (CacheStorage 0 0 0 (make-array CacheEntry 256) (make-array u8 255976))))

;: Full retained size, covering padding and unused capacity.
(define (retained-bytes) : i64
  (comptime (size-of (type Cache))))

;: Number of live entries after the last operation.
(define (key-count [cache : (& Cache)]) : i64
  cache.storage.count)

;: The amount of the reserved payload slab occupied by current entries.
(define (payload-bytes [cache : (& Cache)]) : i64
  cache.storage.used)

;: Reserved payload bytes after accounting for the fixed metadata.
(define (payload-capacity [cache : (& Cache)]) : i64
  (length cache.storage.payload))

;: Advance the high-water mark only for a valid timestamp.
(define (accept-time! [storage : (&mut CacheStorage)] [now : i64]) : bool
  (when (< now storage.last-now) (return false))
  (set! storage.last-now now)
  true)

;: Compute saturating expiry after bounding the duration in seconds.
(define (expiry-ms [now : i64] [ttl : i64] [cap : i64]) : i64
  (let
    [duration : i64
      (*
        1000
        (if (> ttl cap)
          cap
          ttl))]
    [max-time : i64 9223372036854775807]
    (if (> now (- max-time duration))
      max-time
      (+ now duration))))

;: Packed address width, selected by the IN question type.
(define (address-width [qtype : u16]) : i64
  (if (= qtype 1)
    4
    16))

;: All payload lengths are bounded before packing, so the sum fits in i64.
(define (entry-bytes [entry : CacheEntry]) : i64
  (+
    (+ (cast entry.name-bytes : i64) (cast entry.chain-bytes : i64))
    (* (cast entry.address-count : i64) (address-width entry.qtype))))

;: Close one payload gap and keep the surviving entries in access order.
(define (remove-entry! [storage : (&mut CacheStorage)] [index : i64]) : unit
  (let
    [entry : CacheEntry (array-ref storage.entries index)]
    [size : i64 (entry-bytes entry)]
    [old-used : i64 storage.used]
    [cursor : i64 entry.offset]
    (-= storage.used size)
    (while (< cursor storage.used)
      (set!
        (array-ref storage.payload cursor)
        (array-ref storage.payload (+ cursor size)))
      (+= cursor 1))
    (while (< cursor old-used)
      (set! (array-ref storage.payload cursor) 0)
      (+= cursor 1))
    (-= storage.count 1)
    (set! cursor 0)
    (while (< cursor storage.count)
      (let
        [source : i64
          (if (< cursor index)
            cursor
            (+ cursor 1))]
        [next : CacheEntry (array-ref storage.entries source)]
        (when (> next.offset entry.offset) (-= next.offset size))
        (set! (array-ref storage.entries cursor) next))
      (+= cursor 1))
    (set! (array-ref storage.entries storage.count) (CacheEntry 0 0 0 0 0 0 0))))

;: Remove every entry that expires at or before the accepted timestamp.
(define (purge-expired! [storage : (&mut CacheStorage)] [now : i64]) : unit
  (let
    [index : i64 0]
    (while (< index storage.count)
      (if (<= (array-ref storage.entries index).expiry now)
        (remove-entry! storage index)
        (+= index 1)))))

;: Clear in bounded work, retaining the clock high-water mark.
(define (clear! [cache : (&mut cache Cache)]) : unit
  (set! cache.storage.entries (make-array CacheEntry 256))
  (set! cache.storage.payload (make-array u8 255976))
  (set! cache.storage.count 0)
  (set! cache.storage.used 0))

;: The resolver cache handles the same two question types as the DNS encoder.
(define (supported-question? [question : (& wire.DnsQuestion)]) : bool
  (and (= question.qclass 1) (or (= question.qtype 1) (= question.qtype 28))))

;: Check the length of a validated wire name before copying or narrowing.
(define (name-fits? [name : (& wire.DnsName)]) : bool
  (and (> name.len 0) (<= name.len (length name.octets))))

;: Compare the exact wire bytes, including label boundaries.
(define (packed-name-eq?
  [storage : (& CacheStorage)]
  [offset : i64]
  [size : i64]
  [name : (& wire.DnsName)]) : bool
  (when (!= size name.len) (return false))
  (let
    [index : i64 0]
    (while (< index size)
      (when
        (!=
          (array-ref storage.payload (+ offset index))
          (array-ref name.octets index))
        (return false))
      (+= index 1))
    true))

;: Compare a key in the slab without constructing a temporary name.
(define (key-name-eq?
  [storage : (& CacheStorage)]
  [entry : CacheEntry]
  [name : (& wire.DnsName)]) : bool
  (packed-name-eq? storage entry.offset (cast entry.name-bytes : i64) name))

;: Compare the final CNAME target or the original owner for a direct answer.
(define (terminal-name-eq?
  [storage : (& CacheStorage)]
  [entry : CacheEntry]
  [name : (& wire.DnsName)]) : bool
  (if (= entry.terminal-delta 0)
    (key-name-eq? storage entry name)
    (let
      [prefix : i64 (+ entry.offset (cast entry.terminal-delta : i64))]
      (packed-name-eq?
        storage
        (+ prefix 1)
        (cast (array-ref storage.payload prefix) : i64)
        name))))

;: Write validated bytes into reserved payload space.
(define (push-octets! [storage : (&mut CacheStorage)] [octets : (& (Slice u8))]) : unit
  (let
    [index : i64 0]
    (while (< index (length octets))
      (set! (array-ref storage.payload storage.used) (array-ref octets index))
      (+= storage.used 1)
      (+= index 1))))

;: Store only the used prefix of a validated wire name.
(define (push-name! [storage : (&mut CacheStorage)] [name : (& wire.DnsName)]) : unit
  (push-octets! storage (slice-view name.octets 0 name.len)))

;: Decode a packed answer into detached fixed storage.
(define (read-positive [storage : (& CacheStorage)] [entry : CacheEntry]) : PositiveAnswer
  (let
    [answer : PositiveAnswer
      (PositiveAnswer (policy.empty-addresses) (make-array wire.DnsName 8) 0)]
    [cursor : i64 (+ entry.offset (cast entry.name-bytes : i64))]
    [address-start : i64 (+ cursor (cast entry.chain-bytes : i64))]
    (while (< cursor address-start)
      (let
        [size : i64 (cast (array-ref storage.payload cursor) : i64)]
        [name : wire.DnsName (wire.root-name)]
        [index : i64 0]
        (+= cursor 1)
        (set! name.len size)
        (while (< index size)
          (set!
            (array-ref name.octets index)
            (array-ref storage.payload cursor))
          (+= cursor 1)
          (+= index 1))
        (set! (array-ref answer.targets answer.target-count) name)
        (+= answer.target-count 1)))
    (while (< answer.addresses.len (cast entry.address-count : i64))
      (let
        [index : i64 0]
        (if (= entry.qtype 1)
          (let
            [octets : (Array u8 4) (make-array u8 4)]
            (while (< index 4)
              (set! (array-ref octets index) (array-ref storage.payload cursor))
              (+= cursor 1)
              (+= index 1))
            (set!
              (array-ref answer.addresses.slots answer.addresses.len)
              (V4 (ip.Ipv4Addr octets))))
          (let
            [octets : (Array u8 16) (make-array u8 16)]
            (while (< index 16)
              (set! (array-ref octets index) (array-ref storage.payload cursor))
              (+= cursor 1)
              (+= index 1))
            (set!
              (array-ref answer.addresses.slots answer.addresses.len)
              (V6 (ip.Ipv6Addr octets))))))
      (+= answer.addresses.len 1))
    answer))

;: Expire stale records and move a hit to the newest table position.
;: Recency is represented by order, so equal times never tie and no sequence
;: counter can wrap. The result owns all of its data.
(define (lookup!
  [cache : (&mut cache Cache)]
  [question : (& wire.DnsQuestion)]
  [now : i64]) : LookupResult
  (let
    [storage : (&mut cache CacheStorage) (&mut cache.storage)]
    (unless (accept-time! storage now) (return (LookupTimeError)))
    (purge-expired! storage now)
    (unless (supported-question? question) (return (CacheMiss)))
    (let
      [index : i64 0]
      (while (< index storage.count)
        (let
          [entry : CacheEntry (array-ref storage.entries index)]
          (when
            (and
              (or (= entry.qtype 0) (= entry.qtype question.qtype))
              (key-name-eq? storage entry (& question.name)))
            (while (< (+ index 1) storage.count)
              (set!
                (array-ref storage.entries index)
                (array-ref storage.entries (+ index 1)))
              (+= index 1))
            (set! (array-ref storage.entries index) entry)
            (return
              (cond
                [(= entry.qtype 0) (NegativeHit (NameError))]
                [(= entry.address-count 0) (NegativeHit (NoAddressData))]
                [else (PositiveHit (read-positive storage entry))]))))
        (+= index 1)))
    (CacheMiss)))

;: Compare the exact key and the terminal address set. Only a cacheable
;: response invalidates conflicts. An incoming NXDOMAIN covers both QTYPEs.
(define (remove-conflicts!
  [storage : (&mut CacheStorage)]
  [qtype : u16]
  [key : (& wire.DnsName)]
  [terminal : (& wire.DnsName)]
  [positive : bool]) : unit
  (let
    [index : i64 0]
    (while (< index storage.count)
      (let
        [entry : CacheEntry (array-ref storage.entries index)]
        (if (and
          (or (= qtype 0) (= entry.qtype 0) (= qtype entry.qtype))
          (or
            (key-name-eq? storage entry key)
            (if positive
              (and
                (= entry.address-count 0)
                (key-name-eq? storage entry terminal))
              (terminal-name-eq? storage entry key))))
          (remove-entry! storage index)
          (+= index 1))))))

;: Evict the least recent live entries until both budgets fit.
(define (make-room! [storage : (&mut CacheStorage)] [size : i64]) : unit
  (while (or
    (= storage.count (length storage.entries))
    (> size (- (length storage.payload) storage.used)))
    (remove-entry! storage 0)))

;: Validate the packed size before changing live entries or writing to the slab.
(define (store-positive!
  [storage : (&mut CacheStorage)]
  [question : (& wire.DnsQuestion)]
  [targets : (& targets (Slice wire.DnsName))]
  [addresses : (& policy.Addresses)]
  [expiry : i64]) : InsertResult
  (let
    [entry : CacheEntry
      (CacheEntry
        expiry
        0
        0
        0
        question.qtype
        (cast question.name.len : u8)
        (cast addresses.len : u8))]
    [target-index : i64 0]
    (while (< target-index (length targets))
      (let
        [target : (& targets wire.DnsName) (& (array-ref targets target-index))]
        (unless (name-fits? target) (return (Uncached)))
        (set!
          entry.terminal-delta
          (+ (cast entry.name-bytes : u16) entry.chain-bytes))
        (+= entry.chain-bytes (cast (+ 1 target.len) : u16)))
      (+= target-index 1))
    (let
      [size : i64 (entry-bytes entry)]
      [terminal : wire.DnsName
        (if (= (length targets) 0)
          question.name
          (array-ref targets (- (length targets) 1)))]
      (when (> size (length storage.payload)) (return (Uncached)))
      (remove-conflicts!
        storage
        question.qtype
        (& question.name)
        (& terminal)
        true)
      (make-room! storage size)
      (set! entry.offset storage.used)
      (push-name! storage (& question.name))
      (set! target-index 0)
      (while (< target-index (length targets))
        (let
          [target : (& targets wire.DnsName)
            (& (array-ref targets target-index))]
          (set! (array-ref storage.payload storage.used) (cast target.len : u8))
          (+= storage.used 1)
          (push-name! storage target))
        (+= target-index 1))
      (let
        [index : i64 0]
        (while (< index addresses.len)
          (match (policy.address-ref addresses index)
            [(V4 address) (push-octets! storage (& address.octets))]
            [(V6 address) (push-octets! storage (& address.octets))])
          (+= index 1)))
      (set! (array-ref storage.entries storage.count) entry)
      (+= storage.count 1)
      (Cached))))

;: Insert validated terminal addresses under the original IN question.
;: Targets are the ordered CNAME chain, excluding the original owner. TTL is
;: the query validator's minimum across the addresses and all CNAME hops.
(define (insert-positive!
  [cache : (&mut cache Cache)]
  [question : (& wire.DnsQuestion)]
  [now : i64]
  [targets : (& targets (Slice wire.DnsName))]
  [addresses : (& (Slice ip.IpAddr))]
  [ttl : i64]) : InsertResult
  (let
    [storage : (&mut cache CacheStorage) (&mut cache.storage)]
    (unless (accept-time! storage now) (return (InsertTimeError)))
    (purge-expired! storage now)
    (when
      (or
        (<= ttl 0)
        (not (supported-question? question))
        (not (name-fits? (& question.name)))
        (> (length targets) 8))
      (return (Uncached)))
    (let
      [expiry : i64 (expiry-ms now ttl 86400)]
      (when (= expiry now) (return (Uncached)))
      (match (policy.select-addresses
        (if (= question.qtype 1)
          (OnlyV4)
          (OnlyV6))
        addresses)
        [(AddressLimit) (Uncached)]
        [(Selected selected)
          (if (= selected.len 0)
            (Uncached)
            (store-positive! storage question targets (& selected) expiry))]))))

;: Insert a negative only under the denied terminal name. SOA TTL and MINIMUM
;: must both be validated unsigned 32-bit wire values.
(define (insert-negative!
  [cache : (&mut cache Cache)]
  [question : (& wire.DnsQuestion)]
  [now : i64]
  [terminal : (& wire.DnsName)]
  [kind : NegativeKind]
  [soa : NegativeSoa]) : InsertResult
  (let
    [storage : (&mut cache CacheStorage) (&mut cache.storage)]
    (unless (accept-time! storage now) (return (InsertTimeError)))
    (purge-expired! storage now)
    (unless
      (and (supported-question? question) (name-fits? terminal))
      (return (Uncached)))
    (match soa
      [(NoSoa) (Uncached)]
      [(ValidatedSoa ttl minimum)
        (when
          (or
            (<= ttl 0)
            (<= minimum 0)
            (> ttl 4294967295)
            (> minimum 4294967295))
          (return (Uncached)))
        (let
          [expiry : i64
            (expiry-ms
              now
              (if (< ttl minimum)
                ttl
                minimum)
              3600)]
          [qtype : u16
            (if (= kind (NameError))
              0
              question.qtype)]
          (when (= expiry now) (return (Uncached)))
          (remove-conflicts! storage qtype terminal terminal false)
          (make-room! storage terminal.len)
          (set!
            (array-ref storage.entries storage.count)
            (CacheEntry
              expiry
              storage.used
              0
              0
              qtype
              (cast terminal.len : u8)
              0))
          (push-name! storage terminal)
          (+= storage.count 1)
          (Cached))])))