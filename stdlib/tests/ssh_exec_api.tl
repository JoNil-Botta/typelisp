;# Scripted exec transcripts over the transport test's fake duplex and sealed
;# peer. Each case authenticates with the credential mock, hands the
;# connection to ssh_exec and checks every client packet byte by byte.
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.io)
(import stdlib.string)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.ssh_session as sess)
(import stdlib.ssh_exec as ex)
(import stdlib.tests.ssh_transport_api as tx)
(import stdlib.tests.ssh_transport_policy_api as pt)
(import stdlib.tests.ssh_userauth_client_api as ux)
(import (credentials.backend
  stdlib.ssh_credentials
  (adapter.MockContext r)
  adapter.mock-enumerate!
  adapter.mock-sign!
  adapter.mock-close!
  ssh_exec_api.mock) as mock)

; Authentication up to the written signed request.
(define (opened
  [script : credentials.MockScript]
  [observer : (& r credentials.MockObserver)]) : (mock.Provider r)
  (match (mock.open
    (credentials.mock-context script observer)
    (credentials.default-limits))
    [(Opened provider) provider]
    [_ (io.panic "mock open failed")]))

(define (signed-in [p : (&mut tx.Peer)]) : ua.Client
  (sign-in p (ux.begin-auth p "ssh-ed25519") (tx.hash-hex 0)))

; Enumerate, probe and sign under the given session ID over a client started
; up to Enumerate.
(define (sign-in [p : (&mut tx.Peer)] [c : ua.Client] [session : String]) : ua.Client
  (let
    [observer (credentials.mock-observer)]
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) 9223372036854775807 65536)]
    [script (credentials.mock-script (Done) (Done))]
    [blob (ux.ed-key 1)]
    [sig (ux.signature-bytes 64 7)]
    (ux.add-identity! (&mut script) 3 (ux.ed-key 1) (One (credentials.Ed25519)))
    (ux.add-step!
      (&mut script)
      3
      (credentials.Ed25519)
      (ux.expected-preimage-for session "ssh-ed25519" (& blob))
      (Reply (credentials.Ed25519) (ux.signature-bytes 64 7)))
    (with
      ([provider (opened script (& observer)) mock.release-provider])
      (test.assert-true
        (match (mock.enumerate! (&mut provider) (&mut control))
          [(Done) true]
          [_ false])
        "enumerate")
      (let
        [e (ua.identities! (&mut c) (mock.identity-view (& provider)) 1)]
        (test.assert-i64-eq (ux.event-code (& e)) 1 "probe queued")
        (ua.close-event e))
      (set! c (ux.expect c 0 0 "probe written"))
      (let
        [probe (ux.request-prefix false "ssh-ed25519" (& blob))]
        (ux.expect-sealed-bytes! p (& probe) "probe"))
      (let
        [ok (ux.pk-ok "ssh-ed25519" (& blob))]
        (tx.peer-send-bytes! p (buf.as-bytes (& ok))))
      (tx.release!)
      (let
        [s (ux.drive c 0)]
        [u s.client]
        [e s.event]
        (match e
          [(Sign request)
            (match (ua.sign-token (& request) (mock.identity-view (& provider)))
              [(SignWith token)
                (let
                  [result
                    (mock.sign!
                      (&mut provider)
                      token
                      (ua.sign-algorithm (& request))
                      (ua.preimage (& request))
                      (&mut control))]
                  [after (ua.signed! (&mut u) request result 1)]
                  (test.assert-i64-eq
                    (ux.event-code (& after))
                    1
                    "signed queued")
                  (ua.close-event after))]
              [(UnknownIdentity)
                (ua.close-sign-request request)
                (test.assert-true false "token")])]
          [_ (test.assert-true false "sign requested")])
        (set! c (ux.expect u 0 0 "signed request written")))
      (let
        [signed (ux.expected-signed "ssh-ed25519" (& blob) (& sig))]
        (ux.expect-sealed-bytes! p (& signed) "signed request")))
    c))

; Drive to Authenticated and take the ssh-connection capability.
(define (connected [c : ua.Client]) : ua.Connection
  (match (ua.connect (ux.expect c 0 7 "authenticated"))
    [(Connected conn) conn]
    [(NotAuthenticated back)
      (ua.close back)
      (io.panic "connect")]))

; Channel limits: a 4 KiB window of 1000-byte packets under the test
; transport's 1024-byte packets and 8 KiB inbound queue.
(define (limits [window : i64] [packet : i64]) : sess.Limits
  (sess.Limits
    window
    packet
    16384
    16384
    16384
    0
    0
    0
    4096
    1024
    2048
    1073741824
    100000
    1024
    100
    10
    1000000))

(define (started [s : ex.Start]) : ex.Exec
  (match s
    [(Started x) x]
    [(InvalidConfiguration) (io.panic "exec start")]))

(define (begin-exec
  [p : (&mut tx.Peer)]
  [env : sess.Environment]
  [l : sess.Limits]) : ex.Exec
  (exec-after p (signed-in p) env l))

; USERAUTH_SUCCESS, then start the exec over the signed-in client.
(define (exec-after
  [p : (&mut tx.Peer)]
  [c : ua.Client]
  [env : sess.Environment]
  [l : sess.Limits]) : ex.Exec
  (tx.peer-send! p (ux.success-hex))
  (tx.release!)
  (let
    [cmd "git-upload-pack 'repo'"]
    (started (ex.start (connected c) l env (buf.str-as-bytes (& cmd)) 1))))

; Exec driving.
(define (event-code [e : (& ex.Event)]) : i64
  (match e
    [(Idle _ _) 0]
    [(Busy) 1]
    [(NeedKexInit) 2]
    [(NeedKexReply) 3]
    [(Output) 4]
    [(Finished) 5]))

; Run until Idle, Output or Finished, answering exchange steps with the stub
; of generation gen.
(define (drive [x : ex.Exec] [gen : i64] [now : i64]) : ex.Stepped
  (let
    [n : i64 0]
    (while true
      (set! n (+ n 1))
      (test.assert-true (< n 10000) "bounded drive")
      (let
        [s (ex.progress x now)]
        [u s.exec]
        [e s.event]
        (match (event-code (& e))
          [1 (set! x u)]
          [2
            (let
              [init (tx.stub-init)]
              (test.assert-true
                (ex.kex-init! (&mut u) (buf.as-bytes (& init)))
                "stub init accepted"))
            (set! x u)]
          [3 (set! x (ex.kex-keys u (tx.stub-keys gen)))]
          [_ (return (ex.Stepped u e))])))
    (io.panic "unreachable")))

(define (expect
  [x : ex.Exec]
  [gen : i64]
  [now : i64]
  [code : i64]
  [message : String]) : ex.Exec
  (let
    [s (drive x gen now)]
    [u s.exec]
    (test.assert-i64-eq (event-code (& s.event)) code message)
    u))

; Run until Idle, leaving any output queued in the engine.
(define (settle [x : ex.Exec] [gen : i64] [now : i64]) : ex.Exec
  (while true
    (let
      [s (drive x gen now)]
      [code (event-code (& s.event))]
      (set! x s.exec)
      (test.assert-true (!= code 5) "still running")
      (when (= code 0) (return x))))
  x)

; Run to Finished; output may be reported on the way.
(define (to-end [x : ex.Exec] [gen : i64] [now : i64] [message : String]) : ex.Exec
  (while true
    (let
      [s (drive x gen now)]
      [code (event-code (& s.event))]
      (set! x s.exec)
      (when (= code 5) (return x))
      (test.assert-i64-eq code 4 (string.copy (& message)))))
  x)

(define (outcome [x : ex.Exec]) : ex.Outcome
  (match (ex.finish x)
    [(Done o) o]
    [(NotFinished back)
      (ex.close back)
      (io.panic "not finished")]))

; Packet builders. The client's channel is 0 and the peer's 7.
(define (text [out : buf.ByteBuf] [s : String]) : buf.ByteBuf
  (ux.push-text out s))

(define (head [number : i64] [recipient : i64]) : buf.ByteBuf
  (wire.push-uint32 (wire.push-byte (buf.new) number) recipient))

(define (confirm [window : i64] [packet : i64]) : buf.ByteBuf
  (wire.push-uint32
    (wire.push-uint32 (wire.push-uint32 (head 91 0) 7) window)
    packet))

(define (data [s : String]) : buf.ByteBuf
  (text (head 94 0) s))

(define (data-bytes [b : (& buf.ByteBuf)]) : buf.ByteBuf
  (wire.push-string (head 94 0) (buf.as-bytes b)))

(define (stderr [s : String]) : buf.ByteBuf
  (text (wire.push-uint32 (head 95 0) 1) s))

(define (request [name : String]) : buf.ByteBuf
  (wire.push-byte (text (head 98 0) name) 0))

(define (exit-status [code : i64]) : buf.ByteBuf
  (wire.push-uint32 (request "exit-status") code))

(define (exit-signal) : buf.ByteBuf
  (text
    (text (wire.push-byte (text (request "exit-signal") "KILL") 1) "killed")
    ""))

(define (send! [p : (&mut tx.Peer)] [b : buf.ByteBuf]) : unit
  (tx.peer-send-bytes! p (buf.as-bytes (& b))))

(define (client! [p : (&mut tx.Peer)] [want : buf.ByteBuf] [message : String]) : unit
  (ux.expect-sealed-bytes! p (& want) message))

(define (open-hex [window : i64] [packet : i64]) : buf.ByteBuf
  (wire.push-uint32
    (wire.push-uint32
      (wire.push-uint32 (text (wire.push-byte (buf.new) 90) "session") 0)
      window)
    packet))

(define (exec-request) : buf.ByteBuf
  (text (wire.push-byte (text (head 98 7) "exec") 1) "git-upload-pack 'repo'"))

(define (env-request) : buf.ByteBuf
  (text
    (text (wire.push-byte (text (head 98 7) "env") 1) "GIT_PROTOCOL")
    "version=2"))

(define (nothing-else! [message : String]) : unit
  (test.assert-i64-eq tx.sink-pos tx.sink-len message))

; Read the whole terminal prefix of one stream.
(define (drained [r : (&mut sess.Result)] [stream : sess.Stream]) : buf.ByteBuf
  (let
    [out (buf.new)]
    [scratch (buf.from-array (__tl_make-array u8 64))]
    (while true
      (let
        [read
          (sess.take-prefix!
            r
            (match stream
              [(Stdout) (sess.Stdout)]
              [(Stderr) (sess.Stderr)])
            (buf.as-mut-bytes (&mut scratch)))]
        (when (= read.count 0) (return out))
        (set!
          out
          (buf.append-bytes
            out
            (buf.bytes-slice-view (buf.as-bytes (& scratch)) 0 read.count)))))
    out))

(define (same-text! [got : (& buf.ByteBuf)] [want : String] [message : String]) : unit
  (ux.same! (buf.as-bytes got) (buf.str-as-bytes (& want)) message))

(define (reason-code [r : (& sess.Reason)]) : i64
  (match r
    [(Complete) 0]
    [(OpenRefused code _ _) (+ 100 code)]
    [(EnvRefused) 2]
    [(ExecRefused) 3]
    [(Cancelled) 4]
    [(Disconnected) 5]
    [(TimedOut _) 6]
    [(ProtocolError) 7]
    [_ 9]))

; Open, optional env, exec accepted; returns the running exec.
(define (running [p : (&mut tx.Peer)] [env : bool]) : ex.Exec
  (run-exec
    p
    (begin-exec
      p
      (if env
        (sess.SetEnv "GIT_PROTOCOL" "version=2")
        (sess.NoEnv))
      (limits 4096 1000))
    env))

; Open the channel, set the optional environment and run the exec request.
(define (run-exec [p : (&mut tx.Peer)] [x : ex.Exec] [env : bool]) : ex.Exec
  (set! x (expect x 0 1 0 "open written"))
  (client! p (open-hex 4096 1000) "CHANNEL_OPEN is the first connection packet")
  (send! p (confirm 65536 512))
  (tx.release!)
  (when
    env
    (set! x (expect x 0 1 0 "env written"))
    (client! p (env-request) "env request")
    (send! p (head 99 0))
    (tx.release!))
  (set! x (expect x 0 1 0 "exec written"))
  (client! p (exec-request) "exec request")
  (send! p (head 99 0))
  (tx.release!)
  (expect x 0 1 0 "exec accepted"))

; Full path under the given read split: env, exec, stdout, stderr,
; exit-status 0, EOF and CLOSE, then one reciprocal CLOSE and one teardown.
(define (check-full [r : i64]) : unit
  (tx.reset! r 4096)
  (let
    [p (tx.new-peer)]
    [x (running (&mut p) true)]
    [input "hello"]
    (test.assert-true
      (ex.write-stdin! (&mut x) (buf.str-as-bytes (& input)))
      "stdin queued")
    (test.assert-true (ex.end-stdin! (&mut x)) "stdin ended")
    (test.assert-false (ex.end-stdin! (&mut x)) "stdin ends once")
    (set! x (expect x 0 1 0 "stdin written"))
    (client! (&mut p) (text (head 94 7) "hello") "stdin data")
    (client! (&mut p) (head 96 7) "stdin EOF")
    (tx.peer-send! (&mut p) (ux.global-hex))
    (send!
      (&mut p)
      (wire.push-byte (text (head 98 0) "keepalive@openssh.com") 1))
    (send! (&mut p) (data "out"))
    (send! (&mut p) (stderr "err"))
    (send! (&mut p) (exit-status 0))
    (send! (&mut p) (head 96 0))
    (send! (&mut p) (head 97 0))
    (tx.release!)
    (set! x (to-end x 0 1 "finished"))
    (client! (&mut p) (wire.push-byte (buf.new) 82) "global request refused")
    (client! (&mut p) (head 100 7) "unknown channel request refused")
    (client! (&mut p) (head 97 7) "one reciprocal CLOSE")
    (nothing-else! "no other client packet")
    (test.assert-i64-eq tx.closes 0 "open until finish")
    (let
      [o (outcome x)]
      (test.assert-i64-eq tx.closes 1 "closed once")
      (test.assert-i64-eq (reason-code (& o.result.reason)) 0 "complete")
      (test.assert-true
        (match (& o.result.exit)
          [(Status 0) true]
          [_ false])
        "exit-status 0")
      (test.assert-true
        (match (& o.cause)
          [(Clean) true]
          [_ false])
        "clean")
      (test.assert-true o.result.flags.peer-eof "peer EOF")
      (let
        [out (drained (&mut o.result) (sess.Stdout))]
        [err (drained (&mut o.result) (sess.Stderr))]
        (same-text! (& out) "out" "stdout")
        (same-text! (& err) "err" "stderr")))
    (tx.close-peer p)))

; A full uint32 exit status, and an exit signal with its core flag.
(define (check-exits) : unit
  (for [signal (iterator.range 0 2)]
    (tx.reset! 4096 4096)
    (let
      [p (tx.new-peer)]
      [x (running (&mut p) false)]
      (send!
        (&mut p)
        (if (= signal 0)
          (exit-status 4294967295)
          (exit-signal)))
      (send! (&mut p) (head 97 0))
      (tx.release!)
      (set! x (to-end x 0 1 "finished"))
      (client! (&mut p) (head 97 7) "reciprocal CLOSE")
      (let
        [o (outcome x)]
        (test.assert-i64-eq (reason-code (& o.result.reason)) 0 "complete")
        (test.assert-true
          (match (& o.result.exit)
            [(Status code) (and (= signal 0) (= code 4294967295))]
            [(Signal name core message _)
              (and
                (= signal 1)
                core
                (string.eq name "KILL")
                (string.eq message "killed"))]
            [_ false])
          "exit record")
        (test.assert-i64-eq tx.closes 1 "closed once"))
      (tx.close-peer p))))

; CHANNEL_OPEN_FAILURE ends without a CLOSE; a refused exec sends one CLOSE.
(define (check-refusals) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [x (begin-exec (&mut p) (sess.NoEnv) (limits 4096 1000))]
    (set! x (expect x 0 1 0 "open written"))
    (client! (&mut p) (open-hex 4096 1000) "open")
    (send! (&mut p) (text (text (wire.push-uint32 (head 92 0) 1) "nope") ""))
    (tx.release!)
    (set! x (to-end x 0 1 "refused"))
    (nothing-else! "no CLOSE for a refused open")
    (let
      [o (outcome x)]
      (test.assert-true
        (match (& o.result.reason)
          [(OpenRefused 1 description _) (string.eq description "nope")]
          [_ false])
        "open failure reason and description")
      (test.assert-true
        (match (& o.result.exit)
          [(MissingExit) true]
          [_ false])
        "no exit")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p))
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [x (begin-exec (&mut p) (sess.NoEnv) (limits 4096 1000))]
    (set! x (expect x 0 1 0 "open written"))
    (client! (&mut p) (open-hex 4096 1000) "open")
    (send! (&mut p) (confirm 65536 512))
    (tx.release!)
    (set! x (expect x 0 1 0 "exec written"))
    (client! (&mut p) (exec-request) "exec")
    (send! (&mut p) (head 100 0))
    (tx.release!)
    (set! x (expect x 0 1 0 "close written"))
    (client! (&mut p) (head 97 7) "one CLOSE after the refusal")
    (send! (&mut p) (head 97 0))
    (tx.release!)
    (set! x (to-end x 0 1 "finished"))
    (nothing-else! "no second CLOSE")
    (let
      [o (outcome x)]
      (test.assert-i64-eq (reason-code (& o.result.reason)) 3 "exec refused")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p)))

(define (pattern [offset : i64] [n : i64]) : buf.ByteBuf
  (let
    [b (buf.with-capacity n)]
    (for [i (iterator.range 0 n)]
      (set! b (buf.push b (cast (% (+ offset i) 251) : u8))))
    b))

; 24 KiB of stdout through a 4 KiB window. The peer sends only within the
; credit it was given; output is consumed in 1 KiB acknowledgements and the
; queued bytes never exceed the window.
(define (check-large) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [x (running (&mut p) false)]
    [total : i64 24576]
    [sent : i64 0]
    [credit : i64 4096]
    [received : i64 0]
    [adjusts : i64 0]
    [scratch (buf.from-array (__tl_make-array u8 1024))]
    (while (< received total)
      (while (and (< sent total) (> credit 0))
        (let
          [n (math-min (math-min 1000 credit) (- total sent))]
          (let
            [chunk (pattern sent n)]
            (send! (&mut p) (data-bytes (& chunk))))
          (set! sent (+ sent n))
          (set! credit (- credit n))))
      (tx.release!)
      (let
        [quiet : bool false]
        (while (not quiet)
          (let
            [s (drive x 0 1)]
            (set! quiet (= (event-code (& s.event)) 0))
            (set! x s.exec))
          (test.assert-true
            (<= (ex.flow (& x)).stdout-count 4096)
            "queue within the window")
          (while true
            (let
              [read
                (ex.peek (& x) (sess.Stdout) (buf.as-mut-bytes (&mut scratch)))]
              (when (= read.count 0) (break))
              (set! quiet false)
              (test.assert-i64-eq read.sequence received "receive offset")
              (let
                [want (pattern received read.count)]
                (ux.same!
                  (buf.bytes-slice-view (buf.as-bytes (& scratch)) 0 read.count)
                  (buf.as-bytes (& want))
                  "stdout bytes in order"))
              (test.assert-true
                (ex.consume! (&mut x) (sess.Stdout) (& read) read.count)
                "acknowledged")
              (set! received (+ received read.count))))))
      (while (< tx.sink-pos tx.sink-len)
        (let
          [b (tx.client-sealed (&mut p))]
          (test.assert-i64-eq (tx.first-byte (& b)) 93 "WINDOW_ADJUST")
          (test.assert-i64-eq
            (wire.read-be (buf.as-bytes (& b)) 1 4)
            7
            "peer channel")
          (set! credit (+ credit (wire.read-be (buf.as-bytes (& b)) 5 4)))
          (set! adjusts (+ adjusts 1)))))
    (test.assert-true (>= adjusts 6) "several window adjustments")
    (send! (&mut p) (exit-status 0))
    (send! (&mut p) (head 97 0))
    (tx.release!)
    (set! x (to-end x 0 1 "finished"))
    (client! (&mut p) (head 97 7) "reciprocal CLOSE")
    (let
      [o (outcome x)]
      (test.assert-i64-eq (reason-code (& o.result.reason)) 0 "complete")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p)))

(define (math-min [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

; USERAUTH_SUCCESS, CHANNEL_OPEN_CONFIRMATION and data in one read: every
; successor reaches the engine once, in order, after the open is queued.
(define (check-coalesced [r : i64]) : unit
  (tx.reset! r 4096)
  (let
    [p (tx.new-peer)]
    [c (signed-in (&mut p))]
    (tx.peer-send! (&mut p) (ux.success-hex))
    (send! (&mut p) (confirm 65536 512))
    (send! (&mut p) (data "early"))
    (tx.release!)
    (let
      [cmd "git-upload-pack 'repo'"]
      [x
        (started
          (ex.start
            (connected c)
            (limits 4096 1000)
            (sess.NoEnv)
            (buf.str-as-bytes (& cmd))
            1))]
      (set! x (settle x 0 1))
      (client! (&mut p) (open-hex 4096 1000) "open first")
      (client! (&mut p) (exec-request) "exec after the queued confirmation")
      (nothing-else! "no SERVICE_REQUEST")
      (send! (&mut p) (head 99 0))
      (send! (&mut p) (data "late"))
      (send! (&mut p) (head 97 0))
      (tx.release!)
      (set! x (to-end x 0 1 "finished"))
      (client! (&mut p) (head 97 7) "reciprocal CLOSE")
      (let
        [o (outcome x)]
        [out (drained (&mut o.result) (sess.Stdout))]
        (test.assert-i64-eq (reason-code (& o.result.reason)) 0 "complete")
        (test.assert-true
          (match (& o.result.exit)
            [(MissingExit) true]
            [_ false])
          "a peer without exit-status reports none")
        (same-text! (& out) "earlylate" "coalesced data once, in order")
        (test.assert-i64-eq tx.closes 1 "closed once")))
    (tx.close-peer p)))

; A peer rekey between two data packets keeps the channel state.
(define (check-rekey) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [x (running (&mut p) false)]
    (send! (&mut p) (data "a"))
    (let
      [offer (pt.ordinary false)]
      (tx.peer-send-bytes! (&mut p) (buf.as-bytes (& offer))))
    (tx.peer-send! (&mut p) (tx.reply-hex))
    (tx.peer-send! (&mut p) "15")
    (set! p (tx.peer-rekey-seal p 1))
    (send! (&mut p) (data "b"))
    (tx.release!)
    (set! x (settle x 1 1))
    (test.assert-i64-eq
      (tx.first-byte (& (tx.client-sealed (&mut p))))
      20
      "client KEXINIT")
    (test.assert-i64-eq
      (tx.first-byte (& (tx.client-sealed (&mut p))))
      30
      "client init")
    (test.assert-i64-eq
      (tx.first-byte (& (tx.client-sealed (&mut p))))
      21
      "client NEWKEYS")
    (set! p (tx.peer-rekey-open p 1))
    (send! (&mut p) (exit-status 0))
    (send! (&mut p) (head 96 0))
    (send! (&mut p) (head 97 0))
    (tx.release!)
    (set! x (to-end x 1 1 "finished"))
    (client! (&mut p) (head 97 7) "CLOSE under the new key")
    (let
      [o (outcome x)]
      [out (drained (&mut o.result) (sess.Stdout))]
      (same-text! (& out) "ab" "stdout across the rekey")
      (test.assert-i64-eq (reason-code (& o.result.reason)) 0 "complete")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p)))

; Cancellation sends EOF and one CLOSE, then ends on the peer's CLOSE or at
; the close time. A transport disconnect ends at once without a CLOSE.
(define (check-cancel [mode : i64]) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [x (running (&mut p) false)]
    (if (= mode 2)
      (begin
        (tx.peer-send! (&mut p) "01000000020000000362796500000000")
        (tx.release!))
      (begin
        (ex.cancel! (&mut x))
        (ex.cancel! (&mut x))
        (set! x (expect x 0 1 0 "cancel written"))
        (client! (&mut p) (head 96 7) "EOF")
        (client! (&mut p) (head 97 7) "one CLOSE")
        (nothing-else! "repeated cancel sends nothing")))
    (if (= mode 0)
      (begin
        (send! (&mut p) (head 97 0))
        (tx.release!)
        (set! x (to-end x 0 2 "finished on the peer CLOSE")))
      (set! x (to-end x 0 20 "finished")))
    (nothing-else! "no second CLOSE")
    (let
      [o (outcome x)]
      (test.assert-i64-eq
        (reason-code (& o.result.reason))
        (match mode
          [0 4]
          [1 6]
          [_ 5])
        "terminal reason")
      (test.assert-true
        (match (& o.cause)
          [(Clean) (!= mode 2)]
          [(TransportFailed (PeerDisconnected 2)) (= mode 2)]
          [_ false])
        "cause")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p)))

; An undecodable connection packet ends the exec without further sends.
(define (check-malformed) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [x (running (&mut p) false)]
    (send! (&mut p) (text (wire.push-uint32 (head 95 0) 2) "x"))
    (tx.release!)
    (set! x (to-end x 0 1 "finished"))
    (nothing-else! "no CLOSE after a malformed packet")
    (let
      [o (outcome x)]
      (test.assert-i64-eq (reason-code (& o.result.reason)) 5 "disconnected")
      (test.assert-true
        (match (& o.cause)
          [(MalformedPeer) true]
          [_ false])
        "malformed cause")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p)))

; Progress once while the peer stops reading. Idle never reports a free
; writer while sends are held.
(define (step-stalled [x : ex.Exec] [now : i64]) : ex.Exec
  (let
    [s (ex.progress x now)]
    [u s.exec]
    (match s.event
      [(Idle _ w)
        (test.assert-true
          (or w (= (ex.held-sends (& u)) 0))
          "held sends report a blocked writer")]
      [(Finished) (test.assert-true false "still running while stalled")]
      [_ unit])
    u))

; Upload stdin with the writer stalled until a send is held. Returns the
; exec and the number of stdin bytes accepted, all from pattern offset 0.
(define (fill-stalled [x : ex.Exec]) : (Tuple ex.Exec i64)
  (let
    [n : i64 0]
    [uploaded : i64 0]
    (tx.stall-writes! true)
    (while (= (ex.held-sends (& x)) 0)
      (set! n (+ n 1))
      (test.assert-true (< n 1000) "backpressure reached")
      (let
        [chunk (pattern uploaded 1024)]
        (when
          (ex.write-stdin! (&mut x) (buf.as-bytes (& chunk)))
          (set! uploaded (+ uploaded 1024))))
      (set! x (step-stalled x 1)))
    (set! x (step-stalled x 1))
    (test.assert-true (> (ex.held-sends (& x)) 0) "still held while stalled")
    (tuple x uploaded)))

; Collect the client's stdin data packets up to the first other packet,
; which is returned as the terminator.
(define (client-stdin [p : (&mut tx.Peer)] [out : (&mut buf.ByteBuf)]) : i64
  (while (< tx.sink-pos tx.sink-len)
    (let
      [b (tx.client-sealed p)]
      [kind (tx.first-byte (& b))]
      (test.assert-i64-eq
        (wire.read-be (buf.as-bytes (& b)) 1 4)
        7
        "peer channel")
      (when (!= kind 94) (return kind))
      (set!
        (deref out)
        (buf.append-bytes
          (replace! (deref out) (buf.new))
          (buf.bytes-slice-view (buf.as-bytes (& b)) 9 (- (buf.len (& b)) 9))))))
  0)

; Bulk stdin while the writer refuses writes: sends are held under transport
; backpressure and drain in order once writes resume, with no other input.
(define (check-stalled-upload) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [filled (fill-stalled (running (&mut p) false))]
    [x (tuple-ref filled 0)]
    [uploaded (tuple-ref filled 1)]
    [n : i64 0]
    [got (buf.new)]
    (tx.stall-writes! false)
    (while (or (> (ex.held-sends (& x)) 0) (> (ex.flow (& x)).stdin-count 0))
      (set! n (+ n 1))
      (test.assert-true (< n 100) "recovers by progress alone")
      (set! x (step-stalled x 1)))
    (test.assert-true (ex.end-stdin! (&mut x)) "stdin ended")
    (set! x (expect x 0 1 0 "drained"))
    (test.assert-i64-eq
      (client-stdin (&mut p) (&mut got))
      96
      "EOF after the data")
    (nothing-else! "nothing after EOF")
    (let
      [want (pattern 0 uploaded)]
      (ux.same!
        (buf.as-bytes (& got))
        (buf.as-bytes (& want))
        "stdin once, in order"))
    (send! (&mut p) (exit-status 0))
    (send! (&mut p) (head 97 0))
    (tx.release!)
    (set! x (to-end x 0 1 "finished"))
    (client! (&mut p) (head 97 7) "one CLOSE")
    (let
      [o (outcome x)]
      (test.assert-i64-eq (reason-code (& o.result.reason)) 0 "complete")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p)))

; A peer that stops reading cannot hold off cancellation or deadlines.
; Mode 0 cancels and resumes writing: the held data, EOF and one CLOSE drain
; in order. Mode 1 cancels and stays stalled until the close time; mode 2
; never cancels and reaches the overall deadline.
(define (check-stalled-peer [mode : i64]) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [filled (fill-stalled (running (&mut p) false))]
    [x (tuple-ref filled 0)]
    [held (ex.held-sends (& x))]
    [got (buf.new)]
    (when
      (< mode 2)
      (ex.cancel! (&mut x))
      (test.assert-i64-eq (ex.held-sends (& x)) (+ held 2) "EOF and CLOSE held"))
    (match mode
      [0
        (tx.stall-writes! false)
        (set! x (expect x 0 2 0 "held sends drained"))
        (test.assert-i64-eq
          (client-stdin (&mut p) (&mut got))
          96
          "EOF after the data")
        (client! (&mut p) (head 97 7) "one CLOSE")
        (nothing-else! "nothing after CLOSE")
        (send! (&mut p) (head 97 0))
        (tx.release!)
        (set! x (to-end x 0 3 "finished"))]
      [1
        (set! x (step-stalled x 5))
        (set! x (step-stalled x 12))
        (set! x (to-end x 0 30 "finished at the flush deadline"))]
      [_
        (set! x (step-stalled x 999999))
        (set! x (step-stalled x 1000000))
        (set! x (to-end x 0 1000020 "finished at the flush deadline"))])
    (let
      [o (outcome x)]
      (test.assert-i64-eq
        (reason-code (& o.result.reason))
        (match mode
          [0 4]
          [_ 6])
        "terminal reason")
      (test.assert-true
        (match (& o.cause)
          [(Clean) true]
          [_ false])
        "clean")
      (test.assert-i64-eq tx.closes 1 "closed once"))
    (tx.close-peer p)))

; Limits that do not fit the transport's payload bound are refused before
; any send, and the transport is closed once.
(define (check-limits) : unit
  (tx.reset! 4096 4096)
  (let
    [p (tx.new-peer)]
    [c (signed-in (&mut p))]
    (tx.peer-send! (&mut p) (ux.success-hex))
    (tx.release!)
    (let
      [cmd "true"]
      (match (ex.start
        (connected c)
        (limits 4096 1007)
        (sess.NoEnv)
        (buf.str-as-bytes (& cmd))
        1)
        [(Started x)
          (ex.close x)
          (test.assert-true false "oversized packet refused")]
        [(InvalidConfiguration) unit]))
    (nothing-else! "nothing sent")
    (test.assert-i64-eq tx.closes 1 "closed once")
    (tx.close-peer p)))

(define (main) : i64
  (check-full 1)
  (check-full 7)
  (check-full 4096)
  (check-exits)
  (check-refusals)
  (check-large)
  (check-coalesced 1)
  (check-coalesced 13)
  (check-coalesced 4096)
  (check-rekey)
  (check-cancel 0)
  (check-cancel 1)
  (check-cancel 2)
  (check-malformed)
  (check-stalled-upload)
  (check-stalled-peer 0)
  (check-stalled-peer 1)
  (check-stalled-peer 2)
  (check-limits)
  42)