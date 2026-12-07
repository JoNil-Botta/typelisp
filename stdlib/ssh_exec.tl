;# One RFC 4254 session channel and one exec over the authenticated
;# ssh-connection transport. ssh_session decides every channel transition;
;# this adapter decodes each queued connection packet into exactly one engine
;# event, encodes each engine action into one message queued through the
;# transport, and leaves framing, keys, rekey and control to the transport's
;# progress loop. Nothing restarts the service: the first packet is
;# CHANNEL_OPEN. A finished exec closes its transport once.
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_codec as codec)
(import stdlib.ssh_channel_bodies as ch)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_userauth_client as ua)
(import stdlib.ssh_session as sess)

;: The local number of the one session channel.
(define local-channel : u32
  (cast 0 : u32))

;: The adapter-side failure beside the engine's reason, if any. A transport
;: failure, an undecodable or non-connection packet, or a refused send stops
;: a live engine as a disconnect; one during the final flush only ends it.
(defenum Cause
  (Clean)
  (TransportFailed tr.Failure)
  (MalformedPeer)
  (SendFailed))

;: Result of one progress call. Idle and Busy mirror the transport.
;: NeedKexInit and NeedKexReply owe the exchange step through kex-init!,
;: kex-keys or kex-reject. Output reports newly queued stdout or stderr.
;: Finished is answered with finish.
(defenum Event
  (Idle bool bool)
  (Busy)
  (NeedKexInit)
  (NeedKexReply)
  (Output)
  (Finished))

;: Field cleanup hook: wipe the whole packet buffer before it is released.
(define (wipe-buffer [b : buf.ByteBuf]) : unit
  (tr.wipe-all! (&mut b)))

;: The live engine, its terminal result, or neither while it is being driven.
(defenum Engine
  (Live sess.Session)
  (Ended sess.Result)
  (Driving))

;: Encoded sends held in order while the transport applies backpressure:
;: the two of one packet, stdin or acknowledgement event, a window adjustment
;: and the EOF and CLOSE of a cancellation.
(define hold-slots : i64
  6)

;: One exec in progress. Move-only; dropping it closes the transport.
(defstruct Exec
  (:cleanup close)
  (transport tr.Transport (:owned) (:opaque))
  (engine Engine (:opaque))
  (limits sess.Limits (:opaque))
  (wire wire.SshWireLimits (:opaque))
  (inbox buf.ByteBuf (:opaque) (:cleanup wipe-buffer))
  (pending buf.ByteBuf (:opaque))
  (pending-pos i64 (:opaque))
  (held i64 (:opaque))
  (now i64 (:opaque))
  (flush-until i64 (:opaque))
  (finished bool (:opaque))
  (input-ended bool (:opaque))
  (cancel-due bool (:opaque))
  (cause Cause (:opaque)))

;: Construction result. A refused configuration closes the transport once.
(defenum Start
  (:cleanup close-start)
  (:must-use)
  (Started Exec (:owned))
  (InvalidConfiguration))

;: The engine's terminal result, with unread output, and the adapter cause.
(defstruct Outcome
  (result sess.Result)
  (cause Cause))

;: The outcome, or the exec when it has not finished.
(defenum Finish
  (:cleanup close-finish)
  (:must-use)
  (Done Outcome)
  (NotFinished Exec (:owned)))

;: An exec moved through one call, and the event it reported.
(defstruct Stepped
  (:cleanup close-stepped)
  (exec Exec (:owned))
  (event Event))

;: The largest payload one sealed transport packet carries.
(define (payload-bound [lim : (& wire.SshWireLimits)]) : i64
  (let
    [lo : i64 0]
    [hi : i64 lim.max-packet-length]
    (while (< lo hi)
      (let
        [mid : i64 (/ (+ lo hi 1) 2)]
        (match (wire.frame-plan (& (wire.SshFrameAesGcm)) mid lim)
          [(SshFramePlanOk _) (set! lo mid)]
          [(SshFramePlanErr _) (set! hi (- mid 1))])))
    lo))

;: The one message for an engine action, over its own source bytes.
(define (encode-action [a : sess.Action] [lim : (& wire.SshWireLimits)]) : codec.Encoded
  (let
    [ctx (codec.initial-context)]
    [message : codec.Message (codec.GlobalFailure)]
    [source : buf.ByteBuf (buf.new)]
    (match a
      [(SendOpen local window packet)
        (set!
          message
          (codec.ChannelOpen (cast local : i64) window packet (ch.Session)))]
      [(SendEnv remote name value)
        (let
          [n (buf.bytes-length (buf.str-as-bytes (& name)))]
          (set!
            source
            (buf.append-bytes
              (buf.from-bytes (buf.str-as-bytes (& name)))
              (buf.str-as-bytes (& value))))
          (set!
            message
            (codec.ChannelRequest
              (cast remote : i64)
              true
              (ch.Environment
                (wire.SshSpan 0 n)
                (wire.SshSpan n (- (buf.len (& source)) n))))))]
      [(SendExec remote command)
        (set! source (buf.from-bytes (buf.str-as-bytes (& command))))
        (set!
          message
          (codec.ChannelRequest
            (cast remote : i64)
            true
            (ch.Exec (wire.SshSpan 0 (buf.len (& source))))))]
      [(SendData remote data)
        (set! source data)
        (set!
          message
          (codec.ChannelData
            (cast remote : i64)
            (wire.SshSpan 0 (buf.len (& source)))))]
      [(SendAdjust remote n)
        (set! message (codec.WindowAdjust (cast remote : i64) n))]
      [(SendEof remote) (set! message (codec.Eof (cast remote : i64)))]
      [(SendClose remote) (set! message (codec.Close (cast remote : i64)))]
      [(ChannelFailure remote)
        (set! message (codec.ChannelFailure (cast remote : i64)))]
      [(GlobalFailure) unit]
      [(DenyOpen remote reason)
        (set!
          message
          (codec.OpenFailure
            (cast remote : i64)
            (cast reason : i64)
            (wire.SshSpan 0 0)
            (wire.SshSpan 0 0)))]
      [(Idle) (return (codec.EncodeError (wire.SshWireError 0 0)))])
    (codec.encode (& message) (buf.as-bytes (& source)) (& ctx) lim)))

;: A decoded connection message as one engine event, or none.
(defenum Decoded
  (:must-use)
  (Mapped sess.Event)
  (Rejected))

;: The bytes of span `s` in `v` as an owned string.
(define (text [v : (& bytes)] [s : (& wire.SshSpan)]) : String
  (buf.bytes-to-string (wire.span-bytes v s)))

;: Wrap a channel event for local channel `recipient` as a mapped engine event.
(define (to-channel [recipient : i64] [event : sess.ChannelEvent]) : Decoded
  (Mapped (sess.Channel (cast recipient : u32) event)))

;: Map one queued payload. Only connection messages are accepted; requests
;: other than exit-status and exit-signal keep only their bounded length.
(define (decode-packet [v : (& bytes)] [lim : (& wire.SshWireLimits)]) : Decoded
  (let
    [n (buf.bytes-length v)]
    (match (codec.decode v (& (codec.initial-context)) lim)
      [(Frame m)
        (match m
          [(OpenConfirmation recipient sender window packet suffix)
            (to-channel
              recipient
              (sess.Confirmed
                (cast sender : u32)
                (cast window : u32)
                (cast packet : u32)
                suffix.count))]
          [(OpenFailure recipient reason description language)
            (to-channel
              recipient
              (sess.OpenFailure
                (cast reason : u32)
                (text v (& description))
                (text v (& language))))]
          [(WindowAdjust recipient n)
            (to-channel recipient (sess.Adjustment (cast n : u32)))]
          [(ChannelData recipient data)
            (to-channel
              recipient
              (sess.Output
                (sess.Stdout)
                (buf.from-bytes (wire.span-bytes v (& data)))))]
          [(ExtendedData recipient kind data)
            (if (= kind 1)
              (to-channel
                recipient
                (sess.Output
                  (sess.Stderr)
                  (buf.from-bytes (wire.span-bytes v (& data)))))
              (Rejected))]
          [(Eof recipient) (to-channel recipient (sess.PeerEof))]
          [(Close recipient) (to-channel recipient (sess.PeerClose))]
          [(ChannelSuccess recipient)
            (to-channel recipient (sess.RequestReply true))]
          [(ChannelFailure recipient)
            (to-channel recipient (sess.RequestReply false))]
          [(ChannelRequest recipient reply body)
            (match body
              [(ExitStatus status)
                (to-channel
                  recipient
                  (sess.ExitStatus reply (cast status : u32)))]
              [(ExitSignal signal core explanation language)
                (to-channel
                  recipient
                  (sess.ExitSignal
                    reply
                    (text v (& signal))
                    core
                    (text v (& explanation))
                    (text v (& language))))]
              [_ (to-channel recipient (sess.UnknownRequest reply n))])]
          [(GlobalRequest reply _) (Mapped (sess.GlobalRequest reply n))]
          [(or (GlobalSuccess _) (GlobalFailure)) (Mapped (sess.GlobalReply))]
          [(ChannelOpen sender _ _ _)
            (Mapped (sess.PeerOpen (cast sender : u32) n))]
          [_ (Rejected)])]
      [_ (Rejected)])))

;: Whether the session engine is still running.
(define (live? [x : (& Exec)]) : bool
  (match (& x.engine)
    [(Live _) true]
    [_ false]))

;: Append one encoded send as `uint32 length || payload`, compacting the
;: already queued prefix first so the buffer stays within hold-slots records.
(define (hold! [x : (&mut Exec)] [payload : (& bytes)]) : unit
  (when (>= x.held hold-slots) (return (stop! x (SendFailed))))
  (when
    (> x.pending-pos 0)
    (set!
      x.pending
      (buf.from-bytes-range
        (buf.as-bytes (& x.pending))
        x.pending-pos
        (- (buf.len (& x.pending)) x.pending-pos)))
    (set! x.pending-pos 0))
  (set!
    x.pending
    (buf.append-bytes
      (wire.push-uint32
        (replace! x.pending (buf.new))
        (buf.bytes-length payload))
      payload))
  (set! x.held (+ x.held 1)))

;: Queue held sends in order until the transport pushes back. Returns whether
;: none remain.
(define (flush-held! [x : (&mut Exec)]) : bool
  (while (> x.held 0)
    (let
      [n (wire.read-be (buf.as-bytes (& x.pending)) x.pending-pos 4)]
      [payload
        (buf.from-bytes-range
          (buf.as-bytes (& x.pending))
          (+ x.pending-pos 4)
          n)]
      (match (tr.send! (&mut x.transport) (buf.as-bytes (& payload)))
        [(Queued)
          (set! x.pending-pos (+ x.pending-pos (+ 4 n)))
          (set! x.held (- x.held 1))
          (when (= x.held 0) (set! x.pending.len 0) (set! x.pending-pos 0))]
        [(Backpressure) (return false)]
        [(Refused)
          (stop! x (SendFailed))
          (return true)])))
  true)

;: Whether one more engine event, with its two sends, fits the hold.
(define (room? [x : (& Exec)]) : bool
  (<= x.held (- hold-slots 2)))

;: Encode one action and queue it behind any held payload.
(define (dispatch! [x : (&mut Exec)] [a : sess.Action]) : unit
  (when x.finished (return unit))
  (match a
    [(Idle) unit]
    [_
      (match (encode-action a (& x.wire))
        [(Payload p)
          (hold! x (buf.as-bytes (& p)))
          (match (flush-held! x)
            [_ unit])]
        [(EncodeError _) (stop! x (SendFailed))])]))

;: Apply one event to the live engine and dispatch its ordered actions.
(define (feed! [x : (&mut Exec)] [event : sess.Event]) : unit
  (let
    [e (replace! x.engine (Driving))]
    (match e
      [(Live s)
        (match (sess.drive s event)
          [(Continue next sends)
            (set! x.engine (Live next))
            (dispatch! x sends.first)
            (dispatch! x sends.second)]
          [(Terminal result sends)
            (set! x.engine (Ended result))
            (set! x.flush-until (+ x.now x.limits.close-time))
            (dispatch! x sends.first)
            (dispatch! x sends.second)])]
      [(Ended r) (set! x.engine (Ended r))]
      [(Driving) unit])))

;: End the exec without further sends. A live engine records the cause and
;: observes a disconnect; an ended one keeps its result and a clean cause.
;: The transport is closed by finish.
(define (stop! [x : (&mut Exec)] [cause : Cause]) : unit
  (set! x.held 0)
  (set! x.pending.len 0)
  (set! x.pending-pos 0)
  (when (live? x) (set! x.cause cause) (feed! x (sess.Disconnect)))
  (set! x.finished true))

;: Adopt the authenticated connection and open the channel. The caller's
;: limits leave receive-payload, send-payload and transport-queued at zero;
;: they come from the transport's sealed payload bound and inbound queue. A
;: window, packet or queue that does not fit is refused before any send.
(define (start
  [conn : ua.Connection]
  [limits : sess.Limits]
  [env : sess.Environment]
  [command : (& bytes)]
  [now : i64]) : Start
  (let
    [t (ua.into-transport conn)]
    [configured (tr.configured-limits (& t))]
    [wire-limits (tr.copy-wire (& configured.wire))]
    [inbound configured.inbound-bytes]
    [bound (payload-bound (& wire-limits))]
    (unless
      (and
        (tr.established? (& t))
        (tr.has-session? (& t))
        (= limits.receive-payload 0)
        (= limits.send-payload 0)
        (= limits.transport-queued 0))
      (tr.close t)
      (return (InvalidConfiguration)))
    (set! limits.receive-payload bound)
    (set! limits.send-payload bound)
    (set! limits.transport-queued inbound)
    (match (sess.configure
      local-channel
      limits
      env
      (buf.bytes-to-string command)
      now)
      [(InvalidConfiguration)
        (tr.close t)
        (InvalidConfiguration)]
      [(Ready s)
        (let
          [x
            (Exec
              t
              (Live s)
              limits
              wire-limits
              (buf.with-capacity wire-limits.max-packet-length)
              (buf.new)
              0
              0
              now
              0
              false
              false
              false
              (Clean))]
          (feed! (&mut x) (sess.Start))
          (Started x))])))

;: Combined stdout and stderr queue length the engine holds for the caller; zero once it stopped.
(define (queued [x : (& Exec)]) : i64
  (match (& x.engine)
    [(Live s)
      (let
        [f (sess.flow s)]
        (+ f.stdout-count f.stderr-count))]
    [_ 0]))

;: Feed queued packets in order while nothing is held and the engine lives.
(define (drain! [x : (&mut Exec)]) : bool
  (let
    [moved : bool false]
    (while (and (live? x) (= x.held 0))
      (match (tr.take-packet! (&mut x.transport) (&mut x.inbox))
        [(Empty) (return moved)]
        [(Packet _)
          (set! moved true)
          (let
            [decoded (decode-packet (buf.as-bytes (& x.inbox)) (& x.wire))]
            (tr.wipe-all! (&mut x.inbox))
            (match decoded
              [(Mapped event) (feed! x event)]
              [(Rejected) (stop! x (MalformedPeer))]))]))
    moved))

;: Discard packets that arrive after the engine ended.
(define (discard! [x : (&mut Exec)]) : unit
  (while true
    (match (tr.take-packet! (&mut x.transport) (&mut x.inbox))
      [(Empty) (return unit)]
      [(Packet _) (tr.wipe-all! (&mut x.inbox))])))

;: Send queued stdin while the window allows and the transport takes it.
(define (poll! [x : (&mut Exec)]) : bool
  (let
    [moved : bool false]
    (while (and (live? x) (= x.held 0))
      (let
        [before
          (match (& x.engine)
            [(Live s) (sess.flow s).stdin-count]
            [_ 0])]
        (when (= before 0) (return moved))
        (feed! x (sess.Poll))
        (when
          (=
            before
            (match (& x.engine)
              [(Live s) (sess.flow s).stdin-count]
              [_ 0]))
          (return moved))
        (set! moved true)))
    moved))

;: Run the transport once and retry held sends. Feed the engine the clock and
;: a pending cancellation even while sends are held; feed every queued packet
;: and poll stdin only while none are. After the engine ends, flush its last
;: sends until the transport has nothing to write or the close time passes.
(define (progress [x : Exec] [now : i64]) : Stepped
  (when x.finished (return (Stepped x (Finished))))
  (match (flush-held! (&mut x))
    [_ unit])
  (let
    [before (queued (& x))]
    [s (tr.progress x.transport)]
    [event s.event]
    (set! x.transport s.transport)
    (match event
      [(Failed f)
        (stop! (&mut x) (TransportFailed f))
        (return (Stepped x (Finished)))]
      [(NeedKexInit) (return (Stepped x (NeedKexInit)))]
      [(NeedKexReply) (return (Stepped x (NeedKexReply)))]
      [_ unit])
    (let
      [held x.held]
      [moved : bool false]
      (match (flush-held! (&mut x))
        [_ unit])
      (when (< x.held held) (set! moved true))
      (when
        (and (live? (& x)) (room? (& x)) (> now x.now))
        (set! x.now now)
        (feed! (&mut x) (sess.Observe now)))
      (when
        (and x.cancel-due (live? (& x)) (room? (& x)))
        (set! x.cancel-due false)
        (set! moved true)
        (feed! (&mut x) (sess.Cancel)))
      (when (drain! (&mut x)) (set! moved true))
      (when (poll! (&mut x)) (set! moved true))
      (unless
        (or (live? (& x)) x.finished)
        (discard! (&mut x))
        (when (> now x.now) (set! x.now now))
        (when
          (or
            (>= x.now x.flush-until)
            (and
              (= x.held 0)
              (match event
                [(Idle _ write) (not write)]
                [_ false])))
          (set! x.finished true)))
      (cond
        [x.finished (Stepped x (Finished))]
        [(> (queued (& x)) before) (Stepped x (Output))]
        [moved (Stepped x (Busy))]
        [else
          (match event
            [(Idle r w)
              (let
                [blocked (or w (> x.held 0))]
                (Stepped x (Idle r blocked)))]
            [_ (Stepped x (Busy))])]))))

;: Supply the exact KEX_ECDH_INIT payload owed after NeedKexInit.
(define (kex-init! [x : (&mut Exec)] [payload : (& bytes)]) : bool
  (tr.kex-init! (&mut x.transport) payload))

;: Supply the verified, trusted exchange output owed after NeedKexReply.
(define (kex-keys [x : Exec] [keys : tr.KexKeys]) : Exec
  (set! x.transport (tr.kex-keys x.transport keys))
  x)

;: Refuse the exchange. Terminal at the next progress.
(define (kex-reject [x : Exec]) : Exec
  (set! x.transport (tr.kex-reject x.transport))
  x)

;: Read-only view of the transport, for the exchange step.
(define (transport [x : (& Exec)]) : (& tr.Transport)
  (& x.transport))

;: The engine phase, or none once it ended.
(define (running? [x : (& Exec)]) : bool
  (match (& x.engine)
    [(Live s)
      (match (sess.phase s)
        [(Running) true]
        [_ false])]
    [_ false]))

;: Queue stdin bytes. False, without effect, unless the exec is running,
;: input is open, nothing is held and the bytes fit the stdin queue.
(define (write-stdin! [x : (&mut Exec)] [data : (& bytes)]) : bool
  (unless (and (running? x) (not x.input-ended) (= x.held 0)) (return false))
  (match (& x.engine)
    [(Live s)
      (when
        (>
          (buf.bytes-length data)
          (- x.limits.stdin-cap (sess.flow s).stdin-count))
        (return false))]
    [_ (return false)])
  (feed! x (sess.Stdin (buf.from-bytes data)))
  true)

;: Send EOF once the queued stdin drains. False when not running or repeated.
(define (end-stdin! [x : (&mut Exec)]) : bool
  (unless (and (running? x) (not x.input-ended) (= x.held 0)) (return false))
  (set! x.input-ended true)
  (feed! x (sess.EndInput))
  true)

;: Copy the next contiguous run of one stream without consuming it.
(define (peek [x : (& Exec)] [stream : sess.Stream] [dest : (&mut bytes)]) : sess.Read
  (match (& x.engine)
    [(Live s) (sess.peek! s stream dest)]
    [_ (sess.Read 0 0)]))

;: Acknowledge a peeked prefix, returning its window credit once. False,
;: without effect, when the engine ended or a send is held.
(define (consume!
  [x : (&mut Exec)]
  [stream : sess.Stream]
  [read : (& sess.Read)]
  [n : i64]) : bool
  (unless (and (live? x) (= x.held 0)) (return false))
  (feed! x (sess.Consumed stream read.sequence n))
  true)

;: Encoded sends waiting for transport queue space.
(define (held-sends [x : (& Exec)]) : i64
  x.held)

;: Flow-control and queue counters of the live engine.
(define (flow [x : (& Exec)]) : sess.Flow
  (match (& x.engine)
    [(Live s) (sess.flow s)]
    [_ (sess.Flow 0 0 0 0 0 0)]))

;: Request cancellation. The engine sends at most one CLOSE and ends on the
;: peer's CLOSE or at its close time. Idempotent.
(define (cancel! [x : (&mut Exec)]) : unit
  (if (room? x)
    (feed! x (sess.Cancel))
    (set! x.cancel-due true)))

;: Close the transport once and return the outcome after Finished.
(define (finish [x : Exec]) : Finish
  (unless x.finished (return (NotFinished x)))
  (let
    [engine (replace! x.engine (Driving))]
    [cause (replace! x.cause (Clean))]
    (close x)
    (match engine
      [(Ended result) (Done (Outcome result cause))]
      [_ (io.panic "finished without a result")])))