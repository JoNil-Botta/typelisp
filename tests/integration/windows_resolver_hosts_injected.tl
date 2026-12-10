(import stdlib.byte_buf)
(import stdlib.net.resolver_hosts_windows as hosts)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_config_windows as windows)
(import stdlib.test)
(import stdlib.string)

(define fault : i64
  0)
(define directories : i64
  0)
(define opens : i64
  0)
(define reads : i64
  0)
(define closes : i64
  0)
(define providers : i64
  0)
(define handle : i64
  0x1234567887654321)
(define saved-error : u32
  (cast 5 : u32))

(define (directory [buf : (&mut (__tl_dyn-array u16))]) : u32
  (set! directories (+ directories 1))
  (let
    [n : i64 (array-length (deref buf))]
    (cond
      [(= fault 1) (cast 0 : u32)]
      [(= fault 2) (cast 32767 : u32)]
      [(and (= directories 1) (or (= fault 3) (= fault 4)))
        (cast
          (+
            n
            (if (= fault 3)
              0
              1))
          : u32)]
      [(= fault 5)
        (set! (array-ref (deref buf) 0) (cast 0 : u16))
        (set! (array-ref (deref buf) 2) (cast 0 : u16))
        (cast 2 : u32)]
      [(= fault 6) (cast 2 : u32)]
      [else
        (set! (array-ref (deref buf) 0) (cast 0xd840 : u16))
        (set! (array-ref (deref buf) 1) (cast 0xe9 : u16))
        (set! (array-ref (deref buf) 2) (cast 0 : u16))
        (cast 2 : u32)])))

(define (open
  [path : (& (__tl_dyn-array u16))]
  [access : u32]
  [share : u32]
  [security : i64]
  [disposition : u32]
  [flags : u32]
  [template : i64]) : i64
  (test.assert-true
    (and
      (= access 0x80000000)
      (= share 7)
      (= security 0)
      (= disposition 3)
      (= flags 0x08000000)
      (= template 0))
    "shared synchronous read-only open")
  (set! opens (+ opens 1))
  (let
    [suffix : String "\\drivers\\etc\\hosts"]
    [n : i64 (string.string-length (& suffix))]
    [i : i64 0]
    (test.assert-i64-eq
      (array-length (deref path))
      (+ n 3)
      "exact path and terminator")
    (test.assert-true
      (and
        (= (array-ref (deref path) 0) 0xd840)
        (= (array-ref (deref path) 1) 0xe9))
      "opaque WCHARs")
    (while (< i n)
      (test.assert-true
        (=
          (array-ref (deref path) (+ i 2))
          (cast (string.string-ref (& suffix) i) : u16))
        "suffix")
      (set! i (+ i 1)))
    (test.assert-true (= (array-ref (deref path) (+ n 2)) 0) "NUL"))
  (if (= fault 7)
    -1
    handle))

(define (kind [h : i64]) : u32
  (test.assert-i64-eq h handle "full handle")
  (cond
    [(= fault 8) (cast 0 : u32)]
    [(= fault 9) (cast 2 : u32)]
    [else (cast 1 : u32)]))

(define (size [h : i64] [hint : (&mut i64)]) : bool
  (test.assert-i64-eq h handle "query handle")
  (set!
    (deref hint)
    (cond
      [(= fault 10) -1]
      [(= fault 11) 1048577]
      [(or (= fault 12) (= fault 22)) 1048576]
      [(= fault 23) 23]
      [(= fault 24) 1]
      [else 0]))
  (!= fault 13))

(define (read [h : i64] [buf : (&mut bytes)]) : i64
  (set! reads (+ reads 1))
  (test.assert-i64-eq h handle "read handle")
  (let
    [n : i64 (byte_buf.bytes-mut-length buf)]
    (cond
      [(= fault 14) -1]
      [(= fault 15) (+ n 1)]
      [(and (= fault 16) (= reads 2)) -1]
      ;; One 8193-byte line: a shared-parser bound that still fails the
      ;; snapshot (a malformed line alone is skipped).
      [(= fault 17)
        (if (<= reads 8193)
          (begin
            (byte_buf.bytes-set! buf 0 (cast '!' : u8))
            1)
          0)]
      [(or (= fault 18) (= fault 19) (= fault 22))
        (if (= reads 129)
          (begin
            (test.assert-i64-eq n 1 "one-byte cap probe")
            (if (= fault 18)
              1
              0))
          (begin
            (test.assert-i64-eq n 8192 "bounded read")
            ;; Empty comment lines throughout the exact-cap parser input.
            (let
              [i : i64 0]
              (while (< i n)
                (byte_buf.bytes-set! buf i (cast 10 : u8))
                (set! i (+ i 1))))
            n))]
      [else
        (let
          [text : String
            (if (= fault 23)
              "127.0.0.1 alpha\n::1 bb\n"
              "127.0.0.1 A a\r\n# comment\r\n::1 b")]
          [len : i64 (string.string-length (& text))]
          (if (> reads len)
            0
            (begin
              (byte_buf.bytes-set!
                buf
                0
                (cast (string.string-ref (& text) (- reads 1)) : u8))
              1)))])))

(define (close [h : i64]) : bool
  (test.assert-i64-eq h handle "close handle")
  (set! closes (+ closes 1))
  (set! saved-error (cast 6 : u32))
  (and (!= fault 16) (!= fault 20)))

(define (last-error) : u32
  saved-error)

(define (read-hosts) : config.HostsSnapshotResult
  (let
    [ops : hosts.FileOps
      (hosts.FileOps directory open kind size read close last-error)]
    (hosts.load-with (& ops))))

(define (provide [data : config.HostsSnapshot]) : config.ResolverConfigResult
  (set! providers (+ providers 1))
  (test.assert-i64-eq
    (config.binding-count (& data))
    (if (or (= fault 19) (= fault 22))
      0
      2)
    "shared hosts parser")
  (if (= fault 21)
    (ResolverConfigErr
      (config.ConfigError (ConfigResolv) 0 0 (ConfigUnavailable) 232))
    (ResolverConfigOk (config.from-hosts data))))

(define (job [scenario : i64]) : i64
  (set! fault scenario)
  (set! directories 0)
  (set! opens 0)
  (set! closes 0)
  (set! reads 0)
  (set! providers 0)
  (set! saved-error (cast 5 : u32))
  (match (windows.load-with read-hosts provide)
    [(ResolverConfigOk _) 0]
    [(ResolverConfigErr e)
      (test.assert-true
        (match e.source
          [(ConfigWindowsHosts) (!= fault 21)]
          [(ConfigResolv) (= fault 21)]
          [_ false])
        "error component")
      (match e.kind
        [(ConfigFileTooLarge) 223]
        [(ConfigUnavailable) e.host-code]
        [_ 13])]))

(define (main) : i64
  (let
    [servers : (Array config.Nameserver 1) (make-array config.Nameserver 1)]
    [suffixes : (Array String 1) (make-array String 1)]
    (match (config.from-explicit
      (slice-view servers 0 0)
      (slice-view suffixes 0 0)
      (byte_buf.str-as-bytes "")
      1000)
      [(ResolverConfigOk _) unit]
      [_ (return 1)])
    (test.assert-i64-eq
      (+ providers (+ directories (+ opens (+ reads closes))))
      0
      "explicit bypass"))
  (let
    [expected : (Array i64 25)
      (array 0 5 206 0 0 13 13 5 5 50 13 223 0 5 5 13 5 13 223 0 6 232 0 0 0)]
    [i : i64 0]
    (while (< i 25)
      (test.assert-i64-eq (job i) (array-ref expected i) "hosts scenario")
      (test.assert-i64-eq
        directories
        (if (or (= i 3) (= i 4))
          2
          1)
        "path attempts")
      (test.assert-i64-eq
        closes
        (if (or (= i 1) (= i 2) (= i 5) (= i 6) (= i 7))
          0
          1)
        "close count")
      (test.assert-i64-eq
        providers
        (if (or (= i 21) (= (array-ref expected i) 0))
          1
          0)
        "complete hosts before IP Helper")
      (when
        (= i 11)
        (test.assert-i64-eq reads 0 "oversized size hint rejected before read"))
      (set! i (+ i 1))))
  (test.assert-i64-eq (job 0) 0 "second job")
  42)