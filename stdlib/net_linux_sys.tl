;# Linux x86-64 socket syscall boundary. All kernel output lives in fresh
;# addressable scratch. Only a validated NetStep leaves an operation.
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.local_ipc_slots as slots)
(import stdlib.byte_buf)
(cfg (not windows) (import stdlib.crypto_random))

;: Linux `struct pollfd`: 8 bytes, 4-aligned.
(defstruct LinuxPollFd
  (:repr c)
  (fd i32)
  (events i16)
  (revents i16))

;: A `socklen_t` value-result argument.
(defstruct LinuxSockLen
  (:repr c)
  (value u32))

;: Linux x86-64 POLLIN value.
(define pollin : i64
  1)

;: Linux x86-64 POLLOUT value.
(define pollout : i64
  4)

;: Linux x86-64 POLLERR value.
(define pollerr : i64
  8)

;: Linux x86-64 POLLHUP value.
(define pollhup : i64
  16)

;: Linux x86-64 POLLNVAL value.
(define pollnval : i64
  32)

;: Linux x86-64 SOL-SOCKET value.
(define sol-socket : i64
  1)

;: Linux x86-64 MSG-NOSIGNAL value.
(define msg-nosignal : i64
  16384)

;: Linux x86-64 FD-MAX value.
(define fd-max : i64
  2147483647)

;: EBADF means the kernel no longer recognizes the descriptor.
(define ebadf : i64
  9)

;: Linux x86-64 EINTR value.
(define eintr : i64
  4)

;: Linux x86-64 EINPROGRESS value.
(define einprogress : i64
  115)

;: Linux x86-64 EALREADY value.
(define ealready : i64
  114)

;: The errno of a raw syscall result, or 0 when it is not in -4095..-1.
(define (host-errno [result : i64]) : i64
  (if (and (< result 0) (>= result -4095))
    (- 0 result)
    0))

;: The syscall itself.
(unsafe
  (define (host-raw
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [number : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [a : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [b : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [c : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [d : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [e : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [f : i64]) : i64
    (cfg
      windows
      -38
      (unsafe
        (syscall number a b c d e f)))))

;: Linux x86-64 getrandom with GRND_NONBLOCK. An unseeded kernel reports
;: EAGAIN. Only EINTR can retry through the bounded checked fill driver.
(cfg
  (not windows)
  (define (resolver-random-step [chunk : (&mut chunk bytes)]) : crypto_random.CryptoRandomHostStep
    (let
      [status : i64
        (unsafe
          (host-raw
            (syscall-number (GetRandom))
            (cast (ptr->int (byte_buf.bytes-mut-data chunk)) : i64)
            (byte_buf.bytes-mut-length chunk)
            1
            0
            0
            0))]
      (cond
        [(= status -4) (crypto_random.CryptoRandomHostInterrupted)]
        [(< status 0)
          (crypto_random.CryptoRandomHostFailure
            (crypto_random.CryptoRandomLinuxSystemError status))]
        [else (crypto_random.CryptoRandomHostFilled status)]))))

;: Linux sockaddr_un with a pathname including its trailing NUL.
(defstruct UnixAddress
  (:repr c)
  (family u16)
  (path (Array u8 108)))

;: sockaddr_in and sockaddr_in6 share family and big-endian port. Bytes 4..7
;: are the IPv4 address or zero IPv6 flowinfo. The kernel takes 16 or 28 bytes.
(defstruct Address
  (:repr c)
  (family u16)
  (port-high u8)
  (port-low u8)
  (v4-or-flow (Array u8 4))
  (v6 (Array u8 16))
  (scope u32))

;: Linux socket domains and base types, before creation flags are added.
(define af-unix : i64
  1)

;: Linux IPv4 socket family.
(define af-inet : u16
  2)

;: Linux IPv6 socket family.
(define af-inet6 : u16
  10)

;: Linux byte stream socket type.
(define sock-stream : i64
  1)

;: Linux datagram socket type.
(define sock-dgram : i64
  2)

;: Atomic descriptor duplication with FD_CLOEXEC.
(define f-dupfd-cloexec : i64
  1030)

;: IPv4 and SOL_SOCKET option selectors.
(define ipproto-ip : i64
  0)

;: IPv4 unicast time-to-live option.
(define ip-ttl : i64
  2)

;: IPv6 unicast hop limit option.
(define ipv6-unicast-hops : i64
  16)

;: SOL_SOCKET option for sending broadcast datagrams.
(define so-broadcast : i64
  6)

;: A valid Linux descriptor fits in pollfd.fd.
(define (valid-fd? [fd : i64]) : bool
  (and (>= fd 0) (<= fd fd-max)))

;: Linux UAPI SOCK_NONBLOCK | SOCK_CLOEXEC, used at descriptor creation.
(define socket-flags : i64
  (bit-or 2048 524288))

;: Linux option ABI used when setting up a v6-only endpoint.
(define ipproto-ipv6 : i64
  41)

;: IPV6_V6ONLY boolean option at IPPROTO_IPV6.
(define ipv6-v6only : i64
  26)

;: Linux option ABI for TCP_NODELAY.
(define ipproto-tcp : i64
  6)

;: TCP_NODELAY boolean at IPPROTO_TCP.
(define tcp-nodelay : i64
  1)

;: Consuming SOL_SOCKET error query.
(define so-error : i64
  4)

;: Peek at queued data without consuming it.
(define msg-peek : i64
  2)

;: Native x86-64 iovec describing one live range in the socket transfer buffer.
(defstruct IoVec
  (:repr c)
  (base i64)
  (size i64))

;: Linux user_msghdr, including explicit padding on both sides of the pointer fields.
(defstruct UserMsg
  (:repr c)
  (name i64)
  (name-len u32)
  (pad u32)
  (iov i64)
  (iov-len u64)
  (control i64)
  (control-len u64)
  (flags u32)
  (tail u32))

;: Zero the entire output capacity, including an invalid family until the host writes it.
(define (empty-native-address) : Address
  (Address 0 0 0 (make-array u8 4) (make-array u8 16) 0))

;: Encode a validated endpoint, with network-order port and address and native-order scope.
(define (native-address [value : net.SocketAddr]) : Address
  (let
    [port (net.socket-addr-port value)]
    [hi (cast (shr port 8) : u8)]
    [lo (cast port : u8)]
    (match value
      [(V4 a) (Address af-inet hi lo a.address.octets (make-array u8 16) 0)]
      [(V6 a)
        (Address
          af-inet6
          hi
          lo
          (make-array u8 4)
          a.address.octets
          (cast a.scope-id : u32))])))

;: Exact socklen_t input for a supported portable family.
(define (address-size [family : i64]) : i64
  (if (= family 4)
    16
    28))

;: Validate family, exact output length and IPv6 flowinfo before publishing an endpoint.
(define (decode [a : Address] [size : u32] [family : i64]) : net.SocketAddrResult
  (let
    [port (+ (* (cast a.port-high : i64) 256) (cast a.port-low : i64))]
    (cond
      [(and (= family 4) (= a.family af-inet) (= size 16))
        (net.socket-addr-v4 (ip.Ipv4Addr a.v4-or-flow) port)]
      [(and
          (= family 6)
          (= a.family af-inet6)
          (= size 28)
          (ip.ipv4-eq? (& (ip.Ipv4Addr a.v4-or-flow)) (& (ip.ipv4 0 0 0 0))))
        (net.socket-addr-v6 (ip.Ipv6Addr a.v6) port (cast a.scope : i64))]
      [else (AddressError (net.error (AdapterCorrupt)))])))

;: Map a bounded Linux errno into the existing portable domain.
(define (errno-error [code : i64]) : net.NetError
  (if (or (< code 1) (> code 4095))
    (net.error (AdapterCorrupt))
    (net.NetError
      (cond
        [(or (= code 1) (= code 13)) (PermissionDenied)]
        [(= code 4) (Interrupted)]
        [(or (= code 11) (= code 115) (= code 114)) (WouldBlock)]
        [(or (= code 12) (= code 23) (= code 24) (= code 105))
          (ResourceExhausted)]
        [(= code 9) (Closed)]
        [(= code 22) (InvalidOption)]
        [(= code 32) (BrokenPipe)]
        [(= code 38) (Unavailable)]
        [(or (= code 89) (= code 107)) (NotConnected)]
        [(= code 90) (MessageTooLarge)]
        [(= code 97) (UnsupportedAddressFamily)]
        [(= code 98) (AddressInUse)]
        [(= code 99) (AddressNotAvailable)]
        [(or (= code 101) (= code 113)) (NetworkUnreachable)]
        [(= code 104) (ConnectionReset)]
        [(= code 106) (AlreadyConnected)]
        [(= code 110) (TimedOut)]
        [(= code 111) (ConnectionRefused)]
        [else (HostFailure)])
      (LinuxErrno)
      code)))

;: Check the result of the initial connect before entering the wait state.
(define (connect-pending-result? [raw : i64]) : bool
  (let
    [code (host-errno raw)]
    (or (= code eintr) (pending-connect? code))))

;: Pending connect results are valid only in the nonblocking connect state machine.
(define (pending-connect? [code : i64]) : bool
  (or (= code einprogress) (= code ealready)))

;: A terminal native failure keeps only a bounded errno.
(define (failed-result [raw : i64]) : net.NetStep
  (Failed (errno-error (host-errno raw))))

;: A malformed native result has no trusted host code.
(define (corrupt) : net.NetStep
  (Failed (net.error (AdapterCorrupt))))

;: Classify a zero-success syscall, including retry signals consumed by the shared contract.
(define (result-step [result : i64]) : net.NetStep
  (cond
    [(= result 0) (Complete)]
    [(= result -4) (Interrupt)]
    [(or (= result -11) (= result -115) (= result -114)) (Blocked)]
    [else (failed-result result)]))

;: Atomic descriptor capabilities cannot fall back to a later flag update.
(define (descriptor-error [result : i64]) : net.NetStep
  (if (or (= result -22) (= result -38))
    (Failed (net.NetError (Unavailable) (LinuxErrno) (- 0 result)))
    (result-step result)))

;: Production enters the kernel directly. The injected branch belongs to an
;: unsafe adapter factory because it receives stack scratch addresses.
(defenum Syscalls
  (Kernel)
  (Injected (-> i64 i64 i64 i64 i64 i64 i64 i64)))

;: Socket syscall and monotonic clock capabilities belonging to one adapter.
(defstruct Host
  (calls Syscalls)
  (clock (-> i64 i64)))

;: The closed socket syscall set used by this leaf. Numeric selectors are
;: fixed by the Linux x86-64 ABI and cannot be changed by an importer.
(defenum SocketCall
  (GetRandom)
  (NewFstatAt)
  (Read)
  (Close)
  (Poll)
  (Socket)
  (Connect)
  (SendTo)
  (RecvFrom)
  (RecvMsg)
  (ShutDownSocket)
  (Listen)
  (Accept4)
  (Bind)
  (GetSockName)
  (GetPeerName)
  (SetSockOpt)
  (GetSockOpt)
  (Fcntl))

;: Resolve a socket operation to its Linux x86-64 __NR value.
(define (syscall-number [op : SocketCall]) : i64
  (match op
    [(NewFstatAt) 262]
    [(GetRandom) 318]
    [(Read) 0]
    [(Close) 3]
    [(Poll) 7]
    [(Socket) 41]
    [(Connect) 42]
    [(SendTo) 44]
    [(RecvFrom) 45]
    [(RecvMsg) 47]
    [(ShutDownSocket) 48]
    [(Listen) 50]
    [(Accept4) 288]
    [(Bind) 49]
    [(GetSockName) 51]
    [(GetPeerName) 52]
    [(SetSockOpt) 54]
    [(GetSockOpt) 55]
    [(Fcntl) 72]))

;: Only the Kernel branch can issue a real syscall. Injected hosts receive per-call scratch.
(unsafe
  (define (host
    [backend : Host]
    [op : SocketCall]
    [a : i64]
    [b : i64]
    [c : i64]
    [d : i64]
    [e : i64]
    [f : i64]) : i64
    (match backend.calls
      [(Kernel)
        (unsafe
          (host-raw (syscall-number op) a b c d e f))]
      [(Injected invoke) (invoke (syscall-number op) a b c d e f)])))

;: Atomically create a nonblocking, close-on-exec socket in the requested domain.
(unsafe
  (define (create-fd [backend : Host] [domain : i64] [kind : i64]) : i64
    (unsafe
      (host backend (Socket) domain (bit-or socket-flags kind) 0 0 0 0))))

;: Open an Internet stream or datagram.
(unsafe
  (define (open-socket [backend : Host] [family : i64] [kind : net.SocketKind]) : i64
    (unsafe
      (create-fd
        backend
        (if (= family 4)
          (cast af-inet : i64)
          (cast af-inet6 : i64))
        (if (= (net.kind-code kind) 3)
          sock-dgram
          sock-stream)))))

;: The portable backlog is fixed at 128; the host may cap it.
(unsafe
  (define (listen [backend : Host] [fd : i64]) : net.NetStep
    (result-step
      (unsafe
        (host backend (Listen) fd net.listener-backlog 0 0 0 0)))))

;: fcntl(F_DUPFD_CLOEXEC, 0) inherits the socket's permanent O_NONBLOCK.
(unsafe
  (define (dup-fd [backend : Host] [fd : i64]) : i64
    (unsafe
      (host backend (Fcntl) fd f-dupfd-cloexec 0 0 0 0))))

;: Close once. Linux can recycle the descriptor even on an interrupted close.
(unsafe
  (define (close-fd [backend : Host] [fd : i64]) : i64
    (unsafe
      (host backend (Close) fd 0 0 0 0 0))))

;: Both adapters publish the Linux descriptor as the first payload word.
(define word-fd : i64
  0)

;: Consume the exclusive close claim. Poison before the syscall and never
;: retry close, even if it reports EINTR. Lost numbers may have been reused.
(unsafe
  (define (close-slot!
    [backend : Host]
    [table : (& slots.SlotTable)]
    [slot : i64]) : i64
    (let
      [fd
        (unsafe
          (slots.slot-get table slot word-fd))]
      [lost?
        (=
          (unsafe
            (slots.slot-poison table slot))
          slots.poison-lost)]
      (unsafe
        (slots.slot-set! table slot word-fd -1))
      (let
        [raw
          (if lost?
            -9
            (unsafe
              (close-fd backend fd)))]
        (unsafe
          (slots.slot-free! table slot))
        raw))))

;: Query the local or peer address using a fresh socklen_t and checked scratch.
(unsafe
  (define (query [backend : Host] [fd : i64] [family : i64] [peer? : bool]) : net.NetStep
    (let
      [a (empty-native-address)]
      [size (LinuxSockLen 28)]
      [result
        (unsafe
          (host
            backend
            (if peer?
              (GetPeerName)
              (GetSockName))
            fd
            (cast (ptr->int (ptr-addr-of a)) : i64)
            (cast (ptr->int (ptr-addr-of size)) : i64)
            0
            0
            0))]
      (if (!= result 0)
        (result-step result)
        (match (decode a size.value family)
          [(Address endpoint) (Endpoint endpoint)]
          [(AddressError failure) (Failed failure)])))))

;: Bind or connect to a validated, same-family endpoint.
(unsafe
  (define (address-result
    [backend : Host]
    [fd : i64]
    [address : net.SocketAddr]
    [bind? : bool]) : i64
    (let
      [a (native-address address)]
      (unsafe
        (host
          backend
          (if bind?
            (Bind)
            (Connect))
          fd
          (cast (ptr->int (ptr-addr-of a)) : i64)
          (address-size (net.address-family address))
          0
          0
          0)))))

;: Pass a validated 32-bit integer option at its exact native width.
(unsafe
  (define (set-int
    [backend : Host]
    [fd : i64]
    [level : i64]
    [name : i64]
    [n : i64]) : net.NetStep
    (let
      [value (LinuxSockLen (cast n : u32))]
      (result-step
        (unsafe
          (host
            backend
            (SetSockOpt)
            fd
            level
            name
            (cast (ptr->int (ptr-addr-of value)) : i64)
            4
            0))))))

;: Map the portable options to integer options at their native protocol levels.
(unsafe
  (define (option
    [backend : Host]
    [fd : i64]
    [family : i64]
    [req : net.NetRequest]
    [set? : bool]) : net.NetStep
    (match (net.option-valid req.kind family req.option req.value set?)
      [(Err failure) (Failed failure)]
      [(Ok)
        (let
          ;; TCP_NODELAY and the hop options belong to their protocol level.
          [level : i64
            (match req.option
              [(NoDelay) ipproto-tcp]
              [(UnicastHopLimit)
                (if (= family 4)
                  ipproto-ip
                  ipproto-ipv6)]
              [_ sol-socket])]
          ;; SO_BROADCAST, IP_TTL/IPV6_UNICAST_HOPS, and SO_ERROR.
          [name : i64
            (match req.option
              [(NoDelay) tcp-nodelay]
              [(Broadcast) so-broadcast]
              [(UnicastHopLimit)
                (if (= family 4)
                  ip-ttl
                  ipv6-unicast-hops)]
              [(TakeError) so-error])]
          (if set?
            (unsafe
              (set-int backend fd level name req.value))
            (let
              [value (LinuxSockLen 0)]
              [size (LinuxSockLen 4)]
              [result
                (unsafe
                  (host
                    backend
                    (GetSockOpt)
                    fd
                    level
                    name
                    (cast (ptr->int (ptr-addr-of value)) : i64)
                    (cast (ptr->int (ptr-addr-of size)) : i64)
                    0))]
              [n (cast value.value : i64)]
              (cond
                [(!= result 0) (result-step result)]
                [(!= size.value 4) (corrupt)]
                [else
                  (match req.option
                    [(TakeError)
                      (cond
                        [(= n 0) (Complete)]
                        [(<= n 4095) (PendingError (errno-error n))]
                        [else (corrupt)])]
                    [_
                      (if (net.status-ok?
                        (net.option-valid req.kind family req.option n true))
                        (OptionValue n)
                        (corrupt))])]))))])))

;: Outcomes shared by IPC and Internet socket waits.
(defenum PollResult
  (Idle)
  (Wake)
  (Lost)
  (Malformed)
  (PollError i64))

;: Validate the complete successful poll record. On failure output scratch is unspecified.
(define (poll-result
  [raw : i64]
  [fd : i64]
  [events : i64]
  [seen-fd : i64]
  [seen-events : i64]
  [flags : i64]) : PollResult
  (let
    [known (bit-or events (bit-or pollerr (bit-or pollhup pollnval)))]
    (cond
      [(< raw 0)
        (if (= (host-errno raw) 0)
          (Malformed)
          (PollError (host-errno raw)))]
      [(or (!= fd seen-fd) (!= events seen-events)) (Malformed)]
      [(and (= raw 0) (= flags 0)) (Idle)]
      [(or (!= raw 1) (= flags 0) (!= (bit-and flags (bit-not known)) 0))
        (Malformed)]
      [(!= (bit-and flags pollnval) 0) (Lost)]
      [else (Wake)])))

;: Poll one descriptor, or use fd -1 for a finite zero-descriptor delay.
(unsafe
  (define (poll-slice [backend : Host] [fd : i64] [events : i64] [ms : i64]) : PollResult
    (when (or (< ms 1) (> ms 100)) (return (Malformed)))
    (when
      (and (= fd -1) (= events 0))
      (let
        [raw
          (unsafe
            (host backend (Poll) 0 0 ms 0 0 0))]
        (return (poll-result raw fd 0 fd 0 0))))
    (when
      (or (not (valid-fd? fd)) (and (!= events pollin) (!= events pollout)))
      (return (Malformed)))
    (let
      [p (LinuxPollFd (cast fd : i32) (cast events : i16) 0)]
      [raw
        (unsafe
          (host
            backend
            (Poll)
            (cast (ptr->int (ptr-addr-of p)) : i64)
            1
            ms
            0
            0
            0))]
      (poll-result
        raw
        fd
        events
        (cast p.fd : i64)
        (cast p.events : i64)
        (cast p.revents : i64)))))

;: Map the bounded wait to the network contract.
(unsafe
  (define (wait-one [backend : Host] [fd : i64] [ms : i64] [read? : bool]) : net.NetStep
    (if (or (< ms 1) (> ms 100))
      (Failed (net.error (InvalidRange)))
      (match (unsafe
        (poll-slice
          backend
          fd
          (if read?
            pollin
            pollout)
          ms))
        [(Wake) (Complete)]
        [(Idle) (Blocked)]
        [(Lost) (Failed (errno-error ebadf))]
        [(Malformed) (corrupt)]
        [(PollError code) (result-step (- 0 code))]))))

;: Make one sendto or recvmsg attempt. Only the MSG_TRUNC output bit indicates truncation.
(unsafe
  (define (transfer
    [backend : Host]
    [fd : i64]
    [family : i64]
    [req : net.NetRequest]
    [buf : (&mut buf byte_buf.ByteBuf)]) : net.NetStep
    (let
      [n buf.len]
      (if (or (< n 0) (> n 65507) (> n (array-length buf.slots)))
        (Failed (net.error (InvalidRange)))
        (let
          [data
            (unsafe
              (cast (ptr->int (__tl_array-data buf.slots)) : i64))]
          [a
            (if (net.reading? req.operation)
              (empty-native-address)
              (native-address req.address))]
          (if (net.reading? req.operation)
            (let
              [from?
                (match req.operation
                  [(ReceiveFrom) true]
                  [(PeekFrom) true]
                  [_ false])]
              [peek?
                (match req.operation
                  [(PeekDatagram) true]
                  [(PeekFrom) true]
                  [_ false])]
              [iov (IoVec data n)]
              [msg
                (UserMsg
                  (if from?
                    (unsafe
                      (cast (ptr->int (ptr-addr-of a)) : i64))
                    0)
                  (if from?
                    28
                    0)
                  0
                  (unsafe
                    (cast (ptr->int (ptr-addr-of iov)) : i64))
                  1
                  0
                  0
                  0
                  0)]
              [count
                (unsafe
                  (host
                    backend
                    (RecvMsg)
                    fd
                    (cast (ptr->int (ptr-addr-of msg)) : i64)
                    (if peek?
                      msg-peek
                      0)
                    0
                    0
                    0))]
              ;; MSG_TRUNC is output-only. Passing it on input changes the count ABI.
              [truncated? (!= (bit-and msg.flags 32) 0)]
              (cond
                [(< count 0) (failed-result count)]
                ;; The datagram operation may have committed, but no prefix is trusted.
                [(> count n) (MetadataFailure 0 false)]
                [(or
                    (!= (bit-and msg.flags (bit-not (cast 32 : u32))) 0)
                    (!= msg.control-len 0)
                    (and (not from?) (!= msg.name-len 0)))
                  (MetadataFailure count truncated?)]
                [from?
                  (match (decode a msg.name-len family)
                    [(Address source) (DatagramFrom count truncated? source)]
                    [_ (MetadataFailure count truncated?)])]
                [else (Data count truncated?)]))
            (let
              [to?
                (match req.operation
                  [(SendTo) true]
                  [_ false])]
              [count
                (unsafe
                  (host
                    backend
                    (SendTo)
                    fd
                    data
                    n
                    0
                    (if to?
                      (cast (ptr->int (ptr-addr-of a)) : i64)
                      0)
                    (if to?
                      (address-size family)
                      0)))]
              (cond
                [(< count 0) (failed-result count)]
                [(> count n) (corrupt)]
                [else (Data count false)]))))))))

;: Pending Linux network errors on accept4 consume a queue entry without a child fd.
(define (accept-error [raw : i64]) : net.NetStep
  (if (or
    (= raw -100)
    ;; ENETDOWN
    (= raw -71)
    ;; EPROTO
    (= raw -92)
    ;; ENOPROTOOPT
    (= raw -112)
    ;; EHOSTDOWN
    (= raw -64)
    ;; ENONET
    (= raw -113)
    ;; EHOSTUNREACH
    (= raw -95)
    ;; EOPNOTSUPP
    (= raw -101)
    ;; ENETUNREACH
    (= raw -11))
    (Failed (net.NetError (WouldBlock) (LinuxErrno) (- 0 raw)))
    (descriptor-error raw)))

;: The returned descriptor belongs to the caller only after address validation.
(unsafe
  (define (accept-child [backend : Host] [fd : i64] [family : i64]) : net.NetStep
    (let
      [a (empty-native-address)]
      [size (LinuxSockLen 28)]
      [child
        (unsafe
          (host
            backend
            (Accept4)
            fd
            (cast (ptr->int (ptr-addr-of a)) : i64)
            (cast (ptr->int (ptr-addr-of size)) : i64)
            socket-flags
            0
            0))]
      (cond
        [(< child 0) (accept-error child)]
        [(or (= child fd) (not (valid-fd? child))) (corrupt)]
        [else
          (match (decode a size.value family)
            [(Address peer) (Accepted child peer)]
            [(AddressError failure)
              (unsafe
                (close-fd backend child))
              (Failed failure)])]))))

;: Connected stream transfers take no destination or ancillary metadata.
(unsafe
  (define (stream-transfer
    [backend : Host]
    [fd : i64]
    [op : net.NetOperation]
    [buf : (&mut buf byte_buf.ByteBuf)]) : net.NetStep
    (let
      [data
        (unsafe
          (cast (ptr->int (__tl_array-data buf.slots)) : i64))]
      [call
        (if (net.reading? op)
          (RecvFrom)
          (SendTo))]
      [flags : i64
        (match op
          [(Write) msg-nosignal]
          [(Peek) msg-peek]
          [_ 0])]
      [n
        (unsafe
          (host backend call fd data buf.len flags 0 0))]
      (cond
        [(< n 0) (result-step n)]
        [(> n buf.len) (corrupt)]
        [else (Data n false)]))))

;: ENOTCONN after both TCP halves have closed is an already-effective shutdown.
(unsafe
  (define (shutdown [backend : Host] [fd : i64] [how : net.Shutdown]) : net.NetStep
    (let
      [direction : i64
        (match how
          [(ShutdownRead) 0]
          [(ShutdownWrite) 1]
          [(ShutdownBoth) 2])]
      [raw
        (unsafe
          (host backend (ShutDownSocket) fd direction 0 0 0 0))]
      (if (= raw -107)
        (Complete)
        (result-step raw)))))