;# Linux x86-64 datagram syscall boundary. All kernel output lives in fresh
;# addressable scratch. Only a validated NetStep leaves an operation.
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.local_ipc_linux as linux)
(import stdlib.byte_buf)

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
      [(V4 a) (Address 2 hi lo a.address.octets (make-array u8 16) 0)]
      [(V6 a)
        (Address
          10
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
      [(and (= family 4) (= a.family 2) (= size 16))
        (net.socket-addr-v4 (ip.Ipv4Addr a.v4-or-flow) port)]
      [(and
          (= family 6)
          (= a.family 10)
          (= size 28)
          (ip.ipv4-eq? (& (ip.Ipv4Addr a.v4-or-flow)) (& (ip.ipv4 0 0 0 0))))
        (net.socket-addr-v6 (ip.Ipv6Addr a.v6) port (cast a.scope : i64))]
      [else (AddressError (net.error (AdapterCorrupt)))])))

;: Map a bounded Linux errno into the existing portable domain. EMSGSIZE uses InvalidRange.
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
        [(= code 90) (InvalidRange)]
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

;: A malformed native result has no trusted host code.
(define (corrupt) : net.NetStep
  (Failed (net.error (AdapterCorrupt))))

;: Classify a zero-success syscall, including retry signals consumed by the shared contract.
(define (result-step [result : i64]) : net.NetStep
  (cond
    [(= result 0) (Complete)]
    [(= result -4) (Interrupt)]
    [(or (= result -11) (= result -115) (= result -114)) (Blocked)]
    [else (Failed (errno-error (linux.host-errno result)))]))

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
  (Close)
  (Poll)
  (Socket)
  (Connect)
  (SendTo)
  (RecvMsg)
  (Bind)
  (GetSockName)
  (GetPeerName)
  (SetSockOpt)
  (GetSockOpt)
  (Fcntl))

;: Resolve a socket operation to its Linux x86-64 __NR value.
(define (syscall-number [op : SocketCall]) : i64
  (match op
    [(Close) 3]
    [(Poll) 7]
    [(Socket) 41]
    [(Connect) 42]
    [(SendTo) 44]
    [(RecvMsg) 47]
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
          (linux.host-raw (syscall-number op) a b c d e f))]
      [(Injected invoke) (invoke (syscall-number op) a b c d e f)])))

;: socket(AF_INET/AF_INET6, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0)
(unsafe
  (define (open-datagram [backend : Host] [family : i64]) : i64
    (unsafe
      (host
        backend
        (Socket)
        (if (= family 4)
          2
          10)
        526338
        0
        0
        0
        0))))

;: fcntl(F_DUPFD_CLOEXEC, 0) inherits the socket's permanent O_NONBLOCK.
(unsafe
  (define (dup-fd [backend : Host] [fd : i64]) : i64
    (unsafe
      (host backend (Fcntl) fd 1030 0 0 0 0))))

;: Close once. Linux can recycle the descriptor even on an interrupted close.
(unsafe
  (define (close-fd [backend : Host] [fd : i64]) : i64
    (unsafe
      (host backend (Close) fd 0 0 0 0 0))))

;: Query the local or peer address using a fresh socklen_t and checked scratch.
(unsafe
  (define (query [backend : Host] [fd : i64] [family : i64] [peer? : bool]) : net.NetStep
    (let
      [a (empty-native-address)]
      [size (linux.LinuxSockLen 28)]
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
  (define (address-call
    [backend : Host]
    [fd : i64]
    [address : net.SocketAddr]
    [bind? : bool]) : net.NetStep
    (let
      [a (native-address address)]
      (result-step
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
            0))))))

;: Pass a validated 32-bit integer option at its exact native width.
(unsafe
  (define (set-int
    [backend : Host]
    [fd : i64]
    [level : i64]
    [name : i64]
    [n : i64]) : net.NetStep
    (let
      [value (linux.LinuxSockLen (cast n : u32))]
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

;: Map broadcast, unicast hop limit and consuming SO_ERROR to Linux integer options.
(unsafe
  (define (option
    [backend : Host]
    [fd : i64]
    [family : i64]
    [req : net.NetRequest]
    [set? : bool]) : net.NetStep
    (match (net.option-valid (Datagram) family req.option req.value set?)
      [(Err failure) (Failed failure)]
      [(Ok)
        (let
          ;; IPPROTO_IP / IPPROTO_IPV6 for hops, SOL_SOCKET otherwise.
          [level : i64
            (match req.option
              [(UnicastHopLimit)
                (if (= family 4)
                  0
                  41)]
              [_ 1])]
          ;; SO_BROADCAST, IP_TTL/IPV6_UNICAST_HOPS, and SO_ERROR.
          [name : i64
            (match req.option
              [(Broadcast) 6]
              [(UnicastHopLimit)
                (if (= family 4)
                  2
                  16)]
              [_ 4])]
          (if set?
            (unsafe
              (set-int backend fd level name req.value))
            (let
              [value (linux.LinuxSockLen 0)]
              [size (linux.LinuxSockLen 4)]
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
                        (net.option-valid (Datagram) family req.option n true))
                        (OptionValue n)
                        (corrupt))])]))))])))

;: A single finite poll. net.wait-ready recomputes the original absolute
;: deadline and cancellation slice after timeouts, EINTR and EAGAIN.
(unsafe
  (define (wait-one [backend : Host] [fd : i64] [ms : i64] [read? : bool]) : net.NetStep
    (if (or (< ms 1) (> ms 100))
      (Failed (net.error (InvalidRange)))
      (let
        [interest : i64
          (if read?
            1
            4)]
        [p (linux.LinuxPollFd (cast fd : i32) (cast interest : i16) 0)]
        [result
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
        [flags (cast p.revents : i64)]
        (cond
          [(< result 0) (result-step result)]
          [(and (= result 0) (= flags 0)) (Blocked)]
          [(or
              (!= result 1)
              (= flags 0)
              (!= (bit-and flags (bit-not (bit-or interest 56))) 0))
            (corrupt)]
          [(!= (bit-and flags 32) 0) (Failed (errno-error 9))]
          [else (Complete)])))))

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
                      2
                      0)
                    0
                    0
                    0))]
              ;; MSG_TRUNC is output-only. Passing it on input changes the count ABI.
              [truncated? (!= (bit-and msg.flags 32) 0)]
              (cond
                [(< count 0) (result-step count)]
                [(> count n) (corrupt)]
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
                [(< count 0) (result-step count)]
                [(> count n) (corrupt)]
                [else (Data count false)]))))))))