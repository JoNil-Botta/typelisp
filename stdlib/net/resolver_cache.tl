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
  (:must-use)
  (CacheMiss)
  (PositiveHit PositiveAnswer)
  (NegativeHit NegativeKind)
  (LookupTimeError))

;: Whether a validated response was retained, including typed time rejection.
(defenum InsertResult
  (:must-use)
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
;: allocator header. Its resolver owner holds a two-word dynamic array descriptor.
;: Table order is oldest to newest, independent of payload order.
(defstruct CacheStorage
  (:opaque)
  (count i64)
  (used i64)
  (last-now i64)
  (entries (Array CacheEntry 256))
  (payload (Array u8 255960)))

;: Store one value per Resolver and mutate it through an exclusive borrow.
(defstruct Cache
  (storage CacheStorage (:opaque)))

;: Construct an empty cache in the caller's inline storage.
(define (empty) : Cache
  (array-ref (make-array Cache 1) 0))

;: Allocate one zeroed cache directly in its final arena storage.
(define (allocate) : (__tl_dyn-array Cache)
  (__tl_make-array Cache 1))

;: Full retained size, covering padding and unused capacity.
(define (retained-bytes) : i64
  (+
    (comptime (size-of (type Cache)))
    (comptime (size-of (type (__tl_dyn-array Cache))))))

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

;: Maximum lifetime in seconds for a validated positive answer.
(define positive-ttl-max : i64
  86400)

;: Maximum lifetime in seconds for a validated negative answer.
(define negative-ttl-max : i64
  3600)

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

;: Absolute expiry for a validated positive observed at a monotonic time.
(define (positive-expiry [observed : i64] [ttl : i64]) : i64
  (expiry-ms
    observed
    (if (> ttl 0)
      ttl
      0)
    positive-ttl-max))

;: Absolute expiry for a validated negative, or the observation time if uncached.
(define (negative-expiry [observed : i64] [soa : NegativeSoa]) : i64
  (match soa
    [(NoSoa) observed]
    [(ValidatedSoa ttl minimum)
      (if (or
        (<= ttl 0)
        (<= minimum 0)
        (> ttl 4294967295)
        (> minimum 4294967295))
        observed
        (expiry-ms
          observed
          (if (< ttl minimum)
            ttl
            minimum)
          negative-ttl-max))]))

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

;: Compact once in physical order, then filter the LRU table in place.
;: Each packed key has at least one byte. Temporarily use its first byte to
;: find the LRU slot from the physical cursor, saving the original byte by slot.
(define (compact-expired! [storage : (&mut CacheStorage)] [now : i64]) : unit
  (let
    [first-bytes : (Array u8 256) (make-array u8 256)]
    [slot : i64 0]
    [read : i64 0]
    [write : i64 0]
    (while (< slot storage.count)
      (let
        [offset : i64 (array-ref storage.entries slot).offset]
        (set! (array-ref first-bytes slot) (array-ref storage.payload offset))
        (set! (array-ref storage.payload offset) (cast slot : u8)))
      (+= slot 1))
    (while (< read storage.used)
      (let
        [index : i64 (cast (array-ref storage.payload read) : i64)]
        [entry : CacheEntry (array-ref storage.entries index)]
        [size : i64 (entry-bytes entry)]
        (when
          (> entry.expiry now)
          (set! (array-ref storage.payload write) (array-ref first-bytes index))
          (when
            (< write read)
            (let
              [i : i64 1]
              (while (< i size)
                (set!
                  (array-ref storage.payload (+ write i))
                  (array-ref storage.payload (+ read i)))
                (+= i 1))))
          (set! (array-ref storage.entries index).offset write)
          (+= write size))
        (+= read size)))
    (set! storage.used write)
    (set! slot 0)
    (set! write 0)
    (while (< slot storage.count)
      (let
        [entry : CacheEntry (array-ref storage.entries slot)]
        (when
          (> entry.expiry now)
          (set! (array-ref storage.entries write) entry)
          (+= write 1)))
      (+= slot 1))
    (set! storage.count write)))

;: The ordinary hit path only scans metadata.
(define (purge-expired! [storage : (&mut CacheStorage)] [now : i64]) : unit
  (let
    [index : i64 0]
    (while (< index storage.count)
      (when
        (<= (array-ref storage.entries index).expiry now)
        (return (compact-expired! storage now)))
      (+= index 1))))

;: Clear in bounded work, retaining the clock high-water mark.
(define (clear! [cache : (&mut cache Cache)]) : unit
  (set! cache.storage.entries (make-array CacheEntry 256))
  (set! cache.storage.payload (make-array u8 255960))
  (set! cache.storage.count 0)
  (set! cache.storage.used 0))

;: Begin a new snapshot generation with an empty cache and a fresh clock.
(define (reset! [cache : (&mut Cache)]) : unit
  (set! cache.storage.count 0)
  (set! cache.storage.used 0)
  (set! cache.storage.last-now 0))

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

;: Inspect live positives without updating recency. A terminal denial can
;: invalidate both exact keys and cached aliases ending at that terminal.
(define (has-positive?
  [cache : (& Cache)]
  [name : (& wire.DnsName)]
  [now : i64]) : bool
  (let
    [index : i64 0]
    (while (< index cache.storage.count)
      (let
        [entry : CacheEntry (array-ref cache.storage.entries index)]
        (when
          (and
            (> entry.address-count 0)
            (> entry.expiry now)
            (or
              (key-name-eq? (& cache.storage) entry name)
              (terminal-name-eq? (& cache.storage) entry name)))
          (return true)))
      (+= index 1))
    false))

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

;: Retain a staged positive with its original absolute expiry.
(define (retain-positive!
  [cache : (&mut cache Cache)]
  [question : (& wire.DnsQuestion)]
  [now : i64]
  [targets : (& targets (Slice wire.DnsName))]
  [addresses : (& (Slice ip.IpAddr))]
  [expiry : i64]) : InsertResult
  (let
    [storage : (&mut cache CacheStorage) (&mut cache.storage)]
    (unless (accept-time! storage now) (return (InsertTimeError)))
    (purge-expired! storage now)
    (when
      (or
        (<= expiry now)
        (> expiry (positive-expiry now positive-ttl-max))
        (not (supported-question? question))
        (not (name-fits? (& question.name)))
        (> (length targets) 8))
      (return (Uncached)))
    (match (policy.select-addresses
      (if (= question.qtype 1)
        (OnlyV4)
        (OnlyV6))
      addresses)
      [(AddressLimit) (Uncached)]
      [(Selected selected)
        (if (= selected.len 0)
          (Uncached)
          (store-positive! storage question targets (& selected) expiry))])))

;: Insert validated terminal addresses under the original IN question.
;: Targets are the ordered CNAME chain, excluding the original owner. TTL is
;: the query validator's minimum across the addresses and all CNAME hops.
(define (insert-positive!
  [cache : (&mut Cache)]
  [question : (& wire.DnsQuestion)]
  [now : i64]
  [targets : (& (Slice wire.DnsName))]
  [addresses : (& (Slice ip.IpAddr))]
  [ttl : i64]) : InsertResult
  (retain-positive!
    cache
    question
    now
    targets
    addresses
    (positive-expiry now ttl)))

;: Retain a staged negative under the denied terminal and its original expiry.
(define (retain-negative!
  [cache : (&mut cache Cache)]
  [question : (& wire.DnsQuestion)]
  [now : i64]
  [terminal : (& wire.DnsName)]
  [kind : NegativeKind]
  [expiry : i64]) : InsertResult
  (let
    [storage : (&mut cache CacheStorage) (&mut cache.storage)]
    (unless (accept-time! storage now) (return (InsertTimeError)))
    (purge-expired! storage now)
    (unless
      (and
        (> expiry now)
        (<= expiry (expiry-ms now negative-ttl-max negative-ttl-max))
        (supported-question? question)
        (name-fits? terminal))
      (return (Uncached)))
    (let
      [qtype : u16
        (if (= kind (NameError))
          0
          question.qtype)]
      (remove-conflicts! storage qtype terminal terminal false)
      (make-room! storage terminal.len)
      (set!
        (array-ref storage.entries storage.count)
        (CacheEntry expiry storage.used 0 0 qtype (cast terminal.len : u8) 0))
      (push-name! storage terminal)
      (+= storage.count 1)
      (Cached))))

;: Insert a negative only under the denied terminal name. SOA TTL and MINIMUM
;: must both be validated unsigned 32-bit wire values.
(define (insert-negative!
  [cache : (&mut Cache)]
  [question : (& wire.DnsQuestion)]
  [now : i64]
  [terminal : (& wire.DnsName)]
  [kind : NegativeKind]
  [soa : NegativeSoa]) : InsertResult
  (retain-negative! cache question now terminal kind (negative-expiry now soa)))