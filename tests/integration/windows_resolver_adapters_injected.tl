(import stdlib.byte_buf)
(import stdlib.net.dns_name)
(import stdlib.net.ip)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_config_windows as windows)
(import stdlib.test)
(import stdlib.string)

(define fault : i64
  0)
(define calls : i64
  0)
(define reported : u32
  (cast 0 : u32))

(define (put!
  [words : (&mut (__tl_dyn-array u64))]
  [offset : i64]
  [value : u64]) : unit
  (set! (array-ref (deref words) (/ offset 8)) value))

(define (wide!
  [words : (&mut (__tl_dyn-array u64))]
  [offset : i64]
  [value : (& str)]) : unit
  (let
    [i : i64 0]
    (while (< i (string.string-length value))
      (let
        [pos : i64 (+ offset (* 2 i))]
        [slot : i64 (/ pos 8)]
        [ch : u64 (cast (string.string-ref value i) : u64)]
        (set!
          (array-ref (deref words) slot)
          (bit-or
            (array-ref (deref words) slot)
            (shl ch (cast (* 8 (% pos 8)) : u64)))))
      (set! i (+ i 1)))))

(define (image!
  [words : (&mut (__tl_dyn-array u64))]
  [base : u64]
  [capacity : u64]) : unit
  (put! words 0 448)
  (put! words 24 (+ base 448))
  (put! words 48 (+ base 512))
  (put! words 56 (+ base 736))
  (put! words 104 1)
  (put! words 440 (+ base 800))
  (put! words 448 64)
  (put! words 464 (+ base 640))
  (put! words 472 16)
  (put! words 488 4)
  (put! words 512 32)
  (put! words 520 (+ base 544))
  (put! words 528 (+ base 672))
  (put! words 536 28)
  (put! words 544 32)
  (put! words 552 (+ base 576))
  (put! words 560 (+ base 640))
  (put! words 568 16)
  (put! words 576 32)
  (put! words 592 (+ base 672))
  (put! words 600 28)
  ;; 192.0.2.9 and fe80::1%11. Returned port/flow bytes are ignored.
  (put! words 640 0x090200c0ffff0002)
  (put! words 672 0xffffffff12340017)
  (put! words 680 0x80fe)
  (put! words 688 0x0100000000000000)
  (put! words 696 11)
  (wide! words 736 "Corp")
  (put! words 800 (+ base 1320))
  (wide! words 808 "corp")
  (wide! words 1328 "vpn")
  ;; Down adapters must not dereference their nested links.
  (put! words 8 (+ base 1904))
  (put! words 1904 108)
  (put! words 1928 1)
  (cond
    [(= fault 1) (put! words 0 108)]
    [(= fault 2) (put! words 488 3)]
    [(= fault 3)
      (put! words 488 2)
      (put! words 48 1)]
    [(= fault 4) (put! words 0 107)]
    [(= fault 5) (put! words 0 (+ capacity 1))]
    [(= fault 6) (put! words 8 base)]
    [(= fault 7) (put! words 24 (- base 8))]
    [(= fault 8) (put! words 24 (+ base 449))]
    [(= fault 9) (put! words 448 43)]
    [(= fault 10) (put! words 456 (+ base 448))]
    [(= fault 11) (put! words 464 0)]
    [(= fault 12) (put! words 472 0xffffffff)]
    [(= fault 13) (put! words 520 (+ base 512))]
    [(= fault 14) (put! words 512 31)]
    [(= fault 15) (put! words 528 (+ base 674))]
    [(= fault 16) (put! words 536 27)]
    [(= fault 17) (put! words 672 99)]
    [(= fault 18) (put! words 56 (+ base 735))]
    [(= fault 19) (put! words 736 0xd800)]
    [(= fault 20) (put! words 440 (+ base (- capacity 8)))]
    [(= fault 21) (put! words 800 (+ base 800))]
    [(= fault 22) (put! words 48 (+ base 448))]
    [(= fault 23)
      (put! words 48 (+ base 456))
      (put! words 456 32)]
    [(= fault 24)
      (let
        [i : i64 808]
        (while (< i 1320)
          (put! words i 0x0061006100610061)
          (set! i (+ i 8))))]
    [(= fault 25) (put! words 528 (+ base (- capacity 24)))]
    [(= fault 26) (put! words 520 0xffffffffffffffff)]
    [(= fault 27) (put! words 48 0)]
    [(= fault 28) (put! words 448 (+ capacity 1))]
    [(= fault 29) (put! words 544 (+ capacity 1))]
    [(= fault 30) (put! words 440 (+ base 520))]
    [(= fault 31) (put! words 464 (+ base (- capacity 8)))]
    [(= fault 32) (put! words 472 28)]
    [(= fault 33) (put! words 736 0x0080)]
    [(= fault 34) (put! words 736 0x0001)]
    [(= fault 35)
      (put! words 552 (+ base 2048))
      (let
        [i : i64 0]
        (while (< i 8)
          (let
            [pos : i64 (+ 2048 (* i 64))]
            [addr : i64 (+ pos 32)]
            (put! words pos 32)
            (put!
              words
              (+ pos 8)
              (if (= i 7)
                (cast 0 : u64)
                (+ base (cast (+ pos 64) : u64))))
            (put! words (+ pos 16) (+ base (cast addr : u64)))
            (put! words (+ pos 24) 16)
            (put! words addr (+ 2 (shl (cast i : u64) (cast 32 : u64)))))
          (set! i (+ i 1))))]
    [(= fault 36)
      (put! words 1320 (+ base 2048))
      (let
        [i : i64 0]
        (while (< i 6)
          (let
            [pos : i64 (+ 2048 (* i 520))]
            (put!
              words
              pos
              (if (= i 5)
                (cast 0 : u64)
                (+ base (cast (+ pos 520) : u64))))
            (put! words (+ pos 8) (cast (+ 97 i) : u64)))
          (set! i (+ i 1))))]
    [(= fault 50)
      ;; 256 more down adapters after the eligible head.
      (put! words 8 (+ base 2048))
      (let
        [i : i64 0]
        (while (< i 256)
          (let
            [at : i64 (+ 2048 (* i 112))]
            (put! words at 108)
            (when
              (< i 255)
              (put! words (+ at 8) (+ base (cast (+ at 112) : u64)))))
          (set! i (+ i 1))))]
    [(= fault 51)
      ;; Every node aliases a validated read-only sockaddr but owns a distinct node interval.
      (put! words 48 (+ base 2048))
      (let
        [i : i64 0]
        (while (< i 4096)
          (let
            [at : i64 (+ 2048 (* i 32))]
            (put! words at 32)
            (put! words (+ at 16) (+ base 640))
            (put! words (+ at 24) 16)
            (when
              (< i 4095)
              (put! words (+ at 8) (+ base (cast (+ at 32) : u64)))))
          (set! i (+ i 1))))]
    [(or (= fault 52) (= fault 53))
      (put! words 440 (+ base 2048))
      (let
        [count : i64
          (if (= fault 52)
            260
            1)]
        [i : i64 0]
        (while (< i count)
          (let
            [at : i64 (+ 2048 (* i 520))]
            [name : String
              "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
            (wide! words (+ at 8) (& name))
            (when
              (< (+ i 1) count)
              (put! words at (+ base (cast (+ at 520) : u64)))))
          (set! i (+ i 1))))]
    [(= fault 54)
      ;; The same IPv6 address on another interface is a distinct server.
      (put! words 592 (+ base 2048))
      (put! words 2048 23)
      (put! words 2056 0x80fe)
      (put! words 2064 0x0100000000000000)
      (put! words 2072 12)]
    [(= fault 55)
      ;; Head is eligible but has no DNS servers. The next eligible adapter supplies them.
      (put! words 48 0)
      (put! words 1928 (+ base 2048))
      (put! words 1952 (+ base 512))
      (put! words 2008 1)
      (put! words 2048 64)
      (put! words 2064 (+ base 640))
      (put! words 2072 16)
      (put! words 2088 4)]
    [(= fault 57)
      (put! words 520 0)
      (put! words 528 (+ base 640))
      (put! words 536 16)
      (put! words 640 2)]
    [(= fault 56)
      ;; A pointee in the final rounded word is outside the logical image.
      (put! words 56 (+ base capacity))]
    [else unit]))

(define (query [words : (&mut (__tl_dyn-array u64))] [size : (&mut u32)]) : u32
  (let
    [capacity : u32 (deref size)]
    (set! calls (+ calls 1))
    (test.assert-i64-eq
      (array-length (deref words))
      (/ (+ (cast capacity : i64) 7) 8)
      "aligned rounded capacity")
    (when
      (= calls 1)
      (test.assert-i64-eq (cast capacity : i64) 15000 "initial capacity"))
    (when
      (and (>= fault 50) (<= fault 52) (= calls 1))
      (set! (deref size) (cast 1048576 : u32))
      (return (cast 111 : u32)))
    (when
      (and (= fault 56) (= calls 1))
      (set! (deref size) (cast 15002 : u32))
      (return (cast 111 : u32)))
    (test.assert-true
      (= (array-ref (deref words) 0) 0)
      "fresh zeroed candidate")
    (when (= fault 41) (return reported))
    (when
      (= fault 42)
      (set! (deref size) (cast 1048577 : u32))
      (return (cast 111 : u32)))
    (when
      (or (= fault 43) (and (= fault 40) (< calls 3)))
      (test.assert-i64-eq
        (cast capacity : i64)
        (+ 15000 (- calls 1))
        "strict growth")
      (put! words 0 0x12345678)
      (set! (deref size) (+ capacity 1))
      (return (cast 111 : u32)))
    (let
      [base : u64
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data (deref words)) : (Ptr u8))))]
      (image! words base (cast capacity : u64)))
    (set! (deref size) (cast 1 : u32))
    (cast 0 : u32)))

(define (snapshot) : config.ResolverConfigResult
  (match (config.parse-hosts (byte_buf.str-as-bytes "127.0.0.1 local\r\n"))
    [(HostsSnapshotErr e) (ResolverConfigErr e)]
    [(HostsSnapshotOk data) (windows.load-adapters data query)]))

(define (job [scenario : i64]) : i64
  (set! calls 0)
  (set! fault scenario)
  (match (with-scratch (snapshot))
    [(ResolverConfigErr e)
      (match e.kind
        [(ConfigTooManyServers) 8]
        [(ConfigTooManySuffixes) 6]
        [(ConfigMalformedAdapter) 13]
        [(ConfigInvalidName _) 13]
        [(ConfigAdapterLimit)
          (if (= e.host-code 0)
            4096
            e.host-code)]
        [(ConfigSuffixWireLimit) 256]
        [(ConfigAdapterNoData)
          (if (= e.host-code 0)
            1000
            e.host-code)]
        [(ConfigAdapterUnassociated) e.host-code]
        [(ConfigAdapterInvalidParameter) e.host-code]
        [(ConfigAdapterOutOfMemory) e.host-code]
        [(ConfigUnavailable) e.host-code]
        [_ -3])]
    [(ResolverConfigOk snapshot)
      (test.assert-i64-eq
        (config.server-count (& snapshot))
        (if (= fault 54)
          3
          2)
        "server dedup")
      (test.assert-i64-eq
        (config.suffix-count (& snapshot))
        (if (= scenario 1)
          1
          2)
        "suffix list gated by length")
      (let
        [v6 (config.server-ref (& snapshot) 0)]
        [v4 (config.server-ref (& snapshot) 1)]
        (test.assert-i64-eq (cast v6.scope-id : i64) 11 "v6 scope")
        (test.assert-i64-eq (cast v4.scope-id : i64) 0 "v4 scope")
        (test.assert-i64-eq (cast v6.port : i64) 53 "DNS port")
        (test.assert-true
          (string.eq (ip.ip-to-string (& v6.address)) "fe80::1")
          "IPv6 wire bytes")
        (test.assert-true
          (string.eq (ip.ip-to-string (& v4.address)) "192.0.2.9")
          "IPv4 wire bytes"))
      (test.assert-true
        (string.eq (dns_name.text (config.suffix-ref (& snapshot) 0)) "corp")
        "primary first")
      (test.assert-i64-eq
        (config.binding-count (config.hosts (& snapshot)))
        1
        "hosts composed")
      0]))

(define (main) : i64
  (set! fault 57)
  (set! calls 0)
  (match (snapshot)
    [(ResolverConfigErr error)
      (test.assert-true
        (and
          (match error.kind
            [(ConfigUnspecifiedServer) true]
            [_ false])
          (= error.offset 640))
        "unspecified DNS server retains its sockaddr offset")]
    [_ (test.assert-true false "unspecified DNS server accepted")])
  (let
    [i : i64 0]
    (while (<= i 36)
      (test.assert-i64-eq
        (job i)
        (cond
          [(< i 3) 0]
          [(or (= i 3) (= i 27)) 1000]
          [(= i 35) 8]
          [(= i 36) 6]
          [else 13])
        "adapter scenario")
      (set! i (+ i 1))))
  (test.assert-i64-eq (job 40) 0 "success on final attempt")
  (test.assert-i64-eq calls 3 "call cap")
  (let
    [statuses : (Array u32 6)
      (array
        (cast 8 : u32)
        (cast 87 : u32)
        (cast 111 : u32)
        (cast 232 : u32)
        (cast 1228 : u32)
        (cast 0xf0000012 : u32))]
    [i : i64 0]
    (while (< i 6)
      (set! reported (array-ref statuses i))
      (test.assert-i64-eq (job 41) (cast reported : i64) "raw status")
      (test.assert-i64-eq calls 1 "failed attempt discarded")
      (set! i (+ i 1))))
  (test.assert-i64-eq (job 42) 111 "oversized growth")
  (test.assert-i64-eq (job 43) 111 "retry exhaustion")
  (test.assert-i64-eq calls 3 "three failures")
  (test.assert-i64-eq (job 50) 4096 "adapter cap")
  (test.assert-i64-eq (job 51) 4096 "node cap")
  (test.assert-i64-eq
    (job 52)
    4096
    "UTF-16 traversal cap after output overflow")
  (test.assert-i64-eq (job 53) 256 "combined suffix wire cap")
  (test.assert-i64-eq (job 54) 0 "distinct IPv6 scopes")
  (test.assert-i64-eq (job 55) 0 "next eligible adapter")
  (test.assert-i64-eq (job 56) 13 "rounding padding excluded")
  (test.assert-i64-eq (job 0) 0 "second job")
  42)