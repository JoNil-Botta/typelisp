;; git_ssh_transport_core.tl - The #7074 Git fetch session over one SSH exec
;; channel (#7080).
;;
;; One fetch is one `git-upload-pack` process on one session channel of an
;; authenticated connection: an `env GIT_PROTOCOL=version=2` request, then one
;; `exec` request carrying exactly the opaque command of #7228's
;; `GitSshUploadPackRequest`. Channel stdout feeds the session; the first
;; validated advertisement, never the env reply, selects protocol v2 or the
;; session's v0/v1 subset. Requests go to channel stdin and the fetch request
;; is followed by channel EOF. A fetch succeeds only when the session reports
;; its complete pack, the channel closed in order and the remote reported
;; `exit-status 0`.
;;
;; A refused env request is not a failure: the `stdlib.ssh_exec` engine sends
;; the exec request on the same channel, and a server that ignored
;; `GIT_PROTOCOL` advertises v0/v1. No failure retries, reconnects or
;; downgrades.
;;
;; The adapter performs no I/O of its own: the caller drives `git-ssh-step` on
;; readiness and answers key re-exchange steps. Stdout reads allocate on every
;; step, so callers run the step loop in a scratch region. SSH stderr is drained into a
;; separate bounded buffer and reported, sanitized, only with a failure.
;; Errors carry no endpoint, command or credential byte; remote text (`ERR`,
;; exit-signal name, stderr) is sanitized and bounded.
(import stdlib.byte_buf as buf)
(import stdlib.byte_buf_core as buf_core)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_exec as ex)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_key_login as key_login)
(import (key_login.login
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  git_ssh_transport_core.key_login) as keys)
(import stdlib.ssh_session as sess)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)
(import git_object_core as git_object)
(import git_pkt_line_core as pkt)
(import git_protocol_core as proto)
(import git_ssh_remote_core as remote)

;; --- errors ------------------------------------------------------------------
;: Every failure. Only `GitSshRemoteFailed` and `GitSshExitSignal` carry remote
;: text, sanitized and bounded.
(defenum GitSshError
  (GitSshInvalidLimits)
  (GitSshInvalidRequest)
  (GitSshStartRefused)
  (GitSshOpenRefused i64)
  (GitSshExecRefused)
  (GitSshChannelProtocol)
  (GitSshDisconnected)
  (GitSshTimedOut)
  (GitSshCancelled)
  (GitSshResourceLimit)
  (GitSshMalformedAdvertisement pkt.GitProtocolError)
  (GitSshProtocol pkt.GitProtocolError)
  (GitSshRemoteFailed String)
  (GitSshExitStatus i64)
  (GitSshExitSignal String)
  (GitSshMissingExitStatus))

;; --- limits ------------------------------------------------------------------
;: `channel` configures the exec engine (its receive-payload, send-payload and
;: transport-queued stay zero). `read-bytes` sizes one stdout or stderr read;
;: stderr past `max-stderr-bytes` is drained and dropped.
(defstruct GitSshLimits
  (channel sess.Limits)
  (read-bytes i64)
  (max-stderr-bytes i64))

(define (git-ssh-limits-valid? [limits : (& limits GitSshLimits)]) : bool
  (and
    (> limits.read-bytes 0)
    (<= limits.read-bytes 1048576)
    (>= limits.max-stderr-bytes 0)
    (<= limits.max-stderr-bytes 65536)))

;; --- transport ---------------------------------------------------------------
;: How a finished channel ended, before the session's verdict is applied.
(defenum GitSshEnd
  (GitSshEndOk)
  (GitSshEndExit GitSshError)
  (GitSshEndMissing)
  (GitSshEndFailed GitSshError))

;: The exec owner: running, or finished with its unread output.
(defenum GitSshStage
  (:cleanup git-ssh-drop-stage)
  (GitSshLive ex.Exec (:owned))
  (GitSshDone sess.Result))

;: Everything but the exec owner. `stdin` holds planned request bytes from
;: `stdin-at` on; `drain` says the session may hold events not yet taken;
;: `prefix` holds the first stdout bytes until the service header is ruled out.
;: `stop` is the caller's cancellation or timeout, `fault` the first Git
;: failure; either cancels a live channel.
(defstruct GitSshState
  (command String)
  (session proto.GitSession)
  (limits GitSshLimits)
  (scratch buf.ByteBuf)
  (stderr buf_core.ByteBufBuilder)
  (stdin String)
  (stdin-at i64)
  (end-after bool)
  (eof-sent bool)
  (drain bool)
  (complete bool)
  (input-ended bool)
  (stopped bool)
  (stop GitSshError)
  (faulted bool)
  (fault GitSshError)
  (fault-before-end bool)
  (cancel-sent bool)
  (prefix String)
  (end GitSshEnd))

;: One fetch. Dropping it closes its connection.
(defstruct GitSshTransport
  (:cleanup git-ssh-abandon)
  (state GitSshState (:opaque))
  (stage GitSshStage (:opaque) (:owned)))

;: The caller's input to one step.
(defenum GitSshControl
  (GitSshContinue)
  (GitSshCancel)
  (GitSshTimeout))

;: Step again at once (`Advance`), wait for transport readiness (`Wait`:
;: readable interest, writer blocked), answer a key re-exchange step through
;: `git-ssh-kex-*`, supply wants with `git-ssh-want` after the listed `Refs`,
;: take one session event, or finish.
(defenum GitSshStep
  (:cleanup git-ssh-drop-step)
  (GitSshAdvance GitSshTransport (:owned))
  (GitSshWait bool bool GitSshTransport (:owned))
  (GitSshNeedKexInit GitSshTransport (:owned))
  (GitSshNeedKexReply GitSshTransport (:owned))
  (GitSshPack String GitSshTransport (:owned))
  (GitSshProgress String GitSshTransport (:owned))
  (GitSshShallow git_object.GitObjectId GitSshTransport (:owned))
  (GitSshRefs (__tl_dyn-array proto.GitLsRef) GitSshTransport (:owned))
  (GitSshNeedWants GitSshTransport (:owned))
  (GitSshComplete proto.GitFetchFacts)
  (GitSshFailed GitSshError String))

(define git-ssh-protocol-name : String
  "GIT_PROTOCOL")
(define git-ssh-protocol-value : String
  "version=2")

(define (git-ssh-advance [state : GitSshState] [stage : GitSshStage]) : GitSshStep
  (GitSshAdvance (GitSshTransport state stage)))

;: The sanitized, bounded stderr gathered so far.
(define (git-ssh-stderr-text [state : (& state GitSshState)]) : String
  (pkt.git-pkt-sanitize-text
    (& (buf_core.byte-buf-builder-to-string (& state.stderr)))
    state.limits.max-stderr-bytes))

(define (git-ssh-fail [state : GitSshState] [error : GitSshError]) : GitSshStep
  (let
    [text : String (git-ssh-stderr-text (& state))]
    (GitSshFailed error text)))

;: Start one exec of `request`'s command on the authenticated `conn` with the
;: v2 env request. A request whose command is not the one #7228 derives for its
;: remote, or invalid limits, closes the connection.
(define (git-ssh-start
  [conn : ua.Connection]
  [request : remote.GitSshUploadPackRequest]
  [session : proto.GitSession]
  [limits : GitSshLimits]
  [now : i64]) : GitSshStep
  (unless
    (git-ssh-limits-valid? (& limits))
    (ua.close-connection conn)
    (return (GitSshFailed (GitSshInvalidLimits) "")))
  (unless
    (match (remote.git-ssh-upload-pack-command (& request.remote))
      [(Ok command) (string.eq (& command) (& request.command))]
      [(Err _) false])
    (ua.close-connection conn)
    (return (GitSshFailed (GitSshInvalidRequest) "")))
  (let
    [read-bytes : i64 limits.read-bytes]
    [state : GitSshState
      (GitSshState
        request.command
        session
        limits
        (buf.from-array (__tl_make-array u8 read-bytes))
        (buf_core.byte-buf-builder-new)
        ""
        0
        false
        false
        false
        false
        false
        false
        (GitSshCancelled)
        false
        (GitSshCancelled)
        false
        false
        ""
        (GitSshEndOk))]
    (git-ssh-open
      state
      conn
      (sess.SetEnv
        (string.copy (& git-ssh-protocol-name))
        (string.copy (& git-ssh-protocol-value)))
      now)))

(define (git-ssh-open
  [state : GitSshState]
  [conn : ua.Connection]
  [env : sess.Environment]
  [now : i64]) : GitSshStep
  (match (ex.start
    conn
    (sess.Limits
      state.limits.channel.window
      state.limits.channel.max-packet
      state.limits.channel.stdout-cap
      state.limits.channel.stderr-cap
      state.limits.channel.total-cap
      state.limits.channel.transport-queued
      state.limits.channel.receive-payload
      state.limits.channel.send-payload
      state.limits.channel.stdin-cap
      state.limits.channel.chunk
      state.limits.channel.adjust-threshold
      state.limits.channel.byte-budget
      state.limits.channel.event-budget
      state.limits.channel.metadata-cap
      state.limits.channel.phase-time
      state.limits.channel.close-time
      state.limits.channel.overall-deadline)
    env
    (buf.str-as-bytes (& state.command))
    now)
    [(Started x) (git-ssh-advance state (GitSshLive x))]
    [(InvalidConfiguration) (git-ssh-fail state (GitSshStartRefused))]))

;: Give an ls-refs session the wants `GitSshNeedWants` asked for.
(define (git-ssh-want
  [transport : GitSshTransport]
  [wants : (__tl_dyn-array String)]) : GitSshStep
  (let
    [state : GitSshState transport.state]
    [stage : GitSshStage transport.stage]
    (proto.git-session-want! (&mut state.session) wants)
    (set! state.drain true)
    (git-ssh-advance state stage)))

;: Supply the exact KEX_ECDH_INIT payload owed after `GitSshNeedKexInit`. A
;: refused payload rejects the exchange; the next step reports the failure.
(define (git-ssh-kex-init [transport : GitSshTransport] [payload : (& bytes)]) : GitSshTransport
  (let
    [state : GitSshState transport.state]
    [stage : GitSshStage transport.stage]
    (match stage
      [(GitSshLive x)
        (if (ex.kex-init! (&mut x) payload)
          (GitSshTransport state (GitSshLive x))
          (GitSshTransport state (GitSshLive (ex.kex-reject x))))]
      [(GitSshDone result) (GitSshTransport state (GitSshDone result))])))

;: Supply the verified exchange output owed after `GitSshNeedKexReply`.
(define (git-ssh-kex-keys [transport : GitSshTransport] [keys : tr.KexKeys]) : GitSshTransport
  (let
    [state : GitSshState transport.state]
    [stage : GitSshStage transport.stage]
    (match stage
      [(GitSshLive x) (GitSshTransport state (GitSshLive (ex.kex-keys x keys)))]
      [(GitSshDone result)
        (tr.close-kex-keys keys)
        (GitSshTransport state (GitSshDone result))])))

;: Refuse the exchange; the next step reports the disconnect.
(define (git-ssh-kex-reject [transport : GitSshTransport]) : GitSshTransport
  (let
    [state : GitSshState transport.state]
    [stage : GitSshStage transport.stage]
    (match stage
      [(GitSshLive x) (GitSshTransport state (GitSshLive (ex.kex-reject x)))]
      [(GitSshDone result) (GitSshTransport state (GitSshDone result))])))

;: Whether the exchange step can read the live transport.
(define (git-ssh-live? [transport : (& GitSshTransport)]) : bool
  (match (& transport.stage)
    [(GitSshLive _) true]
    [_ false]))

;: The fetch's session, for its validated advertisement and planned facts.
(define (git-ssh-session [transport : (& GitSshTransport)]) : (&
    proto.GitSession)
  (& transport.state.session))

;: Read-only view of the live transport, for the exchange step. Only valid
;: while `git-ssh-live?`.
(define (git-ssh-exchange-transport [transport : (& GitSshTransport)]) : (&
    tr.Transport)
  (match (& transport.stage)
    [(GitSshLive x) (ex.transport x)]
    [_ (io.panic "git-ssh-exchange-transport: no live exec")]))

;; --- channel end -------------------------------------------------------------
(define (git-ssh-signal-name [name : (& name str)]) : String
  (pkt.git-pkt-sanitize-text name 64))

;: Map the engine's terminal reason, exit record and adapter cause.
(define (git-ssh-end
  [result : (& result sess.Result)]
  [cause : (& cause ex.Cause)]) : GitSshEnd
  (match cause
    [(Clean) unit]
    [(MalformedPeer) (return (GitSshEndFailed (GitSshChannelProtocol)))]
    [_ (return (GitSshEndFailed (GitSshDisconnected)))])
  (match (& result.reason)
    [(Complete)
      (if result.flags.accepted
        (match (& result.exit)
          [(Status code)
            (if (= code 0)
              (GitSshEndOk)
              (GitSshEndExit (GitSshExitStatus code)))]
          [(Signal name _ _ _)
            (GitSshEndExit (GitSshExitSignal (git-ssh-signal-name name)))]
          [(MissingExit) (GitSshEndMissing)])
        (GitSshEndFailed (GitSshChannelProtocol)))]
    [(OpenRefused code _ _) (GitSshEndFailed (GitSshOpenRefused code))]
    [(ExecRefused) (GitSshEndFailed (GitSshExecRefused))]
    [(Cancelled) (GitSshEndFailed (GitSshCancelled))]
    [(Disconnected) (GitSshEndFailed (GitSshDisconnected))]
    [(TimedOut _) (GitSshEndFailed (GitSshTimedOut))]
    [(ResourceLimit) (GitSshEndFailed (GitSshResourceLimit))]
    [_ (GitSshEndFailed (GitSshChannelProtocol))]))

;; --- session -----------------------------------------------------------------
;: A failure while the first advertisement is open is a malformed
;: advertisement, unless planning the request refused it.
(define (git-ssh-git-error [phase : i64] [error : pkt.GitProtocolError]) : GitSshError
  (let
    [request : bool
      (match (& error)
        [(InvalidRefPrefix) true]
        [(InvalidWant) true]
        [(DuplicateWant) true]
        [(WantNotAdvertised) true]
        [(UnsupportedLegacyCapability) true]
        [_ false])]
    (if (and
      (not request)
      (or
        (= phase proto.git-session-phase-start)
        (= phase proto.git-session-phase-service-flush)
        (= phase proto.git-session-phase-advertisement)))
      (GitSshMalformedAdvertisement error)
      (GitSshProtocol error))))

;: Record the first Git failure. A live channel is cancelled at the next step.
(define (git-ssh-fault!
  [state : (&mut state GitSshState)]
  [error : GitSshError]) : unit
  (unless state.faulted (set! state.faulted true) (set! state.fault error))
  (set! state.drain false))

;: Server output buffered past a request boundary was sent before the request.
(define (git-ssh-early-output? [state : (& state GitSshState)]) : bool
  (> (pkt.git-pkt-reader-available (& state.session.reader)) 0))

;: Take the next buffered session event.
(define (git-ssh-drain [state : GitSshState] [stage : GitSshStage]) : GitSshStep
  (let
    [phase : i64 state.session.phase]
    (match (proto.git-session-step! (&mut state.session))
      [(NeedInput)
        (set! state.drain false)
        (git-ssh-advance state stage)]
      [(Send request)
        (if (git-ssh-early-output? (& state))
          (git-ssh-fault! (&mut state) (GitSshProtocol (TrailingBytes)))
          (begin
            (set!
              state.stdin
              (string.substring
                (& state.stdin)
                state.stdin-at
                (- (string.string-length (& state.stdin)) state.stdin-at)))
            (set! state.stdin-at 0)
            (set!
              state.stdin
              (str_cat.str-cat (string.copy (& state.stdin)) request))
            (when
              (= state.session.phase proto.git-session-phase-response)
              (set! state.end-after true))))
        (git-ssh-advance state stage)]
      [(PackBytes bytes) (GitSshPack bytes (GitSshTransport state stage))]
      [(Progress text) (GitSshProgress text (GitSshTransport state stage))]
      [(Shallow id) (GitSshShallow id (GitSshTransport state stage))]
      [(Refs refs)
        (if (git-ssh-early-output? (& state))
          (begin
            (git-ssh-fault! (&mut state) (GitSshProtocol (TrailingBytes)))
            (git-ssh-advance state stage))
          (GitSshRefs refs (GitSshTransport state stage)))]
      [(NeedWants) (GitSshNeedWants (GitSshTransport state stage))]
      [(Complete _)
        (set! state.complete true)
        (set! state.drain false)
        (git-ssh-advance state stage)]
      [(RemoteFailed text)
        (git-ssh-fault! (&mut state) (GitSshRemoteFailed text))
        (git-ssh-advance state stage)]
      [(Failed error)
        (git-ssh-fault! (&mut state) (git-ssh-git-error phase error))
        (git-ssh-advance state stage)])))

;: The smart-HTTP `# service=git-upload-pack` header the session accepts
;: never starts SSH upload-pack output: its first packet holds at least these
;: 29 bytes.
(define git-ssh-header-bytes : i64
  29)

(define (git-ssh-service-header? [prefix : (& prefix str)]) : bool
  (let
    [text : String (string.substring prefix 4 25)]
    (string.eq (& text) "# service=git-upload-pack")))

;: Feed one chunk of upload-pack output to the session, unless its first
;: packet is the smart-HTTP service header.
(define (git-ssh-feed! [state : (&mut state GitSshState)] [count : i64]) : unit
  (let
    [chunk : String
      (buf.bytes-to-string
        (buf.bytes-slice-view (buf.as-bytes (& state.scratch)) 0 count))]
    [have : i64 (string.string-length (& state.prefix))]
    (when
      (< have git-ssh-header-bytes)
      (let
        [take : i64
          (if (< count (- git-ssh-header-bytes have))
            count
            (- git-ssh-header-bytes have))]
        (set!
          state.prefix
          (str_cat.str-cat
            (string.copy (& state.prefix))
            (string.substring (& chunk) 0 take)))
        (when
          (and
            (= (string.string-length (& state.prefix)) git-ssh-header-bytes)
            (git-ssh-service-header? (& state.prefix)))
          (git-ssh-fault!
            state
            (GitSshMalformedAdvertisement (MalformedAdvertisement)))
          (return unit))))
    (proto.git-session-feed! (&mut state.session) (& chunk))
    (set! state.drain true)))

;: Keep at most `max-stderr-bytes` of stderr; the rest is dropped.
(define (git-ssh-keep-stderr! [state : (&mut state GitSshState)] [count : i64]) : unit
  (let
    [room : i64
      (-
        state.limits.max-stderr-bytes
        (buf_core.byte-buf-builder-len (& state.stderr)))]
    [take : i64
      (if (< count room)
        count
        room)]
    (when
      (> take 0)
      (buf_core.byte-buf-builder-append-string-range
        (&mut state.stderr)
        (buf.bytes-to-string
          (buf.bytes-slice-view (buf.as-bytes (& state.scratch)) 0 take))
        0
        take))))

;; --- live channel ------------------------------------------------------------
;: Queue planned request bytes as the stdin queue admits them, then EOF after
;: the fetch request.
(define (git-ssh-push-stdin!
  [state : (&mut state GitSshState)]
  [x : (&mut ex.Exec)]) : unit
  (unless (ex.running? x) (return unit))
  (let
    [total : i64 (string.string-length (& state.stdin))]
    (while (< state.stdin-at total)
      (let
        [flow : sess.Flow (ex.flow x)]
        [room : i64 (- state.limits.channel.stdin-cap flow.stdin-count)]
        [left : i64 (- total state.stdin-at)]
        [n : i64
          (if (< left room)
            left
            room)]
        (when (<= n 0) (return unit))
        (unless
          (ex.write-stdin!
            x
            (buf.bytes-slice-view
              (buf.str-as-bytes (& state.stdin))
              state.stdin-at
              n))
          (return unit))
        (+= state.stdin-at n)))
    (set! state.stdin "")
    (set! state.stdin-at 0)
    (when
      (and state.end-after (not state.eof-sent))
      (when (ex.end-stdin! x) (set! state.eof-sent true)))))

;: Drain queued stderr, then take one stdout chunk into the session. Output
;: after a stop or fault is acknowledged and dropped. Returns whether stdout
;: was fed.
(define (git-ssh-read! [state : (&mut state GitSshState)] [x : (&mut ex.Exec)]) : bool
  (while true
    (let
      [read : sess.Read
        (ex.peek x (sess.Stderr) (buf.as-mut-bytes (&mut state.scratch)))]
      (when (= read.count 0) (break))
      (unless (ex.consume! x (sess.Stderr) (& read) read.count) (break))
      (git-ssh-keep-stderr! state read.count)))
  (let
    [quiet : bool (or state.stopped state.faulted)]
    (while true
      (let
        [read : sess.Read
          (ex.peek x (sess.Stdout) (buf.as-mut-bytes (&mut state.scratch)))]
        (when (= read.count 0) (return false))
        (unless
          (ex.consume! x (sess.Stdout) (& read) read.count)
          (return false))
        (unless quiet (git-ssh-feed! state read.count) (return true))))
    false))

;: The channel finished: decide its end, then drain or conclude.
(define (git-ssh-finished [state : GitSshState] [x : ex.Exec]) : GitSshStep
  (match (ex.finish x)
    [(NotFinished back) (git-ssh-advance state (GitSshLive back))]
    [(Done outcome)
      (let
        [result : sess.Result outcome.result]
        [cause : ex.Cause outcome.cause]
        (set! state.end (git-ssh-end (& result) (& cause)))
        (set! state.fault-before-end state.faulted)
        (git-ssh-advance state (GitSshDone result)))]))

(define (git-ssh-live [state : GitSshState] [x : ex.Exec] [now : i64]) : GitSshStep
  (when
    (and (or state.stopped state.faulted) (not state.cancel-sent))
    (set! state.cancel-sent true)
    (ex.cancel! (&mut x)))
  (when
    (and state.drain (not state.stopped) (not state.faulted))
    (return (git-ssh-drain state (GitSshLive x))))
  (unless
    (or state.stopped state.faulted)
    (git-ssh-push-stdin! (&mut state) (&mut x)))
  (when
    (git-ssh-read! (&mut state) (&mut x))
    (return (git-ssh-advance state (GitSshLive x))))
  (let
    [stepped : ex.Stepped (ex.progress x now)]
    [y : ex.Exec stepped.exec]
    [event : ex.Event stepped.event]
    (match event
      [(Idle readable blocked)
        (GitSshWait readable blocked (GitSshTransport state (GitSshLive y)))]
      [(NeedKexInit) (GitSshNeedKexInit (GitSshTransport state (GitSshLive y)))]
      [(NeedKexReply)
        (GitSshNeedKexReply (GitSshTransport state (GitSshLive y)))]
      [(Finished) (git-ssh-finished state y)]
      [_ (git-ssh-advance state (GitSshLive y))])))

;; --- finished channel --------------------------------------------------------
;: The verdict once no more output can change it. A caller stop or a Git
;: failure that cancelled the channel comes first; then the channel's own
;: failure, a nonzero exit or signal, a Git failure at end of input, and a
;: missing exit status.
(define (git-ssh-conclude [state : GitSshState]) : GitSshStep
  (when
    state.stopped
    (let
      [error : GitSshError (replace! state.stop (GitSshCancelled))]
      (return (git-ssh-fail state error))))
  (when
    state.fault-before-end
    (let
      [error : GitSshError (replace! state.fault (GitSshCancelled))]
      (return (git-ssh-fail state error))))
  (let
    [end : GitSshEnd (replace! state.end (GitSshEndOk))]
    (match end
      [(GitSshEndFailed error) (git-ssh-fail state error)]
      [(GitSshEndExit error) (git-ssh-fail state error)]
      [(GitSshEndMissing)
        (if state.faulted
          (let
            [error : GitSshError (replace! state.fault (GitSshCancelled))]
            (git-ssh-fail state error))
          (git-ssh-fail state (GitSshMissingExitStatus)))]
      [(GitSshEndOk)
        (cond
          [state.faulted
            (let
              [error : GitSshError (replace! state.fault (GitSshCancelled))]
              (git-ssh-fail state error))]
          [state.complete
            (GitSshComplete (proto.git-session-facts (& state.session)))]
          [else (git-ssh-fail state (GitSshProtocol (TruncatedResponse)))])])))

;: Feed the output the channel left unread, end the session's input, then
;: conclude. A channel that failed is concluded at once.
(define (git-ssh-done [state : GitSshState] [result : sess.Result]) : GitSshStep
  (when
    (or
      state.stopped
      state.fault-before-end
      (match (& state.end)
        [(GitSshEndFailed _) true]
        [_ false]))
    (return (git-ssh-conclude state)))
  (when state.drain (return (git-ssh-drain state (GitSshDone result))))
  (when state.input-ended (return (git-ssh-conclude state)))
  (while true
    (let
      [read : sess.Read
        (sess.take-prefix!
          (&mut result)
          (sess.Stderr)
          (buf.as-mut-bytes (&mut state.scratch)))]
      (when (= read.count 0) (break))
      (git-ssh-keep-stderr! (&mut state) read.count)))
  (let
    [read : sess.Read
      (sess.take-prefix!
        (&mut result)
        (sess.Stdout)
        (buf.as-mut-bytes (&mut state.scratch)))]
    (if (> read.count 0)
      (unless state.faulted (git-ssh-feed! (&mut state) read.count))
      (begin
        (proto.git-session-end-of-input! (&mut state.session))
        (set! state.input-ended true)
        (set! state.drain (not state.faulted))))
    (git-ssh-advance state (GitSshDone result))))

;; --- step --------------------------------------------------------------------
;: Advance the fetch by one session event or one exec progress call.
;: Cancellation and timeout are idempotent: they cancel the live channel
;: through the engine, stop delivering session events, and finish once the
;: channel closed.
(define (git-ssh-step
  [transport : GitSshTransport]
  [control : GitSshControl]
  [now : i64]) : GitSshStep
  (let
    [state : GitSshState transport.state]
    [stage : GitSshStage transport.stage]
    (unless
      state.stopped
      (match control
        [(GitSshCancel)
          (set! state.stopped true)
          (set! state.stop (GitSshCancelled))]
        [(GitSshTimeout)
          (set! state.stopped true)
          (set! state.stop (GitSshTimedOut))]
        [(GitSshContinue) unit]))
    (match stage
      [(GitSshLive x) (git-ssh-live state x now)]
      [(GitSshDone result) (git-ssh-done state result)])))

;; --- remote dispatch -----------------------------------------------------------
;: The SSH endpoint of a parsed remote. A remote without a user logs in as
;: `login`. Its host, kind and port are the known_hosts lookup identity.
(define (git-ssh-endpoint [r : (& remote.GitSshRemote)] [login : (& str)]) : ssh.Endpoint
  (ssh.Endpoint
    (if r.endpoint.has-user
      (string.copy (& r.endpoint.user))
      (string.copy login))
    (string.copy (& r.endpoint.host))
    (match (& r.endpoint.host-kind)
      [(Name) (parse.KnownHostsHostName)]
      [(Ipv6Literal) (parse.KnownHostsHostIpv6)])
    r.endpoint.port))

;: The fetch's own socket and the exchange driver its rekeys need.
(defstruct GitSshLink
  (:cleanup git-ssh-close-link)
  (socket ssh.Socket (:owned))
  (exchanger client.Exchanger (:owned)))

;: A link with the next step that needs the caller.
(defstruct GitSshPumped
  (:cleanup git-ssh-close-pumped)
  (link GitSshLink (:owned))
  (step GitSshStep (:owned)))

;: A started remote fetch, or why connecting stopped before the exec.
(defenum GitSshRemoteStart
  (:cleanup git-ssh-close-remote-start)
  (:must-use)
  (GitSshRemoteStarted GitSshPumped (:owned))
  (GitSshRemoteRefused ssh.Failure))

;: Whether the link answers this step itself.
(define (git-ssh-serviced? [step : (& GitSshStep)]) : bool
  (match step
    [(GitSshAdvance _) true]
    [(GitSshWait _ _ _) true]
    [(GitSshNeedKexInit _) true]
    [(GitSshNeedKexReply _) true]
    [_ false]))

;: Answer one readiness wait, advance or key re-exchange step over the link
;: and take the next step. Caller steps pass through unchanged.
(define (git-ssh-service [p : GitSshPumped]) : GitSshPumped
  (let
    [link p.link]
    (match p.step
      [(GitSshAdvance t)
        (GitSshPumped link (git-ssh-step t (GitSshContinue) (ssh.now)))]
      [(GitSshWait readable blocked t)
        (ssh.wait! (&mut link.socket) readable blocked)
        (GitSshPumped link (git-ssh-step t (GitSshContinue) (ssh.now)))]
      [(GitSshNeedKexInit t)
        (let
          [answer
            (client.init link.exchanger (git-ssh-exchange-transport (& t)))]
          [next
            (match answer.step
              [(Init bytes) (git-ssh-kex-init t (buf.as-bytes (& bytes)))]
              [(Keys keys)
                (tr.close-kex-keys keys)
                (git-ssh-kex-reject t)]
              [(Refuse) (git-ssh-kex-reject t)])]
          (set! link.exchanger answer.exchanger)
          (GitSshPumped link (git-ssh-step next (GitSshContinue) (ssh.now))))]
      [(GitSshNeedKexReply t)
        (let
          [answer
            (client.reply link.exchanger (git-ssh-exchange-transport (& t)))]
          [next
            (match answer.step
              [(Keys keys) (git-ssh-kex-keys t keys)]
              [_ (git-ssh-kex-reject t)])]
          (set! link.exchanger answer.exchanger)
          (GitSshPumped link (git-ssh-step next (GitSshContinue) (ssh.now))))]
      [(GitSshPack bytes t) (GitSshPumped link (GitSshPack bytes t))]
      [(GitSshProgress text t) (GitSshPumped link (GitSshProgress text t))]
      [(GitSshShallow id t) (GitSshPumped link (GitSshShallow id t))]
      [(GitSshRefs refs t) (GitSshPumped link (GitSshRefs refs t))]
      [(GitSshNeedWants t) (GitSshPumped link (GitSshNeedWants t))]
      [(GitSshComplete facts) (GitSshPumped link (GitSshComplete facts))]
      [(GitSshFailed error text) (GitSshPumped link (GitSshFailed error text))])))

;: Answer readiness waits, advances and key re-exchange steps over the link
;: in one loop; return the first step that needs the caller.
(define (git-ssh-pump [link : GitSshLink] [step : GitSshStep]) : GitSshPumped
  (let
    [p (GitSshPumped link step)]
    (while (git-ssh-serviced? (& p.step))
      (set! p (git-ssh-service p)))
    p))

;: Log in over a socket dialed to the remote's endpoint host and port, admit
;: the host only through the known_hosts sources, authenticate `key` and start
;: `request`'s upload-pack exec. A failure has closed the socket.
(define (git-ssh-remote-start
  [s : ssh.Socket]
  [request : remote.GitSshUploadPackRequest]
  [login : (& str)]
  [sources : (& (Slice buf.ByteBuf))]
  [key : (&mut key-life private_key.Key)]
  [conf : (& ssh.Config)]
  [session : proto.GitSession]
  [limits : GitSshLimits]) : GitSshRemoteStart
  (let
    [endpoint (git-ssh-endpoint (& request.remote) login)]
    (match (keys.login s (& endpoint) sources (private_key.context key) conf)
      [(NotConnected why) (GitSshRemoteRefused why)]
      [(Connected live)
        (GitSshRemoteStarted
          (git-ssh-session-start live request session limits))])))

;: Start `request`'s upload-pack exec on a session logged in with any
;: credential provider. Log in for `git-ssh-endpoint` of the same remote.
(define (git-ssh-session-start
  [live : ssh.Session]
  [request : remote.GitSshUploadPackRequest]
  [session : proto.GitSession]
  [limits : GitSshLimits]) : GitSshPumped
  (git-ssh-pump
    (GitSshLink live.socket live.exchanger)
    (git-ssh-start live.connection request session limits (ssh.now))))