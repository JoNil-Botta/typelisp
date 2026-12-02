(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.dns_name as names)
(import stdlib.net.ip)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)
(import stdlib.str_cat)
(import stdlib.test)

(define (snapshot [hosts : (& hosts str)] [resolv : (& resolv str)]) : config.ResolverConfig
  (match (config.parse-linux
    (byte_buf.str-as-bytes hosts)
    (byte_buf.str-as-bytes resolv))
    [(ResolverConfigOk value) value]
    [(ResolverConfigErr _) (io.panic "invalid snapshot fixture")]))

(defstruct NameFailure
  (input String)
  (kind names.DnsNameErrorKind)
  (offset i64))

(define (check-invalid-names [cfg : (& cfg config.ResolverConfig)]) : unit
  (let
    [cases : (Array NameFailure 14)
      (array
        (NameFailure "" (DnsNameEmpty) 0)
        (NameFailure "." (DnsNameEmptyLabel) 0)
        (NameFailure ".a" (DnsNameEmptyLabel) 0)
        (NameFailure "ab..cd" (DnsNameEmptyLabel) 3)
        (NameFailure "ab.." (DnsNameEmptyLabel) 3)
        (NameFailure "ok._tcp" (DnsNameInvalidByte) 3)
        (NameFailure "ok.-x" (DnsNameHyphenBoundary) 3)
        (NameFailure "ok.x-." (DnsNameHyphenBoundary) 4)
        (NameFailure "a.é" (DnsNameInvalidByte) 2)
        (NameFailure "ab\tcd" (DnsNameInvalidByte) 2)
        (NameFailure "2001:::1" (DnsNameInvalidByte) 4)
        (NameFailure "fe80::1%2" (DnsNameInvalidByte) 4)
        (NameFailure "1.2.+3.4" (DnsNameInvalidByte) 4)
        (NameFailure
          "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijkl"
          (DnsNameLabelTooLong)
          63))]
    (for [case (& cases)]
      (match (policy.plan cfg (& case.input) (V6ThenV4))
        [(InvalidName error)
          (test.assert-true (= error.kind case.kind) "name error kind")
          (test.assert-i64-eq error.offset case.offset "original error offset")]
        [_ (io.panic "expected invalid name")]))))

(defstruct ExactCase
  (input String)
  (canonical String))

(define (check-queries [cfg : (& cfg config.ResolverConfig)]) : unit
  (let
    [exact : (Array ExactCase 11)
      (array
        (ExactCase "WWW.Example.COM." "www.example.com")
        (ExactCase "WWW.Example.COM" "www.example.com")
        (ExactCase "TEST." "test")
        (ExactCase "Host.TeST" "host.test")
        (ExactCase "EXAMPLE." "example")
        (ExactCase "Example.NET" "example.net")
        (ExactCase "Example.ORG" "example.org")
        (ExactCase "NOTLOCALHOST." "notlocalhost")
        (ExactCase "A.NotInvalid." "a.notinvalid")
        (ExactCase "192.000.2.1" "192.000.2.1")
        (ExactCase "192.0.2.7." "192.0.2.7"))]
    (for [case (& exact)]
      (match (policy.plan cfg (& case.input) (OnlyV6))
        [(Queries queries)
          (let
            [candidate : (& queries policy.Candidate)
              (policy.candidate-ref (& queries) 0)]
            (test.assert-i64-eq queries.len 1 "one exact candidate")
            (test.assert-true (= queries.family (OnlyV6)) "DNS query family")
            (test.assert-true
              (= candidate.origin (ExactName))
              "exact provenance")
            (test.assert-true
              (names.rooted? (& candidate.name))
              "exact candidate rooted")
            (test.assert-string-eq
              (names.text (& candidate.name))
              (& case.canonical)
              "exact name"))]
        [_ (io.panic "expected exact query")]))
    (match (policy.plan cfg "PrInTeR" (V4ThenV6))
      [(Queries queries)
        (let
          [expected : (Array String 3)
            (array "printer.z.test" "printer.a.example" "printer.z.test")]
          (test.assert-i64-eq
            queries.len
            3
            "ordered suffixes, including duplicates")
          (for [index (iterator.range 0 queries.len)]
            (let
              [candidate : (& queries policy.Candidate)
                (policy.candidate-ref (& queries) index)]
              (match candidate.origin
                [(SearchSuffix original)
                  (test.assert-i64-eq original index "snapshot suffix index")]
                [_ (io.panic "expected suffix provenance")])
              (test.assert-true
                (names.rooted? (& candidate.name))
                "search candidate rooted")
              (test.assert-string-eq
                (names.text (& candidate.name))
                (& (array-ref expected index))
                "search name"))))]
      [_ (io.panic "expected search queries")])))

(define (check-search-boundaries) : unit
  (let
    [label : String
      "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk"]
    [tail-label : String
      "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghij"]
    [suffix : String (str_cat.str-cat label "." label "." tail-label)]
    [resolv : String (str_cat.str-cat "search " suffix " z.test")]
    [cfg : config.ResolverConfig (snapshot "" (& resolv))]
    (match (policy.plan (& cfg) (& label) (OnlyV4))
      [(Queries queries)
        (test.assert-i64-eq queries.len 1 "skip overflowing suffix")
        (match (policy.candidate-ref (& queries) 0).origin
          [(SearchSuffix index)
            (test.assert-i64-eq index 1 "preserve suffix index after overflow")]
          [_ (io.panic "expected surviving suffix")])]
      [_ (io.panic "expected surviving query")])
    (match (policy.plan (& cfg) (& tail-label) (OnlyV4))
      [(Queries queries)
        (let
          [candidate : (& queries policy.Candidate)
            (policy.candidate-ref (& queries) 0)]
          (test.assert-i64-eq queries.len 2 "inclusive wire limit")
          (test.assert-i64-eq
            (names.wire-length (& candidate.name))
            255
            "maximum wire length"))]
      [_ (io.panic "expected max-length query")])
    (let
      [overlong : String (str_cat.str-cat label "." suffix)]
      (match (policy.plan (& cfg) (& overlong) (OnlyV4))
        [(InvalidName error)
          (test.assert-true
            (= error.kind (DnsNameTooLong))
            "wire overflow error kind")
          (test.assert-i64-eq error.offset 253 "wire overflow offset")]
        [_ (io.panic "expected invalid input name")]))
    (let
      [only-long : String (str_cat.str-cat "search " suffix)]
      [no-fit : config.ResolverConfig (snapshot "" (& only-long))]
      [empty : config.ResolverConfig (snapshot "" "")]
      [reserved : config.ResolverConfig
        (snapshot "" "search invalid localhost")]
      (match (policy.plan (& no-fit) (& label) (OnlyV4))
        [(NotFound) unit]
        [_ (io.panic "overflow must never yield a bare candidate")])
      (match (policy.plan (& empty) "single" (OnlyV4))
        [(NotFound) unit]
        [_ (io.panic "empty search must never yield a bare candidate")])
      (match (policy.plan (& reserved) "single" (OnlyV4))
        [(NotFound) unit]
        [_ (io.panic "reserved suffixes must never yield DNS candidates")]))))

(define (check-selection
  [result : (& result policy.Addresses)]
  [expected : (& expected (Slice String))]) : unit
  (test.assert-i64-eq result.len (length expected) "selected address count")
  (for [index (iterator.range 0 result.len)]
    (test.assert-string-eq
      (& (ip.ip-to-string (policy.address-ref result index)))
      (& (array-ref expected index))
      "selected address order")))

(define (check-local
  [cfg : (& cfg config.ResolverConfig)]
  [input : (& input str)]
  [family : policy.FamilyPolicy]
  [expected : (& expected (Slice String))]) : unit
  (match (policy.plan cfg input family)
    [(Local addresses) (check-selection (& addresses) expected)]
    [(NoData)
      (test.assert-i64-eq (length expected) 0 "authoritative family miss")]
    [_ (io.panic "expected terminal local answer")]))

(defstruct FamilyCase
  (family policy.FamilyPolicy)
  (addresses (Array String 4))
  (address-count i64)
  (loopbacks (Array String 2))
  (loopback-count i64))

(define (check-addresses [cfg : (& cfg config.ResolverConfig)]) : unit
  (let
    [cases : (Array FamilyCase 4)
      (array
        (FamilyCase
          (V6ThenV4)
          (array "::ff" "::100" "192.0.2.2" "192.0.2.255")
          4
          (array "::1" "127.0.0.1")
          2)
        (FamilyCase
          (V4ThenV6)
          (array "192.0.2.2" "192.0.2.255" "::ff" "::100")
          4
          (array "127.0.0.1" "::1")
          2)
        (FamilyCase (OnlyV6) (array "::ff" "::100" "" "") 2 (array "::1" "") 1)
        (FamilyCase
          (OnlyV4)
          (array "192.0.2.2" "192.0.2.255" "" "")
          2
          (array "127.0.0.1" "")
          1))]
    [raw : (Array ip.IpAddr 6)
      (array
        (V4 (ip.ipv4 192 0 2 255))
        (V6 (ip.ipv6 0 0 0 0 0 0 0 0x100))
        (V4 (ip.ipv4 192 0 2 2))
        (V6 (ip.ipv6 0 0 0 0 0 0 0 0xff))
        (V6 (ip.ipv6 0 0 0 0 0 0 0 0x100))
        (V4 (ip.ipv4 192 0 2 255)))]
    [literal-v4 : (Array String 1) (array "192.0.2.1")]
    [literal-v6 : (Array String 1) (array "::ffff:c000:201")]
    [empty : (Array String 0) (make-array String 0)]
    (for [case (& cases)]
      (let
        [family : policy.FamilyPolicy
          (match (& case.family)
            [(V6ThenV4) (V6ThenV4)]
            [(V4ThenV6) (V4ThenV6)]
            [(OnlyV6) (OnlyV6)]
            [(OnlyV4) (OnlyV4)])]
        [expected : (& case (Slice String))
          (slice-view case.addresses 0 case.address-count)]
        [loopbacks : (& case (Slice String))
          (slice-view case.loopbacks 0 case.loopback-count)]
        (check-local cfg "MiXeD." family expected)
        (check-local cfg "LOCALHOST" family loopbacks)
        (check-local cfg "child.LoCaLhOsT." family loopbacks)
        (if (= family (OnlyV6))
          (check-local cfg "192.0.2.1" family (& empty))
          (check-local cfg "192.0.2.1" family (& literal-v4)))
        (if (= family (OnlyV4))
          (check-local cfg "::FFFF:192.0.2.1" family (& empty))
          (check-local cfg "::FFFF:192.0.2.1" family (& literal-v6)))
        (match (policy.select-addresses family (& raw))
          [(Selected addresses) (check-selection (& addresses) expected)]
          [_ (io.panic "expected normalized external addresses")])))
    (check-local cfg "v4-only" (OnlyV6) (& empty))
    (let
      [invalid : (Array String 2) (array "INVALID." "sub.InVaLiD")]
      (for [input (& invalid)]
        (match (policy.plan cfg input (V6ThenV4))
          [(NotFound) unit]
          [_ (io.panic "invalid must override hosts and DNS")])))))

(define (check-address-limits) : unit
  (let
    [raw : (Array ip.IpAddr 4097) (make-array ip.IpAddr 4097)]
    (for [i (iterator.range 0 65)]
      (set! (array-ref raw i) (V4 (ip.ipv4 192 0 2 (cast i : u8)))))
    (match (policy.select-addresses (OnlyV4) (slice-view raw 0 64))
      [(Selected addresses)
        (test.assert-i64-eq addresses.len 64 "inclusive unique address bound")]
      [_ (io.panic "expected 64 addresses")])
    (match (policy.select-addresses (V6ThenV4) (slice-view raw 0 65))
      [(AddressLimit) unit]
      [_ (io.panic "expected unique address cap")])
    (match (policy.select-addresses (OnlyV6) (slice-view raw 0 4096))
      [(Selected addresses)
        (test.assert-i64-eq addresses.len 0 "inclusive raw address bound")]
      [_ (io.panic "expected filtered empty result")])
    (match (policy.select-addresses (OnlyV6) (& raw))
      [(AddressLimit) unit]
      [_ (io.panic "expected raw address cap before filtering")])))

(define (main) : i64
  (let
    [cfg : config.ResolverConfig
      (snapshot
        "192.0.2.255 mixed\n::100 mixed\n192.0.2.2 mixed v4-only\n::ff mixed\n::0100 MiXeD.\n192.0.2.255 mixed\n203.0.113.1 localhost child.localhost invalid sub.invalid 192.0.2.1\n"
        "search Z.TEST. A.Example Z.TEST.\noptions ndots:15")]
    (check-invalid-names (& cfg))
    (check-queries (& cfg))
    (check-search-boundaries)
    (check-addresses (& cfg))
    (check-address-limits)
    42))