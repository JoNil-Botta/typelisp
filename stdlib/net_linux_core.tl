;# Shared Linux x86-64 direct-syscall socket, poll and descriptor slot-close core.
;# Zero dependency on `stdlib.net` or `stdlib.net.ip` so both `stdlib.net_linux_sys`
;# and `stdlib.local_ipc_linux` share one syscall/poll/slot boundary without pulling
;# network modules into local IPC.
(import stdlib.local_ipc_slots as slots)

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

;: Linux sockaddr_un with a pathname including its trailing NUL.
(defstruct UnixAddress
  (:repr c)
  (family u16)
  (path (Array u8 108)))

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

;: Linux socket domains and base types, before creation flags are added.
(define af-unix : i64
  1)

;: Linux byte stream socket type.
(define sock-stream : i64
  1)

;: Linux datagram socket type.
(define sock-dgram : i64
  2)

;: Atomic descriptor duplication with FD_CLOEXEC.
(define f-dupfd-cloexec : i64
  1030)

;: Linux UAPI SOCK_NONBLOCK | SOCK_CLOEXEC, used at descriptor creation.
(define socket-flags : i64
  (bit-or 2048 524288))

;: The errno of a raw syscall result, or 0 when it is not in -4095..-1.
(define (host-errno [result : i64]) : i64
  (if (and (< result 0) (>= result -4095))
    (- 0 result)
    0))

;: A valid Linux descriptor fits in pollfd.fd.
(define (valid-fd? [fd : i64]) : bool
  (and (>= fd 0) (<= fd fd-max)))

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

;: Outcomes shared by IPC and Internet socket waits.
(defenum PollResult
  (:must-use)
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