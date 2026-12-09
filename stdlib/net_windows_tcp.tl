;# Windows stream operations over the leased Winsock table.
(cfg windows (import stdlib.net))
(cfg windows (import stdlib.byte_buf as buf))
(cfg windows (import stdlib.net_windows_socket as core))
(cfg windows (import stdlib.net_windows_winsock as ws))
(cfg windows (import stdlib.arena))

;: The initial connect counts as one attempt. Only SO_ERROR can complete a pending connect.
(cfg
  windows
  (unsafe
    (define (connect
      [host : net.NetAdapter]
      [req : net.NetRequest]
      [calls : (&mut i64)]
      [table : ws.WinsockTable]
      [socket : u64]
      [name : core.Name]
      [family : i64]) : net.NetStatus
      (let
        [rc
          (unsafe
            (table.connect
              socket
              (ptr-cast (ptr-addr-of name) : (Ptr ws.WinsockSockAddr))
              (core.name-size family)))]
        (when (= rc 0) (return (net.Ok)))
        (unless (= rc -1) (return (net.Err (net.error (net.AdapterCorrupt)))))
        (let
          [code
            (unsafe
              (table.last-error))]
          (unless (= code 10035) (return (net.Err (core.wsa-error code))))))
      (let
        [ready? false]
        (while (not ready?)
          (try (core.setup-limit host req (deref calls)))
          (match (net.wait-slice host req.limits)
            [(SliceError e) (return (net.Err e))]
            [(SliceMs ms)
              (set! (deref calls) (+ 1 (deref calls)))
              (match (unsafe
                (core.wait-one table socket false true ms))
                [(Complete) (set! ready? true)]
                [(or (Interrupt) (Blocked)) unit]
                [(Failed e) (return (net.Err e))]
                [_ (return (net.Err (net.error (net.AdapterCorrupt))))])])))
      (try (core.setup-limit host req (deref calls)))
      (set! (deref calls) (+ 1 (deref calls)))
      (let
        [query : net.NetRequest req]
        (set! query.option (net.TakeError))
        (set! query.operation (net.GetOption))
        (match (unsafe
          (core.option table socket family query))
          [(PendingError e) (net.Err e)]
          [(Complete) (net.Ok)]
          [(Failed e) (net.Err e)]
          [_ (net.Err (net.error (net.AdapterCorrupt)))])))))

;: The listener's lease protects rollback until the new owner has its own lease.
;: A kernel-accepted peer is always set up and handed over: setup runs under
;: default limits, so the caller's deadline/cancel/work cannot drop it; the
;: caller's work budget only caps the charged count.
(cfg
  windows
  (unsafe
    (define (accept-one
      [host : net.NetAdapter]
      [kernel : core.HandleInformation]
      [table : ws.WinsockTable]
      [listener : u64]
      [family : i64]
      [req : net.NetRequest]
      [calls : (&mut i64)]) : net.NetStep
      (let
        [name (core.blank-name)]
        [size : i32 28]
        [socket
          (unsafe
            (table.accept
              listener
              (ptr-cast (ptr-addr-of name) : (MutPtr ws.WinsockSockAddr))
              (ptr-addr-of size)))]
        (when
          (= socket ws.winsock-invalid-socket)
          (return
            (net.Failed
              (core.wsa-error
                (unsafe
                  (table.last-error))))))
        (match (core.decode name size family)
          [(AddressError e)
            (let
              [_close-after-failure
                (unsafe
                  (core.close-socket table socket))]
              (net.Failed e))]
          [(Address peer)
            (let
              [setup : net.NetRequest req]
              (set! setup.limits (net.default-limits))
              (let
                [prepared
                  (unsafe
                    (core.prepare-socket-with
                      host
                      kernel
                      table
                      socket
                      setup
                      calls))]
                (match prepared
                  [(Err e)
                    (let
                      [_close-after-failure
                        (unsafe
                          (core.close-socket table socket))]
                      (return (net.Failed e)))]
                  [_ unit])))
            (set! (deref calls) (+ 1 (deref calls)))
            (when
              (> (deref calls) req.limits.work)
              (set! (deref calls) req.limits.work))
            (let
              [home (arena.tl_arena_make_small)]
              (match (unsafe
                (core.acquire-in home))
                [(WinsockAcquireErr e)
                  (let
                    [_close-after-failure
                      (unsafe
                        (core.close-socket table socket))]
                    (unsafe
                      (core.retire home))
                    (core.create-error e))]
                [(WinsockAcquired lease)
                  (match (unsafe
                    (core.publish-new
                      socket
                      family
                      (net.Stream)
                      lease
                      home
                      table))
                    [(Created token) (net.Accepted token peer)]
                    [(Failed e)
                      (unsafe
                        (core.retire home))
                      (net.Failed e)]
                    [_
                      (unsafe
                        (core.retire home))
                      (core.corrupt)])]))])))))

;: Return the signed Winsock length for one attempt on a validated nonnegative range.
(define (transfer-length [available : i64]) : i32
  (cast
    (if (> available 2147483647)
      2147483647
      available)
    : i32))

;: recv and send return signed int counts even on x64.
(cfg
  windows
  (unsafe
    (define (transfer
      [table : ws.WinsockTable]
      [socket : u64]
      [op : net.NetOperation]
      [buffer : (&mut buf.ByteBuf)]) : net.NetStep
      (when
        (or (< buffer.len 0) (> buffer.len (array-length buffer.slots)))
        (return (net.Failed (net.error (net.InvalidRange)))))
      (when (= buffer.len 0) (return (net.Data 0 false)))
      (let
        [n : i32 (transfer-length buffer.len)]
        [p
          (unsafe
            (__tl_array-data buffer.slots))]
        [rc
          (unsafe
            (match op
              [(Write) (table.send socket (ptr-cast p : (Ptr u8)) n 0)]
              [(Peek) (table.receive socket p n 2)]
              [_ (table.receive socket p n 0)]))]
        (cond
          [(= rc -1)
            (net.Failed
              (core.wsa-error
                (unsafe
                  (table.last-error))))]
          [(or (< rc 0) (> rc n)) (core.corrupt)]
          [else (net.Data (cast rc : i64) false)])))))

(cfg
  windows
  (unsafe
    (define (shutdown
      [table : ws.WinsockTable]
      [socket : u64]
      [refs : (MutPtr i64)]
      [how : net.Shutdown]
      [calls : (&mut i64)]) : net.NetStep
      (let
        [read-flag
          (unsafe
            (ptr-offset refs 1))]
        [write-flag
          (unsafe
            (ptr-offset refs 2))]
        [read?
          (and
            (match how
              [(ShutdownWrite) false]
              [_ true])
            (=
              (unsafe
                (atomic-load read-flag))
              0))]
        [write?
          (and
            (match how
              [(ShutdownRead) false]
              [_ true])
            (=
              (unsafe
                (atomic-load write-flag))
              0))]
        (unless
          (or read? write?)
          (set! (deref calls) 0)
          (return (net.Complete)))
        (let
          [direction : i32
            (if read?
              (if write?
                2
                0)
              1)]
          [step
            (unsafe
              (core.terminal-status table (table.shutdown socket direction)))]
          (match step
            [(Complete)
              (when
                read?
                (unsafe
                  (atomic-store! read-flag 1)))
              (when
                write?
                (unsafe
                  (atomic-store! write-flag 1)))
              (net.Complete)]
            [_ step]))))))