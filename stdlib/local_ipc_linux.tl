;# Linux x86-64 adapter for `stdlib.local_ipc`: the client end of one
;# filesystem Unix-domain stream socket, reached through raw syscalls without
;# libc.
;#
;# `adapter` returns the `LocalIpcAdapter` to hand to `local_ipc.connect`. It
;# enforces the caller's pathname policy; `local_ipc.connect` applies the peer
;# policy to the SO_PEERCRED facts this adapter reports.
;#
;# Every connect attempt is one whole construction transaction:
;# `newfstatat(AT_SYMLINK_NOFOLLOW)` must find a socket whose owner, group and
;# permission bits pass the pathname policy, then one
;# `socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC)` and one
;# `connect`. Only `connect == 0` is a connection. When the listener's backlog
;# is full a nonblocking AF_UNIX connect fails with EAGAIN and leaves the
;# socket unconnected, even though that socket then polls writable with
;# SO_ERROR 0, so readiness and SO_ERROR never complete a connect here. The
;# attempt closes its descriptor and reports `RetryConnect`; the contract
;# pauses with a zero-descriptor `poll` and a fresh transaction starts. EINTR
;# is handled the same way, since a descriptor whose connect failed is never
;# reused.
;#
;# Pathname facts and peer facts are untrusted policy inputs, not server
;# authentication. `newfstatat` examines only the final component (parent
;# components may be symlinks) and races any replacement of the path.
;# SO_PEERCRED reports the credentials the listener had when it called
;# `listen`; a listener can be inherited or passed on, and a PID can exit and be
;# reused. A server running as the same user passes a user-id policy.
;#
;# A connected descriptor lives in this adapter's `stdlib.local_ipc_slots`
;# table of `slots.slot-capacity` slots. The contract sees only a token
;# encoding a slot and that slot's generation. Every operation validates the token and holds a lease on the
;# slot across its host call, so a stale or forged token never reaches a
;# descriptor, a closed descriptor is never used, and every descriptor is
;# closed exactly once even when a forged token races the owner's close.
;# Tokens are not secrets: authority is the `LocalIpcConnection` owning one.
;#
;# Writes use `sendto(MSG_NOSIGNAL)`, so a peer that has gone away yields
;# EPIPE rather than a SIGPIPE that would end the process. A read or write is
;# one nonblocking attempt on the handed buffer's own storage, so nothing is
;# ever pending. A readiness wait polls one descriptor for at most
;# `local_ipc.wait-slice-ms`. Native structures live on the stack and are
;# zeroed before each host call; apart from the closures `adapter` builds,
;# nothing here allocates.
;#
;# On other targets every host call reports ENOSYS, which is
;# `UnsupportedTarget`.
(import stdlib.byte_buf)
(import stdlib.local_ipc)
(import stdlib.local_ipc_slots as slots)
(import stdlib.time)
(import stdlib.net_linux_core)
(import stdlib.net_linux_core.host-errno)

;; lint-allow: unused-import -- preserves the IPC-qualified Linux pollfd layout.
(import stdlib.net_linux_core.LinuxPollFd)
(import stdlib.net_linux_core.LinuxSockLen)

;: Linux x86-64 syscall numbers.
(define syscall-read : i64
  (net_linux_core.syscall-number (net_linux_core.Read)))

;: See `syscall-read`.
(define syscall-close : i64
  (net_linux_core.syscall-number (net_linux_core.Close)))

;: See `syscall-read`.
(define syscall-poll : i64
  (net_linux_core.syscall-number (net_linux_core.Poll)))

;: See `syscall-read`.
(define syscall-socket : i64
  (net_linux_core.syscall-number (net_linux_core.Socket)))

;: See `syscall-read`.
(define syscall-connect : i64
  (net_linux_core.syscall-number (net_linux_core.Connect)))

;: See `syscall-read`.
(define syscall-sendto : i64
  (net_linux_core.syscall-number (net_linux_core.SendTo)))

;: See `syscall-read`.
(define syscall-getsockopt : i64
  (net_linux_core.syscall-number (net_linux_core.GetSockOpt)))

;: See `syscall-read`.
(define syscall-newfstatat : i64
  (net_linux_core.syscall-number (net_linux_core.NewFstatAt)))

;: `AF_UNIX`.
(define af-unix : i64
  net_linux_core.af-unix)

;: `SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC`: the only socket type this
;: adapter creates, atomically nonblocking and close-on-exec.
(define socket-type : i64
  (bit-or net_linux_core.sock-stream net_linux_core.socket-flags))

;: `struct sockaddr_un`: 110 bytes, `sun_family` at 0, `sun_path[108]` at 2.
(define sockaddr-path-offset : i64
  2)

;: `SOL_SOCKET`.
(define sol-socket : i64
  net_linux_core.sol-socket)

;: `SO_PEERCRED`.
(define so-peercred : i64
  17)

;: `AT_FDCWD`.
(define at-fdcwd : i64
  -100)

;: `AT_SYMLINK_NOFOLLOW`.
(define at-symlink-nofollow : i64
  256)

;: `struct stat` is 144 bytes; these are the byte offsets of the u32 fields
;: `st_mode`, `st_uid` and `st_gid`.
(define stat-mode-offset : i64
  24)

;: See `stat-mode-offset`.
(define stat-uid-offset : i64
  28)

;: See `stat-mode-offset`.
(define stat-gid-offset : i64
  32)

;: `S_IFMT`, `S_IFSOCK` and `S_IFLNK`.
(define s-ifmt : i64
  61440)

;: See `s-ifmt`.
(define s-ifsock : i64
  49152)

;: See `s-ifmt`.
(define s-iflnk : i64
  40960)

;: `MSG_NOSIGNAL`.
(define msg-nosignal : i64
  net_linux_core.msg-nosignal)

;: `poll` event bits.
(define pollin : i64
  net_linux_core.pollin)

;: See `pollin`.
(define pollout : i64
  net_linux_core.pollout)

;: See `pollin`.
(define pollerr : i64
  net_linux_core.pollerr)

;: See `pollin`.
(define pollhup : i64
  net_linux_core.pollhup)

;: See `pollin`.
(define pollnval : i64
  net_linux_core.pollnval)

;: Linux errno values this adapter distinguishes.
(define eperm : i64
  1)

;: See `eperm`.
(define enoent : i64
  2)

;: See `eperm`.
(define eintr : i64
  net_linux_core.eintr)

;: See `eperm`.
(define ebadf : i64
  net_linux_core.ebadf)

;: See `eperm`. Also `EWOULDBLOCK`.
(define eagain : i64
  11)

;: See `eperm`.
(define enomem : i64
  12)

;: See `eperm`.
(define eacces : i64
  13)

;: See `eperm`.
(define enotdir : i64
  20)

;: See `eperm`.
(define einval : i64
  22)

;: See `eperm`.
(define enfile : i64
  23)

;: See `eperm`.
(define emfile : i64
  24)

;: See `eperm`.
(define epipe : i64
  32)

;: See `eperm`.
(define enametoolong : i64
  36)

;: See `eperm`.
(define enosys : i64
  38)

;: See `eperm`.
(define eloop : i64
  40)

;: See `eperm`.
(define enotsock : i64
  88)

;: See `eperm`.
(define eprototype : i64
  91)

;: See `eperm`.
(define eprotonosupport : i64
  93)

;: See `eperm`.
(define eafnosupport : i64
  97)

;: See `eperm`.
(define econnreset : i64
  104)

;: See `eperm`.
(define enobufs : i64
  105)

;: See `eperm`.
(define eisconn : i64
  106)

;: See `eperm`.
(define enotconn : i64
  107)

;: See `eperm`.
(define econnrefused : i64
  111)

;: See `eperm`.
(define ealready : i64
  net_linux_core.ealready)

;: See `eperm`.
(define einprogress : i64
  net_linux_core.einprogress)

;: Largest descriptor a kernel returns; anything larger is adapter corruption.
(define fd-max : i64
  net_linux_core.fd-max)

;: Linux `struct ucred`: 12 bytes, 4-aligned.
(defstruct LinuxUcred
  (:repr c)
  (pid i32)
  (uid u32)
  (gid u32))

;: The caller's requirements on the socket's pathname metadata, checked before
;: every attempt. `owner-id` and `group-id` are the required `st_uid` and
;: `st_gid` (0..4294967294), or -1 for any; `forbidden-mode` holds permission
;: bits within 0o7777 that must be clear. A policy with a field out of range
;: fails every connect with `PolicyRejected` and host code EINVAL.
(defstruct LocalIpcLinuxPathPolicy
  (owner-id i64)
  (group-id i64)
  (forbidden-mode i64))

;: Host codes of pathname-policy rejections: the errno a comparable kernel
;: refusal reports. The final component is a symlink.
(define rejected-symlink : i64
  eloop)

;: The final component is not a socket.
(define rejected-not-socket : i64
  enotsock)

;: The owner or group differs from the policy.
(define rejected-identity : i64
  eperm)

;: A permission bit the policy forbids is set.
(define rejected-mode : i64
  eacces)

;: True for -1 (any) or a real user or group id.
(define (id-or-any? [value : i64]) : bool
  (and (>= value -1) (<= value 4294967294)))

;: True when every field of `policy` is in range.
(define (path-policy-valid? [policy : LocalIpcLinuxPathPolicy]) : bool
  (and
    (id-or-any? policy.owner-id)
    (id-or-any? policy.group-id)
    (>= policy.forbidden-mode 0)
    (<= policy.forbidden-mode 4095)))

;: Check pathname facts against `policy`. A symlink or other non-socket final
;: component is rejected before owner, group and mode are looked at.
(define (path-facts-check
  [policy : LocalIpcLinuxPathPolicy]
  [mode : i64]
  [owner : i64]
  [group : i64]) : local_ipc.LocalIpcStatus
  (let
    [kind : i64 (bit-and mode s-ifmt)]
    [rejection : i64
      (cond
        [(= kind s-iflnk) rejected-symlink]
        [(not (= kind s-ifsock)) rejected-not-socket]
        [(and (>= policy.owner-id 0) (not (= owner policy.owner-id)))
          rejected-identity]
        [(and (>= policy.group-id 0) (not (= group policy.group-id)))
          rejected-identity]
        [(not (= (bit-and mode policy.forbidden-mode) 0)) rejected-mode]
        [else 0])]
    (if (= rejection 0)
      (Ok)
      (Err (local_ipc.make-error (PolicyRejected) rejection)))))

;: An adapter-corruption error.
(define (corrupt) : local_ipc.LocalIpcError
  (local_ipc.make-error (AdapterCorrupt) 0))

;: The error for errno `code` from `newfstatat`, `socket` or `connect`.
(define (construction-error [code : i64]) : local_ipc.LocalIpcError
  (local_ipc.make-error
    (cond
      [(or
          (= code enoent)
          (= code enotdir)
          (= code econnrefused)
          (= code eprototype))
        (Unavailable)]
      [(or (= code eacces) (= code eperm)) (PermissionDenied)]
      [(or (= code emfile) (= code enfile) (= code enobufs) (= code enomem))
        (ResourceExhausted)]
      [(or (= code enametoolong) (= code eloop)) (InvalidEndpoint)]
      [(or
          (= code enosys)
          (= code eafnosupport)
          (= code eprotonosupport)
          (= code einval))
        (UnsupportedTarget)]
      [(or (= code einprogress) (= code ealready) (= code eisconn))
        (AdapterCorrupt)]
      [else (HostFailure)])
    code))

;: The error for errno `code` from a data, peer or readiness call.
(define (connection-error [code : i64]) : local_ipc.LocalIpcError
  (local_ipc.make-error
    (cond
      [(or (= code epipe) (= code econnreset) (= code enotconn)) (PeerClosed)]
      [(or (= code enobufs) (= code enomem)) (ResourceExhausted)]
      [(= code ebadf) (AdapterCorrupt)]
      [(= code enosys) (UnsupportedTarget)]
      [else (HostFailure)])
    code))

;: Only this unsafe capability may pass native scratch addresses to the test script.
(unsafe
  (define (ipc-host) : net_linux_core.Host
    (net_linux_core.Host
      (cfg
        test
        (net_linux_core.Injected
          (lambda ([n : i64]
            [a : i64]
            [b : i64]
            [c : i64]
            [d : i64]
            [e : i64]
            [f : i64]) : i64
            (unsafe
              (test-host n a b c d e f))))
        (net_linux_core.Kernel))
      linux-now-ms)))

;: A pointer as a syscall argument.
(unsafe
  (define (ptr-arg [address : (MutPtr u8)]) : i64
    (unsafe
      (cast (ptr->int address) : i64))))

;: Read the u32 at `offset` bytes into native storage.
(unsafe
  (define (native-u32 [base : (MutPtr u8)] [offset : i64]) : i64
    (cast
      (unsafe
        (ptr-read (ptr-cast (ptr-offset base offset) : (Ptr u32))))
      : i64)))

;: This adapter's descriptor table; each slot's one payload word is its
;: descriptor.
(define descriptor-table : slots.SlotTable
  (slots.make-table 1))

;: Payload word of a slot's descriptor.
(define word-fd : i64
  net_linux_core.word-fd)

;: Release a slot whose close claim this party won: close its descriptor
;: unless it was lost, then free the slot.
(unsafe
  (define (slot-close! [slot : i64]) : local_ipc.LocalIpcStatus
    (let
      [lost : bool
        (=
          (unsafe
            (slots.slot-poison (& descriptor-table) slot))
          slots.poison-lost)]
      [result
        (unsafe
          (net_linux_core.close-slot! (ipc-host) (& descriptor-table) slot))]
      (cond
        [lost (Err (corrupt))]
        ;; Linux releases the descriptor even when close reports EINTR, so it
        ;; is never retried.
        [(or (= result 0) (= (host-errno result) eintr)) (Ok)]
        [(= (host-errno result) 0) (Err (corrupt))]
        [else (Err (connection-error (host-errno result)))]))))

;: Lease the descriptor a token names, shared with other leases. A result of
;: at least 0 is the descriptor, open until `lease-release!` of its slot;
;: otherwise a negative slot status is returned and no lease
;: is held.
(unsafe
  (define (lease-acquire [token : i64]) : i64
    (let
      [slot : i64
        (unsafe
          (slots.lease-acquire (& descriptor-table) token false))]
      (cond
        [(= slot slots.lease-claimed)
          (unsafe
            (slot-close! (slots.token-slot token)))
          slots.lease-stale]
        [(< slot 0) slot]
        [else
          (unsafe
            (slots.slot-get (& descriptor-table) slot word-fd))]))))

;: Drop one lease. The last lease on a closing slot performs its close; that
;: result has no caller left to receive it.
(unsafe
  (define (lease-release! [slot : i64]) : unit
    (if (unsafe
      (slots.lease-release! (& descriptor-table) slot))
      (begin
        (let
          [_close-status
            (unsafe
              (slot-close! slot))]
          unit)
        unit)
      unit)))

;: Close the connection a token names. The descriptor is closed now if no
;: lease is held, else by the last lease, and in that case this reports `Ok`.
(unsafe
  (define (token-close! [token : i64]) : local_ipc.LocalIpcStatus
    (let
      [claim : i64
        (unsafe
          (slots.token-close! (& descriptor-table) token))]
      (cond
        [(= claim slots.close-stale) (Err (local_ipc.make-error (Closed) 0))]
        [(= claim slots.close-deferred) (Ok)]
        [else
          (unsafe
            (slot-close! claim))]))))

;: Close a construction descriptor exactly once. Its result is not reported:
;: the attempt's own outcome is.
(unsafe
  (define (close-construction [fd : i64]) : unit
    (unsafe
      (net_linux_core.close-fd (ipc-host) fd))
    unit))

;: Copy the validated name into zeroed `sockaddr_un` storage.
;:
;: Caller contract: `address` points at 110 writable zeroed bytes and `name`
;: holds at most `local_ipc.unix-path-max` bytes, so the NUL after it stays.
(unsafe
  (define (address-fill! [address : (MutPtr u8)] [name : (& name bytes)]) : unit
    (let
      [index : i64 0]
      [length : i64 (byte_buf.bytes-length name)]
      (unsafe
        (ptr-write! address (cast af-unix : u8)))
      (while (< index length)
        (unsafe
          (ptr-write!
            (ptr-offset address (+ sockaddr-path-offset index))
            (byte_buf.bytes-ref name index)))
        (set! index (+ index 1))))))

;: The pathname check of one attempt, on the NUL-terminated path in `address`.
(unsafe
  (define (path-check
    [policy : LocalIpcLinuxPathPolicy]
    [address : (MutPtr u8)]
    [status : (MutPtr u8)]) : local_ipc.LocalIpcStatus
    (let
      [result : i64
        (unsafe
          (net_linux_core.host
            (ipc-host)
            (net_linux_core.NewFstatAt)
            at-fdcwd
            (ptr-arg (ptr-offset address sockaddr-path-offset))
            (ptr-arg status)
            at-symlink-nofollow
            0
            0))]
      (cond
        [(= result 0)
          (path-facts-check
            policy
            (unsafe
              (native-u32 status stat-mode-offset))
            (unsafe
              (native-u32 status stat-uid-offset))
            (unsafe
              (native-u32 status stat-gid-offset)))]
        [(= (host-errno result) 0) (Err (corrupt))]
        [else (Err (construction-error (host-errno result)))]))))

;: The socket and connect of one attempt, in reserved `slot`. The slot is
;: published or returned, and the descriptor is published or closed once; a
;: value no kernel returns as a descriptor is never closed.
(unsafe
  (define (socket-connect [slot : i64] [address : (MutPtr u8)] [length : i64]) : local_ipc.LocalIpcConnectStep
    (let
      [fd : i64
        (unsafe
          (net_linux_core.create-fd
            (ipc-host)
            af-unix
            net_linux_core.sock-stream))]
      (if (not (net_linux_core.valid-fd? fd))
        (begin
          (unsafe
            (slots.slot-unreserve! (& descriptor-table) slot))
          (ConnectFailed
            (if (> (host-errno fd) 0)
              (construction-error (host-errno fd))
              (corrupt))))
        (let
          [result : i64
            (unsafe
              (net_linux_core.host
                (ipc-host)
                (net_linux_core.Connect)
                fd
                (ptr-arg address)
                (+ length 3)
                0
                0
                0))]
          (if (= result 0)
            (let
              [_stored : unit
                (unsafe
                  (slots.slot-set! (& descriptor-table) slot word-fd fd))]
              [token : i64
                (unsafe
                  (slots.slot-publish! (& descriptor-table) slot))]
              (if (< token 0)
                (begin
                  (unsafe
                    (close-construction fd))
                  (ConnectFailed (local_ipc.make-error (ResourceExhausted) 0)))
                (Connected token)))
            (let
              [code : i64 (host-errno result)]
              (unless
                (= code ebadf)
                (unsafe
                  (close-construction fd)))
              (unsafe
                (slots.slot-unreserve! (& descriptor-table) slot))
              (cond
                [(or (= code eagain) (= code eintr)) (RetryConnect)]
                [(= code 0) (ConnectFailed (corrupt))]
                [else (ConnectFailed (construction-error code))]))))))))

;: True when a handed buffer's live length fits its storage.
(define (buffer-sound? [buffer : (& buffer byte_buf.ByteBuf)]) : bool
  (and (>= buffer.len 0) (<= buffer.len (array-length buffer.slots))))

;: One whole construction transaction for socket path `name` under `policy`.
;: The name and policy are checked here, before any native storage is
;: written, so this is sound for every argument.
(define (attempt [policy : LocalIpcLinuxPathPolicy] [name : (& name bytes)]) : local_ipc.LocalIpcConnectStep
  (let
    [address-storage (net_linux_core.UnixAddress 0 (make-array u8 108))]
    [status-storage : (Array u64 18) (make-array u64 18)]
    [address : (MutPtr u8)
      (unsafe
        (ptr-cast (ptr-addr-of address-storage) : (MutPtr u8)))]
    [status : (MutPtr u8)
      (unsafe
        (ptr-cast (ptr-addr-of status-storage) : (MutPtr u8)))]
    (cond
      [(not (path-policy-valid? policy))
        (ConnectFailed (local_ipc.make-error (PolicyRejected) einval))]
      [(not (local_ipc.unix-path-bytes-valid? name))
        (ConnectFailed (local_ipc.make-error (InvalidEndpoint) 0))]
      [else
        (unsafe
          (address-fill! address name))
        (match (unsafe
          (path-check policy address status))
          [(Err failure) (ConnectFailed failure)]
          [(Ok)
            (let
              [slot : i64
                (unsafe
                  (slots.slot-reserve! (& descriptor-table)))]
              (if (< slot 0)
                (ConnectFailed (local_ipc.make-error (ResourceExhausted) 0))
                (unsafe
                  (socket-connect slot address (byte_buf.bytes-length name)))))])])))

;: Adapter `connect-attempt` under `policy`. Any code holding the adapter can
;: call this with any family and bytes.
(define (connect-attempt
  [policy : LocalIpcLinuxPathPolicy]
  [family : i64]
  [name : byte_buf.ByteBuf]) : local_ipc.LocalIpcConnectReply
  (let
    [step : local_ipc.LocalIpcConnectStep
      (cond
        [(not (= family local_ipc.family-unix-path))
          (ConnectFailed (local_ipc.make-error (UnsupportedTarget) 0))]
        [(not (buffer-sound? (& name)))
          (ConnectFailed (local_ipc.make-error (InvalidEndpoint) 0))]
        [else (attempt policy (byte_buf.as-bytes (& name)))])]
    (local_ipc.LocalIpcConnectReply step name)))

;: Peer facts from one `getsockopt(SO_PEERCRED)` result. Only a successful call
;: that returned exactly 12 bytes and a nonnegative PID yields facts; Linux has
;: no session id.
(define (peer-step
  [result : i64]
  [length : i64]
  [pid : i64]
  [uid : i64]
  [gid : i64]) : local_ipc.LocalIpcPeerStep
  (cond
    [(and
        (= result 0)
        (= length (comptime (size-of (type LinuxUcred))))
        (>= pid 0))
      (PeerKnown (local_ipc.LocalIpcPeer pid uid gid -1))]
    [(> (host-errno result) 0)
      (PeerFailed (connection-error (host-errno result)))]
    [else (PeerFailed (corrupt))]))

;: Adapter `peer`.
(define (linux-peer [_context : i64] [handle : i64]) : local_ipc.LocalIpcPeerStep
  (let
    [fd : i64
      (unsafe
        (lease-acquire handle))]
    (cond
      [(= fd slots.lease-stale) (PeerFailed (local_ipc.make-error (Closed) 0))]
      [(= fd slots.lease-poisoned) (PeerFailed (corrupt))]
      [(= fd slots.lease-busy)
        (PeerFailed (local_ipc.make-error (ResourceExhausted) 0))]
      [else
        (let
          [credentials : LinuxUcred
            (LinuxUcred (cast 0 : i32) (cast 0 : u32) (cast 0 : u32))]
          [length : LinuxSockLen
            (LinuxSockLen (cast (comptime (size-of (type LinuxUcred))) : u32))]
          [credentials-ptr : (MutPtr u8)
            (unsafe
              (ptr-cast (ptr-addr-of credentials) : (MutPtr u8)))]
          [length-ptr : (MutPtr u8)
            (unsafe
              (ptr-cast (ptr-addr-of length) : (MutPtr u8)))]
          [result : i64
            (unsafe
              (net_linux_core.host
                (ipc-host)
                (net_linux_core.GetSockOpt)
                fd
                sol-socket
                so-peercred
                (ptr-arg credentials-ptr)
                (ptr-arg length-ptr)
                0))]
          [seen : LinuxUcred
            (unsafe
              (ptr-read (ptr-cast credentials-ptr : (Ptr LinuxUcred))))]
          [seen-length : LinuxSockLen
            (unsafe
              (ptr-read (ptr-cast length-ptr : (Ptr LinuxSockLen))))]
          (when
            (= (host-errno result) ebadf)
            (unsafe
              (slots.slot-poison!
                (& descriptor-table)
                (slots.token-slot handle)
                slots.poison-lost)))
          (unsafe
            (lease-release! (slots.token-slot handle)))
          (peer-step
            result
            (cast seen-length.value : i64)
            (cast seen.pid : i64)
            (cast seen.uid : i64)
            (cast seen.gid : i64)))])))

;: A data or readiness step and the poison it leaves on the slot.
(defstruct LinuxIoOutcome
  (:must-use)
  (step local_ipc.LocalIpcIoStep)
  (poison i64))

;: Classify one raw `read` (or, when `writing`, `sendto`) result for a request
;: of `requested` bytes. Progress is 1..`requested`; zero is EOF for a read and
;: corruption for a write. Any other count is corruption and poisons the slot.
(define (transfer-outcome [result : i64] [requested : i64] [writing : bool]) : LinuxIoOutcome
  (let
    [code : i64 (host-errno result)]
    (cond
      [(and (>= result 1) (<= result requested))
        (LinuxIoOutcome (Progress result) slots.poison-none)]
      [(and (= result 0) (not writing))
        (LinuxIoOutcome (PeerClosed) slots.poison-none)]
      [(= code eagain) (LinuxIoOutcome (WouldBlock) slots.poison-none)]
      [(= code eintr) (LinuxIoOutcome (Interrupted) slots.poison-none)]
      [(= code 0) (LinuxIoOutcome (IoFailed (corrupt)) slots.poison-corrupt)]
      [else
        (LinuxIoOutcome
          (IoFailed (connection-error code))
          (if (= code ebadf)
            slots.poison-lost
            slots.poison-none))])))

;: One nonblocking transfer between the leased descriptor and the live bytes
;: of `buffer`.
(define (transfer
  [handle : i64]
  [buffer : (&mut buffer byte_buf.ByteBuf)]
  [writing : bool]) : local_ipc.LocalIpcIoStep
  (let
    [requested : i64 buffer.len]
    (if (or (< requested 1) (not (buffer-sound? (& (deref buffer)))))
      (IoFailed (local_ipc.make-error (InvalidRange) 0))
      (let
        [fd : i64
          (unsafe
            (lease-acquire handle))]
        (cond
          [(= fd slots.lease-stale)
            (IoFailed (local_ipc.make-error (Closed) 0))]
          [(= fd slots.lease-poisoned) (IoFailed (corrupt))]
          [(= fd slots.lease-busy)
            (IoFailed (local_ipc.make-error (ResourceExhausted) 0))]
          [else
            (let
              [data : i64
                (unsafe
                  (cast (ptr->int (__tl_array-data buffer.slots)) : i64))]
              [result : i64
                (if writing
                  (unsafe
                    (net_linux_core.host
                      (ipc-host)
                      (net_linux_core.SendTo)
                      fd
                      data
                      requested
                      msg-nosignal
                      0
                      0))
                  (unsafe
                    (net_linux_core.host
                      (ipc-host)
                      (net_linux_core.Read)
                      fd
                      data
                      requested
                      0
                      0
                      0)))]
              [outcome : LinuxIoOutcome
                (transfer-outcome result requested writing)]
              (unsafe
                (slots.slot-poison!
                  (& descriptor-table)
                  (slots.token-slot handle)
                  outcome.poison))
              (unsafe
                (lease-release! (slots.token-slot handle)))
              outcome.step)])))))

;: Adapter `read-once`: `read` into the front of `buffer`.
(define (linux-read-once
  [_context : i64]
  [handle : i64]
  [buffer : byte_buf.ByteBuf]) : local_ipc.LocalIpcIoReply
  (let
    [step : local_ipc.LocalIpcIoStep (transfer handle (&mut buffer) false)]
    (local_ipc.LocalIpcIoReply step buffer)))

;: Adapter `write-once`: `sendto(MSG_NOSIGNAL)` of a prefix of `buffer`.
(define (linux-write-once
  [_context : i64]
  [handle : i64]
  [buffer : byte_buf.ByteBuf]) : local_ipc.LocalIpcIoReply
  (let
    [step : local_ipc.LocalIpcIoStep (transfer handle (&mut buffer) true)]
    (local_ipc.LocalIpcIoReply step buffer)))

;: Adapter `poll-pending`. Nothing is ever pending here, so this call is a
;: contract violation.
(define (linux-poll-pending
  [_context : i64]
  [_handle : i64]
  [buffer : byte_buf.ByteBuf]
  [_slice-ms : i64]) : local_ipc.LocalIpcIoReply
  (local_ipc.LocalIpcIoReply (IoFailed (corrupt)) buffer))

;: Adapter `cancel-pending`: nothing is ever pending.
(define (linux-cancel-pending [_context : i64] [_handle : i64]) : unit
  unit)

;: `slice-ms` clamped to 1..`local_ipc.wait-slice-ms`, so no host wait is
;: unbounded or zero.
(define (bounded-slice [slice-ms : i64]) : i64
  (cond
    [(< slice-ms 1) 1]
    [(> slice-ms local_ipc.wait-slice-ms) local_ipc.wait-slice-ms]
    [else slice-ms]))

;: A readiness step and the poison it leaves on the slot.
(defstruct LinuxWaitOutcome
  (:must-use)
  (step local_ipc.LocalIpcWaitStep)
  (poison i64))

;: Classify one `poll` of descriptor `fd` for `events`, given what the kernel
;: left in the `pollfd`. The kernel writes only `revents`, and only requested
;: events plus POLLERR, POLLHUP and POLLNVAL; anything else, a count other
;: than 0 or 1, or `revents` inconsistent with the count is corruption.
;: POLLNVAL means the descriptor is no longer open, so it is also lost.
(define (wait-outcome
  [result : i64]
  [fd : i64]
  [events : i64]
  [seen-fd : i64]
  [seen-events : i64]
  [revents : i64]) : LinuxWaitOutcome
  (ipc-wait-outcome
    (net_linux_core.poll-result result fd events seen-fd seen-events revents)))

;: Retain IPC poison and errno policy for a classified poll.
(define (ipc-wait-outcome [outcome : net_linux_core.PollResult]) : LinuxWaitOutcome
  (match outcome
    [(Idle) (LinuxWaitOutcome (NotReady) slots.poison-none)]
    [(Wake) (LinuxWaitOutcome (Ready) slots.poison-none)]
    [(Lost) (LinuxWaitOutcome (WaitFailed (corrupt)) slots.poison-lost)]
    [(Malformed) (LinuxWaitOutcome (WaitFailed (corrupt)) slots.poison-corrupt)]
    [(PollError code)
      (LinuxWaitOutcome
        (if (= code eintr)
          (WaitInterrupted)
          (WaitFailed (connection-error code)))
        (if (= code ebadf)
          slots.poison-lost
          slots.poison-none))]))

;: Adapter `wait-ready`: one `poll` of the leased descriptor for at most one
;: bounded slice. Readable includes hang-up, so the next read returns queued
;: tail bytes before EOF; writable includes error and hang-up, so the next
;: write reports its exact error.
(define (linux-wait-ready
  [_context : i64]
  [handle : i64]
  [interest : i64]
  [slice-ms : i64]) : local_ipc.LocalIpcWaitStep
  (if (not
    (or
      (= interest local_ipc.interest-read)
      (= interest local_ipc.interest-write)))
    (WaitFailed (local_ipc.make-error (InvalidRange) 0))
    (let
      [fd : i64
        (unsafe
          (lease-acquire handle))]
      (cond
        [(= fd slots.lease-stale)
          (WaitFailed (local_ipc.make-error (Closed) 0))]
        [(= fd slots.lease-poisoned) (WaitFailed (corrupt))]
        [(= fd slots.lease-busy)
          (WaitFailed (local_ipc.make-error (ResourceExhausted) 0))]
        [else
          (let
            [events : i64
              (if (= interest local_ipc.interest-read)
                pollin
                pollout)]
            [outcome
              (ipc-wait-outcome
                (unsafe
                  (net_linux_core.poll-slice
                    (ipc-host)
                    fd
                    events
                    (bounded-slice slice-ms))))]
            (unsafe
              (slots.slot-poison!
                (& descriptor-table)
                (slots.token-slot handle)
                outcome.poison))
            (unsafe
              (lease-release! (slots.token-slot handle)))
            outcome.step)]))))

;: Adapter `delay`: `poll` with no descriptors for one bounded slice. It
;: returns 0 or EINTR; anything else is corruption.
(define (linux-delay [_context : i64] [ms : i64]) : local_ipc.LocalIpcStatus
  (match (unsafe
    (net_linux_core.poll-slice (ipc-host) -1 0 (bounded-slice ms)))
    [(Idle) (Ok)]
    [(PollError code)
      (if (= code eintr)
        (Ok)
        (Err (corrupt)))]
    [_ (Err (corrupt))]))

;: Adapter `close`.
(define (linux-close [_context : i64] [handle : i64]) : local_ipc.LocalIpcStatus
  (unsafe
    (token-close! handle)))

;: Adapter `now-ms`: checked monotonic milliseconds, -1 when unavailable.
(define (linux-now-ms [_context : i64]) : i64
  (time.ms-or (time.monotonic-ms) -1))

;: The adapter for Unix-domain sockets whose pathname metadata passes
;: `policy`. Its connect function is a closure over the policy, allocated in
;: the active arena; keep the adapter inside that arena. Its context is unused.
(define (adapter [policy : LocalIpcLinuxPathPolicy]) : local_ipc.LocalIpcAdapter
  (let
    [owner : i64 policy.owner-id]
    [group : i64 policy.group-id]
    [forbidden : i64 policy.forbidden-mode]
    (local_ipc.LocalIpcAdapter
      0
      linux-now-ms
      (lambda ([_context : i64] [family : i64] [name : byte_buf.ByteBuf]) : local_ipc.LocalIpcConnectReply
        (connect-attempt
          (LocalIpcLinuxPathPolicy owner group forbidden)
          family
          name))
      linux-peer
      linux-read-once
      linux-write-once
      linux-poll-pending
      linux-cancel-pending
      linux-wait-ready
      linux-delay
      linux-close)))

;; Syscall injection for `typelisp test`, absent from every other build. Each
;; syscall number counts its calls. A scripted row replaces the `call`-th call
;; of `number` (1-based, since the last reset) with `result`, after writing up
;; to four output fields into that call's native storage; -1 leaves a field.
;; The fields are newfstatat mode/uid/gid, getsockopt length/pid/uid/gid and
;; poll fd/events/revents.
;: Syscall numbers the call counters cover.
(cfg
  test
  (define test-number-limit : i64
    300))

;: Scripted rows one test can hold.
(cfg
  test
  (define test-row-capacity : i64
    8))

;: Words per scripted row: number, call, result, four outputs, used.
(cfg
  test
  (define test-row-words : i64
    8))

;: Calls per syscall number.
(cfg
  test
  (define test-calls : (__tl_dyn-array i64)
    (__tl_make-array i64 test-number-limit)))

;: Scripted rows.
(cfg
  test
  (define test-rows : (__tl_dyn-array i64)
    (__tl_make-array i64 (* test-row-capacity test-row-words))))

;: Clear every counter and scripted row.
(cfg
  test
  (define (test-reset!) : unit
    (let
      [index : i64 0]
      (while (< index test-number-limit)
        (set! (array-ref test-calls index) 0)
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index (* test-row-capacity test-row-words))
        (set! (array-ref test-rows index) 0)
        (set! index (+ index 1))))))

;: Calls of syscall `number` since the last reset.
(cfg
  test
  (define (test-call-count [number : i64]) : i64
    (array-ref test-calls number)))

;: Script the `call`-th call of `number`. A full script traps.
(cfg
  test
  (define (test-script!
    [number : i64]
    [call : i64]
    [result : i64]
    [out0 : i64]
    [out1 : i64]
    [out2 : i64]
    [out3 : i64]) : unit
    (let
      [row : i64 0]
      [placed : bool false]
      (while (and (not placed) (< row test-row-capacity))
        (let
          [base : i64 (* row test-row-words)]
          (when
            (= (array-ref test-rows (+ base 1)) 0)
            (set! (array-ref test-rows base) number)
            (set! (array-ref test-rows (+ base 1)) call)
            (set! (array-ref test-rows (+ base 2)) result)
            (set! (array-ref test-rows (+ base 3)) out0)
            (set! (array-ref test-rows (+ base 4)) out1)
            (set! (array-ref test-rows (+ base 5)) out2)
            (set! (array-ref test-rows (+ base 6)) out3)
            (set! placed true))
          (set! row (+ row 1))))
      (if placed
        unit
        (begin
          (/ 1 0)
          unit)))))

;: Script only a result.
(cfg
  test
  (define (test-inject! [number : i64] [call : i64] [result : i64]) : unit
    (test-script! number call result -1 -1 -1 -1)))

;: Write `value` as a u32 at `offset` bytes past `address`, unless it is -1.
(cfg
  test
  (unsafe
    (define (test-put-u32! [address : i64] [offset : i64] [value : i64]) : unit
      (if (= value -1)
        unit
        (unsafe
          (ptr-write!
            (int->ptr (cast (+ address offset) : u64) : (MutPtr u32))
            (cast value : u32)))))))

;: Write `value` as an i16 at `offset` bytes past `address`, unless it is -1.
(cfg
  test
  (unsafe
    (define (test-put-i16! [address : i64] [offset : i64] [value : i64]) : unit
      (if (= value -1)
        unit
        (unsafe
          (ptr-write!
            (int->ptr (cast (+ address offset) : u64) : (MutPtr i16))
            (cast value : i16)))))))

;: Write a scripted row's outputs into the native storage of its call.
(cfg
  test
  (unsafe
    (define (test-write-outputs!
      [number : i64]
      [a : i64]
      [c : i64]
      [d : i64]
      [e : i64]
      [base : i64]) : unit
      (let
        [out0 : i64 (array-ref test-rows (+ base 3))]
        [out1 : i64 (array-ref test-rows (+ base 4))]
        [out2 : i64 (array-ref test-rows (+ base 5))]
        [out3 : i64 (array-ref test-rows (+ base 6))]
        (cond
          [(= number syscall-newfstatat)
            (unsafe
              (test-put-u32! c stat-mode-offset out0))
            (unsafe
              (test-put-u32! c stat-uid-offset out1))
            (unsafe
              (test-put-u32! c stat-gid-offset out2))]
          [(= number syscall-getsockopt)
            (unsafe
              (test-put-u32! e 0 out0))
            (unsafe
              (test-put-u32! d 0 out1))
            (unsafe
              (test-put-u32! d 4 out2))
            (unsafe
              (test-put-u32! d 8 out3))]
          [(and (= number syscall-poll) (not (= a 0)))
            (unsafe
              (test-put-u32! a 0 out0))
            (unsafe
              (test-put-i16! a 4 out1))
            (unsafe
              (test-put-i16! a 6 out2))]
          [else unit])))))

;: `host` under `typelisp test`.
(cfg
  test
  (unsafe
    (define (test-host
      [number : i64]
      [a : i64]
      [b : i64]
      [c : i64]
      [d : i64]
      [e : i64]
      [f : i64]) : i64
      (let
        [call : i64 (+ (array-ref test-calls number) 1)]
        [row : i64 0]
        [scripted : i64 -1]
        (set! (array-ref test-calls number) call)
        (while (and (< scripted 0) (< row test-row-capacity))
          (let
            [base : i64 (* row test-row-words)]
            (when
              (and
                (= (array-ref test-rows base) number)
                (= (array-ref test-rows (+ base 1)) call)
                (= (array-ref test-rows (+ base 7)) 0))
              (set! (array-ref test-rows (+ base 7)) 1)
              (set! scripted base))
            (set! row (+ row 1))))
        (if (< scripted 0)
          (unsafe
            (net_linux_core.host-raw number a b c d e f))
          (begin
            (unsafe
              (test-write-outputs! number a c d e scripted))
            (array-ref test-rows (+ scripted 2))))))))