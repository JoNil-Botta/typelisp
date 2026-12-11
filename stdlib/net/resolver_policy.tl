;# Pure resolver planning over a checked configuration snapshot.
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.net.dns_name as names)
(import stdlib.net.ip)
(import stdlib.net.resolver_config as config)
(import stdlib.string)

;: Address families to retain, in priority order.
(defenum FamilyPolicy
  (V6ThenV4)
  (V4ThenV6)
  (OnlyV6)
  (OnlyV4))

;: Owned, sorted, unique addresses. Only the first len slots are live.
(defstruct Addresses
  (slots (Array ip.IpAddr 64))
  (len i64))

;: An empty selection with the same fixed capacity as a populated result.
(define (empty-addresses) : Addresses
  (Addresses (make-array ip.IpAddr 64) 0))

;: Either the entire selection or an exceeded input/output address bound.
(defenum AddressSelection
  (Selected Addresses)
  (AddressLimit))

;: Where a candidate came from. SearchSuffix carries the zero-based snapshot index.
(defenum CandidateOrigin
  (ExactName)
  (SearchSuffix i64))

;: A lowercase rooted name and its origin.
(defstruct Candidate
  (name names.DnsName)
  (origin CandidateOrigin))

;: Candidate order and the address families to query.
(defstruct QueryPlan
  (candidates (Array Candidate 6))
  (len i64)
  (family FamilyPolicy))

;: Local answers and failures terminate planning. Only Queries needs DNS.
(defenum Plan
  (:must-use)
  (Local Addresses)
  (Queries QueryPlan)
  (NotFound)
  (NoData)
  (InvalidName names.DnsNameError)
  (PlanAddressLimit))

;: Borrow a live candidate by index.
(define (candidate-ref [queries : (& queries QueryPlan)] [index : i64]) : (&
    queries
    Candidate)
  (byte_buf.check-range queries.len index 1)
  (& (array-ref queries.candidates index)))

;: Borrow a live address by index.
(define (address-ref [addresses : (& addresses Addresses)] [index : i64]) : (&
    addresses
    ip.IpAddr)
  (byte_buf.check-range addresses.len index 1)
  (& (array-ref addresses.slots index)))

;: Whether a canonical address belongs to a requested family.
(define (includes? [family : FamilyPolicy] [address : (& address ip.IpAddr)]) : bool
  (match address
    [(V4 _) (!= family (OnlyV6))]
    [(V6 _) (!= family (OnlyV4))]))

;: Compare by family preference and then by unsigned network bytes.
(define (compare-addresses
  [family : FamilyPolicy]
  [left : (& left ip.IpAddr)]
  [right : (& right ip.IpAddr)]) : i64
  (if (= family (V6ThenV4))
    (config.address-compare left right)
    (ip.ip-compare left right)))

;: Filter, deduplicate and sort up to 4096 raw addresses, including cache and
;: DNS answers. The 64-address output cap applies after filtering/deduplication.
(define (select-addresses
  [family : FamilyPolicy]
  [input : (& input (Slice ip.IpAddr))]) : AddressSelection
  (when (> (length input) 4096) (return (AddressLimit)))
  (let
    [out : Addresses (empty-addresses)]
    (for [address input]
      (when
        (includes? family address)
        (let
          [index : i64 0]
          (while (and
            (< index out.len)
            (<
              (compare-addresses family (& (array-ref out.slots index)) address)
              0))
            (+= index 1))
          (when
            (or
              (= index out.len)
              (not (ip.ip-eq? (& (array-ref out.slots index)) address)))
            (when (= out.len (length out.slots)) (return (AddressLimit)))
            (let
              [cursor : i64 out.len]
              (while (> cursor index)
                (set!
                  (array-ref out.slots cursor)
                  (array-ref out.slots (- cursor 1)))
                (-= cursor 1)))
            (match address
              [(V4 value) (set! (array-ref out.slots index) (V4 value))]
              [(V6 value) (set! (array-ref out.slots index) (V6 value))])
            (+= out.len 1)))))
    (Selected out)))

;: An authoritative local source stays terminal even if no family matches.
(define (local-plan
  [family : FamilyPolicy]
  [input : (& input (Slice ip.IpAddr))]) : Plan
  (match (select-addresses family input)
    [(AddressLimit) (PlanAddressLimit)]
    [(Selected addresses)
      (if (= addresses.len 0)
        (NoData)
        (Local addresses))]))

;: Construct only rooted DNS candidates, retaining suffix order and provenance.
(define (plan-queries
  [snapshot : (& snapshot config.ResolverConfig)]
  [name : (& names.DnsName)]
  [family : FamilyPolicy]) : Plan
  (let
    [out : QueryPlan (QueryPlan (make-array Candidate 6) 0 family)]
    (when
      (or (names.rooted? name) (> (names.label-count name) 1))
      (let
        [rooted : names.DnsName (names.clone-dns-name name)]
        (set! rooted.rooted true)
        (set! (array-ref out.candidates 0) (Candidate rooted (ExactName))))
      (set! out.len 1)
      (return (Queries out)))
    (for [index (iterator.range 0 (config.suffix-count snapshot))]
      (let
        [suffix : (& snapshot names.DnsName) (config.suffix-ref snapshot index)]
        (when
          (not (or (names.localhost? suffix) (names.invalid? suffix)))
          (match (names.join-rooted name suffix)
            [(DnsNameErr _) unit]
            [(DnsNameOk expanded)
              (set!
                (array-ref out.candidates out.len)
                (Candidate expanded (SearchSuffix index)))
              (+= out.len 1)]))))
    (if (= out.len 0)
      (NotFound)
      (Queries out))))

;: Parse once before entering the resolver or opening a socket.
(defenum Host
  (:must-use)
  (Literal ip.IpAddr)
  (Name names.DnsName)
  (BadName names.DnsNameError))

;: Recognize a strict IP literal or parse the input as a DNS name.
(define (parse-host [input : (& str)]) : Host
  (when
    (<= (string.string-length input) (ip.ipv6-max-text-bytes))
    (match (ip.parse-ip input)
      [(IpOk address) (return (Literal address))]
      [(IpErr _) unit]))
  (match (names.parse input)
    [(DnsNameErr error) (BadName error)]
    [(DnsNameOk name) (Name name)]))

;: Apply the family policy to a parsed host and prepare DNS queries when local lookup has no answer.
(define (plan-parsed-host
  [snapshot : (& snapshot config.ResolverConfig)]
  [host : (& Host)]
  [family : FamilyPolicy]) : Plan
  (match host
    [(Literal address)
      (let
        [literal : (Array ip.IpAddr 1) (array address)]
        (local-plan family (& literal)))]
    [(BadName error) (InvalidName error)]
    [(Name name)
      (cond
        [(names.localhost? name)
          (let
            [addresses : config.HostAddresses (config.localhost-addresses)]
            (local-plan family (config.address-view (& addresses))))]
        [(names.invalid? name) (NotFound)]
        [else
          (let
            [addresses : config.HostAddresses
              (config.hosts-lookup (config.hosts snapshot) name)]
            (if (= (config.address-count (& addresses)) 0)
              (plan-queries snapshot name family)
              (local-plan family (config.address-view (& addresses)))))])]))

;: Apply policy to an owned parsed host.
(define (plan-host
  [snapshot : (& snapshot config.ResolverConfig)]
  [host : Host]
  [family : FamilyPolicy]) : Plan
  (plan-parsed-host snapshot (& host) family))

;: Parse the input host and build its lookup plan from the configuration snapshot.
(define (plan
  [snapshot : (& snapshot config.ResolverConfig)]
  [input : (& str)]
  [family : FamilyPolicy]) : Plan
  (plan-host snapshot (parse-host input) family))