(import stdlib.io)
(import stdlib.net.dns.wire)
(import stdlib.net.ip)
(import stdlib.net.resolver_cache as cache)
(import stdlib.net.resolver_policy as policy)
(import stdlib.profile)
(import stdlib.string)
(import stdlib.test)

(define (name [spelling : (& str)]) : wire.DnsName
  (match (wire.parse-name spelling)
    [(DnsNameOk parsed) parsed]
    [_ (io.panic "invalid fixture name")]))

(define (question [spelling : (& str)] [qtype : u16]) : wire.DnsQuestion
  (wire.DnsQuestion (name spelling) qtype 1))

(define (indexed [base : wire.DnsName] [index : i64] [qtype : u16]) : wire.DnsQuestion
  (set! (array-ref base.octets 1) (cast (+ 97 (% index 26)) : u8))
  (set! (array-ref base.octets 2) (cast (+ 97 (% (/ index 26) 26)) : u8))
  (set! (array-ref base.octets 3) (cast (+ 97 (/ index 676)) : u8))
  (wire.DnsQuestion base qtype 1))

(define (soa [ttl : i64]) : cache.NegativeSoa
  (ValidatedSoa ttl ttl))

(define (check-insert
  [result : cache.InsertResult]
  [expected : cache.InsertResult]
  [message : String]) : unit
  (test.assert-true (= result expected) message))

(define (check-miss [result : cache.LookupResult] [message : String]) : unit
  (match result
    [(CacheMiss) unit]
    [_ (io.panic message)]))

(define (check-negative
  [result : cache.LookupResult]
  [kind : cache.NegativeKind]) : unit
  (match result
    [(NegativeHit actual) (test.assert-true (= kind actual) "negative kind")]
    [_ (io.panic "expected negative hit")]))

(define (positive [result : cache.LookupResult]) : cache.PositiveAnswer
  (match result
    [(PositiveHit answer) answer]
    [_ (io.panic "expected positive hit")]))

(define (check-keys) : unit
  (let
    [state : cache.Cache (cache.empty)]
    [independent : cache.Cache (cache.empty)]
    [a : wire.DnsQuestion (question "ALIAS.example." 1)]
    [aaaa : wire.DnsQuestion (question "alias.EXAMPLE" 28)]
    [mixed : wire.DnsQuestion (question "Alias.Example" 1)]
    [foreign : wire.DnsQuestion (wire.DnsQuestion a.name 1 3)]
    [unsupported : wire.DnsQuestion (wire.DnsQuestion a.name 15 1)]
    [mid : wire.DnsQuestion (question "middle.example." 1)]
    [terminal : wire.DnsQuestion (question "end.example." 1)]
    [terminal-v6 : wire.DnsQuestion (question "end.example." 28)]
    [targets : (Array wire.DnsName 2) (array mid.name terminal.name)]
    [first : ip.IpAddr (V4 (ip.ipv4 192 0 2 1))]
    [second : ip.IpAddr (V4 (ip.ipv4 192 0 2 2))]
    [addresses : (Array ip.IpAddr 3) (array second first second)]
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& a)
        0
        (& a.name)
        (NameError)
        (soa 10))
      (Cached)
      "NXDOMAIN")
    (check-negative (cache.lookup! (&mut state) (& aaaa) 0) (NameError))
    (check-miss (cache.lookup! (&mut state) (& foreign) 0) "IN class only")
    (check-miss
      (cache.lookup! (&mut state) (& unsupported) 0)
      "A and AAAA only")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& foreign)
        0
        (& a.name)
        (NoAddressData)
        (soa 10))
      (Uncached)
      "foreign class cannot replace an IN hit")
    (check-insert
      (cache.insert-positive! (&mut state) (& a) 0 (& targets) (& addresses) 1)
      (Cached)
      "positive replaces NXDOMAIN")
    (check-miss
      (cache.lookup! (&mut state) (& aaaa) 0)
      "positive is type-specific")
    (check-miss (cache.lookup! (&mut state) (& mid) 0) "no intermediate key")
    (check-miss
      (cache.lookup! (&mut state) (& terminal) 0)
      "no synthesized terminal key")
    (check-miss
      (cache.lookup! (&mut independent) (& a) 0)
      "cache instances are independent")
    (let
      [answer : cache.PositiveAnswer
        (positive (cache.lookup! (&mut state) (& mixed) 0))]
      (check-insert
        (cache.insert-negative!
          (&mut state)
          (& a)
          0
          (& terminal.name)
          (NoAddressData)
          (soa 10))
        (Cached)
        "terminal NODATA replaces a dependent positive")
      (check-miss
        (cache.lookup! (&mut state) (& a) 0)
        "NODATA is not cached against alias")
      (check-negative
        (cache.lookup! (&mut state) (& terminal) 0)
        (NoAddressData))
      (check-miss
        (cache.lookup! (&mut state) (& terminal-v6) 0)
        "NODATA is type-specific")
      (test.assert-i64-eq answer.target-count 2 "detached CNAME chain")
      (test.assert-true
        (wire.name-eq? (& (array-ref answer.targets 0)) (& mid.name))
        "first CNAME target")
      (test.assert-true
        (wire.name-eq? (& (array-ref answer.targets 1)) (& terminal.name))
        "canonical terminal")
      (test.assert-i64-eq answer.addresses.len 2 "deduplicated addresses")
      (test.assert-true
        (ip.ip-eq? (policy.address-ref (& answer.addresses) 0) (& first))
        "sorted first address")
      (test.assert-true
        (ip.ip-eq? (policy.address-ref (& answer.addresses) 1) (& second))
        "sorted second address"))
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& terminal-v6)
        0
        (& terminal.name)
        (NoAddressData)
        (soa 10))
      (Cached)
      "cross-type NODATA entries coexist")
    (test.assert-i64-eq (cache.key-count (& state)) 2 "two NODATA keys")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& a)
        0
        (& terminal.name)
        (NameError)
        (soa 10))
      (Cached)
      "terminal NXDOMAIN replaces both type-specific entries")
    (test.assert-i64-eq (cache.key-count (& state)) 1 "one NXDOMAIN key")
    (check-negative (cache.lookup! (&mut state) (& terminal-v6) 0) (NameError))
    (check-miss
      (cache.lookup! (&mut state) (& a) 0)
      "NXDOMAIN does not deny the alias")
    (check-miss
      (cache.lookup! (&mut state) (& mid) 0)
      "no intermediate negative key")
    (check-insert
      (cache.insert-positive! (&mut state) (& a) 0 (& targets) (& addresses) 1)
      (Cached)
      "positive terminal replaces contradictory negative")
    (check-miss
      (cache.lookup! (&mut state) (& terminal-v6) 0)
      "terminal now known to exist")))

(define (check-chain-limit) : unit
  (let
    [state : cache.Cache (cache.empty)]
    [original : wire.DnsQuestion (question "alias.test" 1)]
    [base : wire.DnsName (name "aaa.target.test")]
    [targets : (Array wire.DnsName 9) (make-array wire.DnsName 9)]
    [addresses : (Array ip.IpAddr 1) (array (V4 (ip.ipv4 192 0 2 4)))]
    [index : i64 0]
    (while (< index 9)
      (let
        [target : wire.DnsQuestion (indexed base index 1)]
        (set! (array-ref targets index) target.name))
      (+= index 1))
    (check-insert
      (cache.insert-positive!
        (&mut state)
        (& original)
        0
        (slice-view targets 0 8)
        (& addresses)
        1)
      (Cached)
      "eight CNAME links fit")
    (check-insert
      (cache.insert-positive!
        (&mut state)
        (& original)
        0
        (& targets)
        (& addresses)
        1)
      (Uncached)
      "over-limit chain does not replace")
    (let
      [answer : cache.PositiveAnswer
        (positive (cache.lookup! (&mut state) (& original) 0))]
      (test.assert-i64-eq answer.target-count 8 "eight CNAME links retained")
      (set! index 0)
      (while (< index 8)
        (test.assert-true
          (wire.name-eq?
            (& (array-ref answer.targets index))
            (& (array-ref targets index)))
          "ordered CNAME targets")
        (+= index 1)))))

(define (check-time) : unit
  (let
    [state : cache.Cache (cache.empty)]
    [q : wire.DnsQuestion (question "clock.example." 1)]
    [targets : (Array wire.DnsName 0) (make-array wire.DnsName 0)]
    [addresses : (Array ip.IpAddr 1) (array (V4 (ip.ipv4 192 0 2 3)))]
    [max-time : i64 9223372036854775807]
    (match (cache.lookup! (&mut state) (& q) -1)
      [(LookupTimeError) unit]
      [_ (io.panic "negative lookup timestamp accepted")])
    (check-insert
      (cache.insert-positive! (&mut state) (& q) -1 (& targets) (& addresses) 1)
      (InsertTimeError)
      "negative positive-insertion timestamp")
    (check-insert
      (cache.insert-positive! (&mut state) (& q) 5 (& targets) (& addresses) 0)
      (Uncached)
      "TTL zero never cached")
    (check-miss (cache.lookup! (&mut state) (& q) 5) "TTL zero miss")
    (check-insert
      (cache.insert-positive! (&mut state) (& q) 5 (& targets) (& addresses) 1)
      (Cached)
      "one second TTL")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        1004
        (& q.name)
        (NameError)
        (NoSoa))
      (Uncached)
      "negative without SOA preserves useful state")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        1004
        (& q.name)
        (NameError)
        (ValidatedSoa 9 0))
      (Uncached)
      "SOA negative TTL zero")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        1004
        (& q.name)
        (NameError)
        (ValidatedSoa -1 9))
      (Uncached)
      "invalid SOA TTL")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        1004
        (& q.name)
        (NameError)
        (ValidatedSoa 9 4294967296))
      (Uncached)
      "invalid SOA MINIMUM")
    (let
      [answer : cache.PositiveAnswer
        (positive (cache.lookup! (&mut state) (& q) 1004))]
      (test.assert-i64-eq answer.addresses.len 1 "one ms before expiry"))
    (match (cache.lookup! (&mut state) (& q) 1003)
      [(LookupTimeError) unit]
      [_ (io.panic "regressing lookup while entry is live")])
    (check-miss
      (cache.lookup! (&mut state) (& q) 1005)
      "positive expires at equality")
    (match (cache.lookup! (&mut state) (& q) 1004)
      [(LookupTimeError) unit]
      [_ (io.panic "regressing lookup resurrected an expired entry")])
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        1004
        (& q.name)
        (NoAddressData)
        (soa 1))
      (InsertTimeError)
      "regressing negative-insertion timestamp")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        1005
        (& q.name)
        (NoAddressData)
        (ValidatedSoa 2 1))
      (Cached)
      "SOA MINIMUM determines expiry")
    (check-negative (cache.lookup! (&mut state) (& q) 2004) (NoAddressData))
    (check-miss
      (cache.lookup! (&mut state) (& q) 2005)
      "negative expires at equality")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        2005
        (& q.name)
        (NameError)
        (ValidatedSoa 1 2))
      (Cached)
      "SOA TTL determines expiry")
    (check-miss (cache.lookup! (&mut state) (& q) 3005) "SOA TTL expiration")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        3005
        (& q.name)
        (NameError)
        (soa 4294967295))
      (Cached)
      "clamped negative TTL")
    (check-negative (cache.lookup! (&mut state) (& q) 3603004) (NameError))
    (check-miss
      (cache.lookup! (&mut state) (& q) 3603005)
      "negative clamp at 3600 seconds")
    (check-insert
      (cache.insert-positive!
        (&mut state)
        (& q)
        3603005
        (& targets)
        (& addresses)
        max-time)
      (Cached)
      "clamp before seconds-to-milliseconds conversion")
    (let
      [answer : cache.PositiveAnswer
        (positive (cache.lookup! (&mut state) (& q) 90003004))]
      (test.assert-i64-eq
        answer.addresses.len
        1
        "positive survives until clamp"))
    (check-miss
      (cache.lookup! (&mut state) (& q) 90003005)
      "positive clamp at 86400 seconds")
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& q)
        (- max-time 2)
        (& q.name)
        (NameError)
        (soa 1))
      (Cached)
      "absolute expiry saturates")
    (check-negative
      (cache.lookup! (&mut state) (& q) (- max-time 1))
      (NameError))
    (check-miss
      (cache.lookup! (&mut state) (& q) max-time)
      "saturated expiry equality")
    (check-insert
      (cache.insert-positive!
        (&mut state)
        (& q)
        max-time
        (& targets)
        (& addresses)
        1)
      (Uncached)
      "no representable expiry after max timestamp")
    (cache.clear! (&mut state))
    (cache.clear! (&mut state))
    (match (cache.lookup! (&mut state) (& q) (- max-time 1))
      [(LookupTimeError) unit]
      [_ (io.panic "clear discarded monotonic high-water mark")])))

(define (key-trace [state : (&mut cache.Cache)]) : unit
  (let
    [base : wire.DnsName (name "aaa.test")]
    [first : wire.DnsQuestion (indexed base 0 1)]
    [second : wire.DnsQuestion (indexed base 1 1)]
    [short : wire.DnsQuestion (indexed base 255 1)]
    [extra : wire.DnsQuestion (indexed base 256 1)]
    [index : i64 0]
    (while (< index 256)
      (let
        [q : wire.DnsQuestion (indexed base index 1)]
        (check-insert
          (cache.insert-negative!
            state
            (& q)
            0
            (& q.name)
            (NoAddressData)
            (soa
              (if (= index 255)
                1
                10)))
          (Cached)
          "fill every key slot"))
      (+= index 1))
    (test.assert-i64-eq (cache.key-count state) 256 "256 keys fit")
    (check-insert
      (cache.insert-negative!
        state
        (& extra)
        1000
        (& extra.name)
        (NoAddressData)
        (soa 10))
      (Cached)
      "expired newest entry is purged before making room")
    (check-miss (cache.lookup! state (& short) 1000) "expired key removed")
    (check-negative (cache.lookup! state (& first) 1000) (NoAddressData))
    (check-insert
      (cache.insert-negative!
        state
        (& short)
        1000
        (& short.name)
        (NoAddressData)
        (soa 10))
      (Cached)
      "257th live key evicts LRU with equal timestamps")
    (check-miss
      (cache.lookup! state (& second) 1000)
      "least recent equal-time key evicted")
    (check-negative (cache.lookup! state (& first) 1000) (NoAddressData))
    (set! index 257)
    (while (< index 1024)
      (let
        [q : wire.DnsQuestion (indexed base index 1)]
        (check-insert
          (cache.insert-negative!
            state
            (& q)
            1000
            (& q.name)
            (NoAddressData)
            (soa 10))
          (Cached)
          "churn unique keys")
        (check-insert
          (cache.insert-negative!
            state
            (& q)
            1000
            (& q.name)
            (NoAddressData)
            (soa 10))
          (Cached)
          "churn replacements")
        (check-negative (cache.lookup! state (& q) 1000) (NoAddressData)))
      (+= index 1))
    (test.assert-i64-eq
      (cache.key-count state)
      256
      "fixed key count after churn")
    (test.assert-i64-eq
      (cache.payload-bytes state)
      (* 256 base.len)
      "no holes after churn")))

(define (check-key-budget) : unit
  (let
    [before : i64 (profile.alloc-total)]
    (check-key-budget-operations)
    (test.assert-i64-eq
      (profile.alloc-total)
      before
      "key replacements, eviction, and clear use no arena allocation")))

(define (check-key-budget-operations) : unit
  (let
    [first : cache.Cache (cache.empty)]
    [second : cache.Cache (cache.empty)]
    [base : wire.DnsName (name "aaa.test")]
    [index : i64 0]
    (key-trace (&mut first))
    (key-trace (&mut second))
    (while (< index 1024)
      (let
        [q : wire.DnsQuestion (indexed base index 1)]
        (if (< index 768)
          (begin
            (check-miss
              (cache.lookup! (&mut first) (& q) 1000)
              "first replay eviction")
            (check-miss
              (cache.lookup! (&mut second) (& q) 1000)
              "second replay eviction"))
          (begin
            (check-negative
              (cache.lookup! (&mut first) (& q) 1000)
              (NoAddressData))
            (check-negative
              (cache.lookup! (&mut second) (& q) 1000)
              (NoAddressData)))))
      (+= index 1))
    (cache.clear! (&mut first))
    (cache.clear! (&mut first))
    (test.assert-i64-eq (cache.key-count (& first)) 0 "clear key count")
    (test.assert-i64-eq (cache.payload-bytes (& first)) 0 "clear payload usage")
    (test.assert-i64-eq
      (cache.payload-capacity (& first))
      255960
      "clear retains one reusable slab")
    (let
      [q : wire.DnsQuestion (indexed base 1023 1)]
      (check-miss
        (cache.lookup! (&mut first) (& q) 1000)
        "cleared resolver misses")
      (check-negative (cache.lookup! (&mut second) (& q) 1000) (NoAddressData))
      (check-insert
        (cache.insert-negative!
          (&mut first)
          (& q)
          1000
          (& q.name)
          (NoAddressData)
          (soa 1))
        (Cached)
        "clear permits immediate reuse"))))

(define (check-byte-budget) : unit
  (let
    [before : i64 (profile.alloc-total)]
    (check-byte-budget-operations)
    (test.assert-i64-eq
      (profile.alloc-total)
      before
      "full positive payload compaction uses no arena allocation")))

(define (check-byte-budget-operations) : unit
  (let
    [state : cache.Cache (cache.empty)]
    [base : wire.DnsName
      (name
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.ddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd")]
    [short : wire.DnsName
      (name
        "ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc.dddddddddddd")]
    [terminal : wire.DnsQuestion (indexed base 1024 28)]
    [targets : (Array wire.DnsName 1) (array terminal.name)]
    [short-targets : (Array wire.DnsName 1) (array short)]
    [addresses : (Array ip.IpAddr 65) (make-array ip.IpAddr 65)]
    [index : i64 0]
    [first : wire.DnsQuestion (indexed base 0 28)]
    [second : wire.DnsQuestion (indexed base 1 28)]
    [final : wire.DnsQuestion (indexed base 166 28)]
    [extra : wire.DnsQuestion (question "extra" 28)]
    (test.assert-i64-eq
      (cache.retained-bytes)
      (+
        (comptime (size-of (type cache.Cache)))
        (comptime (size-of (type (__tl_dyn-array cache.Cache)))))
      "cache array and resolver owner")
    (test.assert-i64-eq
      (cache.retained-bytes)
      262144
      "retained limit includes all metadata")
    (test.assert-i64-eq base.len 255 "maximum wire name")
    (test.assert-i64-eq short.len 78 "boundary filler's target")
    (while (< index 65)
      (set!
        (array-ref addresses index)
        (V6 (ip.ipv6 8193 3512 0 0 0 0 0 (cast index : u16))))
      (+= index 1))
    (set! index 0)
    (while (< index 166)
      (let
        [q : wire.DnsQuestion (indexed base index 28)]
        (check-insert
          (cache.insert-positive!
            (&mut state)
            (& q)
            0
            (& targets)
            (slice-view addresses 0 64)
            30)
          (Cached)
          "64 addresses and two maximum-length names fit"))
      (+= index 1))
    (check-insert
      (cache.insert-positive!
        (&mut state)
        (& final)
        0
        (& short-targets)
        (slice-view addresses 0 51)
        30)
      (Cached)
      "fill last available payload bytes")
    (test.assert-i64-eq
      (cache.payload-bytes (& state))
      (cache.payload-capacity (& state))
      "exact 256 KiB boundary")
    (test.assert-i64-eq
      (cache.key-count (& state))
      167
      "byte limit reached before key limit")
    (check-insert
      (cache.insert-positive!
        (&mut state)
        (& first)
        0
        (& targets)
        (& addresses)
        30)
      (Uncached)
      "65 distinct addresses never evict even a matching key")
    (let
      [answer : cache.PositiveAnswer
        (positive (cache.lookup! (&mut state) (& first) 0))]
      (test.assert-i64-eq answer.addresses.len 64 "64-address hit")
      (test.assert-true
        (ip.ip-eq?
          (policy.address-ref (& answer.addresses) 63)
          (& (array-ref addresses 63)))
        "last full-width IPv6 address survives"))
    (check-insert
      (cache.insert-negative!
        (&mut state)
        (& extra)
        0
        (& extra.name)
        (NoAddressData)
        (soa 30))
      (Cached)
      "byte pressure evicts LRU despite free key slots")
    (check-miss
      (cache.lookup! (&mut state) (& second) 0)
      "different insertion and LRU order")
    (let
      [answer : cache.PositiveAnswer
        (positive (cache.lookup! (&mut state) (& final) 0))]
      (test.assert-i64-eq
        answer.addresses.len
        51
        "compaction preserves later payload")
      (test.assert-true
        (wire.name-eq? (& (array-ref answer.targets 0)) (& short))
        "compaction preserves chain"))
    (check-negative (cache.lookup! (&mut state) (& extra) 0) (NoAddressData))
    (test.assert-i64-eq
      (cache.payload-bytes (& state))
      (- (+ 255960 extra.name.len) 1535)
      "exact post-eviction packed usage")
    (check-miss
      (cache.lookup! (&mut state) (& first) 30000)
      "purge every expired payload")
    (test.assert-i64-eq (cache.key-count (& state)) 0 "no expired keys")
    (test.assert-i64-eq
      (cache.payload-bytes (& state))
      0
      "no expired payload bytes")))

(define (mixed-expiry) : unit
  (let
    [state : cache.Cache (cache.empty)]
    [base : wire.DnsName (name "aaa.test")]
    [targets : (Array wire.DnsName 1) (array (name "target.test"))]
    [index : i64 0]
    [used : i64 0]
    (while (< index 256)
      (let
        [q : wire.DnsQuestion (indexed base index 1)]
        (if (= (% index 2) 0)
          (check-insert
            (cache.insert-negative!
              (&mut state)
              (& q)
              0
              (& q.name)
              (NameError)
              (soa 1))
            (Cached)
            "expires")
          (let
            [addresses : (Array ip.IpAddr 1)
              (array (V4 (ip.ipv4 192 0 2 (cast index : u8))))]
            (check-insert
              (cache.insert-positive!
                (&mut state)
                (& q)
                0
                (& targets)
                (& addresses)
                30)
              (Cached)
              "survives")
            (+= used (+ q.name.len (+ 5 (array-ref targets 0).len))))))
      (+= index 1))
    ;; Promote slot 1. Slot 3 must now be the oldest survivor.
    (let
      [q : wire.DnsQuestion (indexed base 1 1)]
      (positive (cache.lookup! (&mut state) (& q) 0)))
    (let
      [q : wire.DnsQuestion (indexed base 0 1)]
      [before : i64 (profile.alloc-total)]
      (check-miss
        (cache.lookup! (&mut state) (& q) 1000)
        "bulk purge at equality")
      (test.assert-i64-eq
        (profile.alloc-total)
        before
        "bulk expiry has no heap scratch"))
    (test.assert-i64-eq
      (cache.payload-bytes (& state))
      used
      "packed survivors with chains")
    (test.assert-i64-eq
      (cache.key-count (& state))
      128
      "alternating holes removed")
    (while (< index 385)
      (let
        [q : wire.DnsQuestion (indexed base index 1)]
        (check-insert
          (cache.insert-negative!
            (&mut state)
            (& q)
            1000
            (& q.name)
            (NoAddressData)
            (soa 30))
          (Cached)
          "fill and evict one"))
      (+= index 1))
    (set! index 0)
    (while (< index 256)
      (let
        [q : wire.DnsQuestion (indexed base index 1)]
        (if (or (= (% index 2) 0) (= index 3))
          (check-miss
            (cache.lookup! (&mut state) (& q) 1000)
            "expired or oldest live key")
          (let
            [answer : cache.PositiveAnswer
              (positive (cache.lookup! (&mut state) (& q) 1000))]
            (test.assert-true
              (wire.name-eq?
                (& (array-ref answer.targets 0))
                (& (array-ref targets 0)))
              "preserved target")
            (match (policy.address-ref (& answer.addresses) 0)
              [(V4 addr)
                (test.assert-i64-eq
                  (cast (array-ref addr.octets 3) : i64)
                  index
                  "preserved address")]
              [_ (io.panic "lost IPv4 address")]))))
      (+= index 1))))

(define (check-profile-enabled) : unit
  (let
    [before : i64 (profile.alloc-total)]
    [copy : String (string.copy "allocation counter control")]
    (test.assert-true
      (> (profile.alloc-total) before)
      "allocation profiling is active")
    (test.assert-string-eq
      (& copy)
      "allocation counter control"
      "control allocation")))

(define (main) : i64
  (cfg compile-profile (check-profile-enabled))
  (check-keys)
  (check-chain-limit)
  (check-time)
  (check-key-budget)
  (check-byte-budget)
  (mixed-expiry)
  42)