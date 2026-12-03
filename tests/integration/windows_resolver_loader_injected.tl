(import stdlib.net.resolver_iphelper_windows as helper)
(import stdlib.string)
(cfg windows (import stdlib.ffi))
(import stdlib.test)
(import stdlib.thread)

(define fault : i64
  0)
(define loads : i64
  0)
(define identities : i64
  0)
(define addresses : i64
  0)
(define selections : i64
  0)
(define releases : i64
  0)
(define start : i64
  0)
(define error-code : u32
  (cast 127 : u32))

(define (load [name : (& (Array u16 13))] [file : u64] [flags : u32]) : u64
  (test.assert-true (and (= file 0) (= flags 0x800)) "only System32")
  (let
    [i : i64 0]
    [expected : String "Iphlpapi.dll"]
    (while (< i 12)
      (test.assert-true
        (=
          (array-ref (deref name) i)
          (cast (string.string-ref (& expected) i) : u16))
        "exact wide basename")
      (set! i (+ i 1)))
    (test.assert-true (= (array-ref (deref name) 12) 0) "NUL"))
  (set! loads (+ loads 1))
  (cond
    [(= fault 1) (cast 0 : u64)]
    [(> fault 1) (cast 17 : u64)]
    [else
      (cfg
        windows
        (unsafe
          (helper.load-w
            (ptr-cast (__tl_array-data (deref name)) : (Ptr u16))
            file
            flags))
        (cast 0 : u64))]))

(define (identity [module : u64]) : bool
  (when (> fault 0) (test.assert-true (= module 17) "candidate handle"))
  (set! identities (+ identities 1))
  (if (= fault 0)
    (cfg windows (helper.identity? module) false)
    (!= fault 2)))

(define (address [module : u64] [name : (& str)]) : u64
  (when (> fault 0) (test.assert-true (= module 17) "candidate handle"))
  (set! addresses (+ addresses 1))
  (test.assert-true
    (string.eq name "GetAdaptersAddresses")
    "only requested symbol")
  (cond
    [(= fault 3) (cast 0 : u64)]
    [(= fault 4) (cast 31337 : u64)]
    [else
      (cfg
        windows
        (unsafe
          (helper.lookup-address module (ffi.cstr name)))
        (cast 0 : u64))]))

(define (typed [module : u64] [name : (& str)]) : (CFunc
    unsafe-nullable
    (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32))
  (when (> fault 0) (test.assert-true (= module 17) "candidate handle"))
  (set! selections (+ selections 1))
  (test.assert-true (string.eq name "GetAdaptersAddresses") "same typed symbol")
  (if (= fault 4)
    (ptr-null
      : (CFunc
        unsafe-nullable
        (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32)))
    (cfg
      windows
      (unsafe
        (helper.lookup-entry module (ffi.cstr name)))
      (ptr-null
        : (CFunc
          unsafe-nullable
          (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32))))))

(define (release [module : u64]) : unit
  (test.assert-true (= module 17) "release only unpublished candidate")
  (set! releases (+ releases 1))
  (set! error-code (cast 6 : u32)))

(define (last-error) : u32
  error-code)

(define (ensure) : helper.LoadResult
  (let
    [ops : helper.Loader
      (helper.Loader load identity address typed release last-error)]
    (unsafe
      (helper.ensure-with (& ops)))))

(define (worker [_arg : i64]) : i64
  (unsafe
    (atomic-add! (ptr-addr-of start) 1))
  (while (<
    (unsafe
      (atomic-load (ptr-addr-of start)))
    2)
    unit)
  (match (ensure)
    [(Loaded _) 42]
    [_ 1]))

(define (main) : i64
  (let
    [i : i64 1]
    (while (<= i 4)
      (set! fault i)
      (set! error-code (cast 127 : u32))
      (match (ensure)
        [(Unavailable code)
          (test.assert-i64-eq
            (cast code : i64)
            (if (= i 2)
              13
              127)
            "primary error survives release")]
        [_ (return 1)])
      (test.assert-i64-eq releases (- i 1) "sole release")
      (set! i (+ i 1))))
  (test.assert-i64-eq identities 3 "absent module bypasses identity")
  (test.assert-i64-eq addresses 2 "identity required")
  (test.assert-i64-eq selections 1 "integer lookup before typed")
  (set! fault 0)
  (match (unsafe
    (thread.spawn worker 0))
    [(ThreadSpawnErr _) 1]
    [(ThreadSpawnOk task)
      (let
        [main-result : i64 (worker 0)]
        [joined : i64
          (thread.join-result-value-or
            (unsafe
              (thread.join task))
            1)]
        (test.assert-i64-eq main-result 42 "main contender")
        (test.assert-i64-eq joined 42 "thread contender")
        (match (ensure)
          [(Loaded _) unit]
          [_ (return 1)])
        (test.assert-i64-eq loads 5 "single winning candidate")
        (test.assert-i64-eq releases 3 "winning module retained")
        (test.assert-i64-eq selections 2 "stable warm table")
        42)]))