;# RFC 4254 client session over authenticated, decoded peer events.
;# Configure once, move the session into drive for each observation and dispatch
;# the two returned actions in order. Poll drains at most one stdin packet.
;# Peek and acknowledge each stream independently. Offsets count all inbound
;# bytes in authentication order. Terminal results own the unread prefix.
(import stdlib.byte_buf as buf)
(import stdlib.string)
(import stdlib.math)
(import stdlib.string_utf8 as utf8)

;: Window, packet, queue and work limits in bytes or events. Time units are caller-defined.
;: Payload limits include SSH connection-message framing. The stream and total
;: capacities must each accommodate the window plus transport-queued bytes.
(defstruct Limits
  (window i64)
  (max-packet i64)
  (stdout-cap i64)
  (stderr-cap i64)
  (total-cap i64)
  (transport-queued i64)
  (receive-payload i64)
  (send-payload i64)
  (stdin-cap i64)
  (chunk i64)
  (adjust-threshold i64)
  (byte-budget i64)
  (event-budget i64)
  (metadata-cap i64)
  (phase-time i64)
  (close-time i64)
  (overall-deadline i64))

;: Optional opaque environment assignment to send before exec.
(defenum Environment
  (NoEnv)
  (SetEnv String String))

;: Independent application FIFO using the common channel receive window.
(defenum Stream
  (Stdout)
  (Stderr))

;: Outstanding handshake request or lifecycle phase.
(defenum Phase
  (Configured)
  (Opening)
  (EnvPending)
  (ExecPending)
  (Running)
  (Closing))

;: Optional peer exit record. Signal text and language are untrusted metadata.
(defenum Exit
  (MissingExit)
  (Status i64)
  (Signal String bool String String))

;: Local outcome independent of the peer exit record and EOF flags.
(defenum Reason
  (Complete)
  (OpenRefused i64 String String)
  (EnvRefused)
  (ExecRefused)
  (MissingReply Phase)
  (WrongRecipient)
  (UnexpectedReply)
  (LateReply)
  (Cancelled)
  (Disconnected)
  (TimedOut Phase)
  (ResourceLimit)
  (ProtocolError))

;: The adapter establishes exact typed request bodies before injection.
;: Opaque unsupported messages supply their checked byte count.
(defenum ChannelEvent
  (Confirmed u32 u32 u32 i64)
  (OpenFailure u32 String String)
  (Adjustment u32)
  (Output Stream buf.ByteBuf)
  (PeerEof)
  (PeerClose)
  (RequestReply bool)
  (ExitStatus bool u32)
  (ExitSignal bool String bool String String)
  (UnknownRequest bool i64))

;: One peer message, application command or monotonic observation. Consumed
;: names the stream, first receive offset, and durable prefix length.
(defenum Event
  (Start)
  (Channel u32 ChannelEvent)
  (GlobalRequest bool i64)
  (GlobalReply)
  (PeerOpen u32 i64)
  (Disconnect)
  (Cancel)
  (Observe i64)
  (Stdin buf.ByteBuf)
  (EndInput)
  (Poll)
  (Close)
  (Consumed Stream i64 i64))

;: Env and exec always request a reply. Global and channel failure actions
;: have no body. DenyOpen carries the administrative prohibition reason (1).
(defenum Action
  (Idle)
  (SendOpen u32 i64 i64)
  (SendEnv u32 String String)
  (SendExec u32 String)
  (SendData u32 buf.ByteBuf)
  (SendAdjust u32 i64)
  (SendEof u32)
  (SendClose u32)
  (ChannelFailure u32)
  (GlobalFailure)
  (DenyOpen u32 u32))

;: Fixed-size ordered action batch. Idle slots require no adapter work.
(defstruct Actions
  (first Action)
  (second Action))

;: Live head, tail and byte count for one linked FIFO.
(defstruct Queue
  (head i64)
  (tail i64)
  (count i64))

;: Both stream FIFOs share one slot per advertised byte. Parallel arrays avoid
;: padding around the byte and the link. The window ceiling fits a signed i32
;: index, including the -1 sentinel. Sequence numbers span the i64 byte budget.
(defstruct OutputPool
  (values (__tl_dyn-array u8))
  (sequences (__tl_dyn-array i64))
  (links (__tl_dyn-array i32))
  (used i64)
  (free i64)
  (sequence i64)
  (out Queue)
  (err Queue))

;: Retained acceptance, application end-of-input and independent wire EOF/close facts.
(defstruct HalfClose
  (accepted bool)
  (input-ended bool)
  (local-eof bool)
  (peer-eof bool)
  (local-close bool)
  (peer-close bool))

;: Outcome to report after receiving the reciprocal close.
(defenum CloseCause
  (NormalClose)
  (RefusedEnv)
  (RefusedExec)
  (CancelledClose))

;: Mutable transition state held exclusively by the live session.
(defstruct Core
  (limits Limits)
  (local u32)
  (remote u32)
  (env Environment)
  (command String)
  (phase Phase)
  (exec-sent bool)
  (awaiting-reply bool)
  (flags HalfClose)
  (exit Exit)
  (has-exit bool)
  (output OutputPool)
  (input (__tl_dyn-array u8))
  (input-start i64)
  (input-count i64)
  (send-window i64)
  (peer-max i64)
  (receive-window i64)
  (pending-credit i64)
  (remaining-bytes i64)
  (remaining-events i64)
  (now i64)
  (since i64)
  (credit-since i64)
  (close-cause CloseCause))

;: Move-only authority to drive the next semantic transition.
(defstruct Session
  (core Core (:opaque)))

;: Configuration result before any channel message has been emitted.
(defenum Setup
  (Ready Session)
  (InvalidConfiguration))

;: Terminal outcome and owned unread prefix. Unaccepted or failed output is partial.
(defstruct Result
  (reason Reason)
  (close-cause CloseCause)
  (flags HalfClose)
  (exit Exit)
  (output OutputPool (:opaque)))

;: Either the successor session or its terminal result, plus ordered actions.
(defenum Step
  (Continue Session Actions)
  (Terminal Result Actions))

;: Internal result of applying one event under an exclusive borrow.
(defenum Decision
  (Progress Action)
  (Pair Action Action)
  (Stop Reason Action))

;: Check a signed count against an inclusive zero-based limit.
(define (bounded? [n : i64] [limit : i64]) : bool
  (and (>= n 0) (<= n limit)))

;: Check queue admission, data framing, arithmetic and deadline bounds before allocating.
(define (valid-limits? [l : Limits] [now : i64]) : bool
  (and
    (> l.window 0)
    (<= l.window 1048576)
    (> l.max-packet 0)
    (<= l.max-packet l.window)
    (>= l.receive-payload (+ 13 l.max-packet))
    (> l.send-payload 9)
    (bounded? l.transport-queued 4294967295)
    (<= (+ l.window l.transport-queued) l.stdout-cap)
    (<= (+ l.window l.transport-queued) l.stderr-cap)
    (<= (+ l.window l.transport-queued) l.total-cap)
    (> l.stdin-cap 0)
    (<= l.stdin-cap 1048576)
    (> l.chunk 0)
    (<= l.chunk 1048576)
    (> l.adjust-threshold 0)
    (<= l.adjust-threshold l.window)
    (> l.byte-budget 0)
    (> l.event-budget 0)
    (bounded? l.metadata-cap 65536)
    (>= now 0)
    (> l.phase-time 0)
    (> l.close-time 0)
    (> l.overall-deadline now)))

;: Create the sole local channel owner. Window and stdin storage each have a
;: 1 MiB implementation ceiling. The per-field metadata ceiling is 64 KiB.
(define (configure
  [local : u32]
  [limits : Limits]
  [env : Environment]
  [command : String]
  [now : i64]) : Setup
  (when (not (valid-limits? limits now)) (return (InvalidConfiguration)))
  (when
    (> (string.string-length (& command)) limits.metadata-cap)
    (return (InvalidConfiguration)))
  (let
    [checked-env
      (match env
        [(NoEnv) (NoEnv)]
        [(SetEnv name value)
          (when
            (or
              (> (string.string-length (& name)) limits.metadata-cap)
              (> (string.string-length (& value)) limits.metadata-cap))
            (return (InvalidConfiguration)))
          (SetEnv name value)])]
    [empty (Queue -1 -1 0)]
    [output
      (OutputPool
        (__tl_make-array u8 limits.window)
        (__tl_make-array i64 limits.window)
        (__tl_make-array i32 limits.window)
        0
        -1
        0
        empty
        empty)]
    (Ready
      (Session
        (Core
          limits
          local
          0
          checked-env
          command
          (Configured)
          false
          false
          (HalfClose false false false false false false)
          (MissingExit)
          false
          output
          (__tl_make-array u8 limits.stdin-cap)
          0
          0
          0
          0
          limits.window
          0
          limits.byte-budget
          limits.event-budget
          now
          now
          now
          (NormalClose))))))

;: Read the cursor for the selected stream.
(define (queue-for [pool : (& OutputPool)] [stream : Stream]) : Queue
  (match stream
    [(Stdout) pool.out]
    [(Stderr) pool.err]))

;: Publish an updated cursor after modifying shared cells.
(define (store-queue! [pool : (&mut OutputPool)] [stream : Stream] [q : Queue]) : unit
  (match stream
    [(Stdout) (set! pool.out q)]
    [(Stderr) (set! pool.err q)]))

;: Append a packet already admitted against the common window and byte budget.
(define (enqueue!
  [pool : (&mut OutputPool)]
  [stream : Stream]
  [bytes : (& bytes)]) : unit
  (let
    [q (queue-for pool stream)]
    [i : i64 0]
    (while (< i (buf.bytes-length bytes))
      (let
        [slot pool.free]
        (if (< slot 0)
          (begin
            (set! slot pool.used)
            (set! pool.used (+ pool.used 1)))
          (set! pool.free (cast (array-ref pool.links slot) : i64)))
        (set! (array-ref pool.values slot) (buf.bytes-ref bytes i))
        (set! (array-ref pool.sequences slot) pool.sequence)
        (set! (array-ref pool.links slot) -1)
        (if (< q.tail 0)
          (set! q.head slot)
          (set! (array-ref pool.links q.tail) (cast slot : i32)))
        (set! q.tail slot)
        (set! q.count (+ q.count 1))
        (set! pool.sequence (+ pool.sequence 1))
        (set! i (+ i 1))))
    (store-queue! pool stream q)))

;: Each returned chunk contains one contiguous run in global receive order.
(defstruct Read
  (sequence i64)
  (count i64))

;: Copy the first contiguous receive sequence into caller-owned scratch.
(define (read-run!
  [pool : (& OutputPool)]
  [stream : Stream]
  [limit : i64]
  [dest : (&mut bytes)]) : Read
  (let
    [q (queue-for pool stream)]
    [slot q.head]
    (when (< slot 0) (return (Read 0 0)))
    (let
      [first (array-ref pool.sequences slot)]
      [i : i64 0]
      [n (math.i64-min limit (buf.bytes-mut-length dest))]
      (while (and
        (>= slot 0)
        (< i n)
        (= (array-ref pool.sequences slot) (+ first i)))
        (buf.bytes-set! dest i (array-ref pool.values slot))
        (set! slot (cast (array-ref pool.links slot) : i64))
        (set! i (+ i 1)))
      (Read first i))))

;: Inspect released bytes without advancing the FIFO or returning window credit.
(define (peek! [s : (& Session)] [stream : Stream] [dest : (&mut bytes)]) : Read
  (if s.core.flags.accepted
    (read-run! (& s.core.output) stream s.core.limits.chunk dest)
    (Read 0 0)))

;: Unlink a validated durable prefix and recycle its cells for either stream.
(define (discard! [pool : (&mut OutputPool)] [stream : Stream] [n : i64]) : unit
  (let
    [q (queue-for pool stream)]
    [i : i64 0]
    (while (< i n)
      (let
        [slot q.head]
        (set! q.head (cast (array-ref pool.links slot) : i64))
        (set! (array-ref pool.links slot) (cast pool.free : i32))
        (set! pool.free slot))
      (set! i (+ i 1)))
    (set! q.count (- q.count n))
    (when (= q.count 0) (set! q.tail -1))
    (store-queue! pool stream q)))

;: Drain a run of retained terminal output, including quarantined partial bytes.
(define (take-prefix!
  [r : (&mut Result)]
  [stream : Stream]
  [dest : (&mut bytes)]) : Read
  (let
    [read (read-run! (& r.output) stream (buf.bytes-mut-length dest) dest)]
    (discard! (&mut r.output) stream read.count)
    read))

;: Read-only flow-control and queue counters.
(defstruct Flow
  (remote-window i64)
  (local-window i64)
  (credit i64)
  (stdout-count i64)
  (stderr-count i64)
  (stdin-count i64))

;: Snapshot the outstanding send and receive credit and live queue lengths.
(define (flow [s : (& Session)]) : Flow
  (Flow
    s.core.send-window
    s.core.receive-window
    s.core.pending-credit
    s.core.output.out.count
    s.core.output.err.count
    s.core.input-count))

;: Materialize a phase from borrowed state for a result.
(define (phase-value [p : (& Phase)]) : Phase
  (match p
    [(Configured) (Configured)]
    [(Opening) (Opening)]
    [(EnvPending) (EnvPending)]
    [(ExecPending) (ExecPending)]
    [(Running) (Running)]
    [(Closing) (Closing)]))

;: Inspect the request or closure phase without advancing the engine.
(define (phase [s : (& Session)]) : Phase
  (phase-value (& s.core.phase)))

;: Bound peer display metadata before scanning UTF-8.
(define (valid-text? [text : (& str)] [limit : i64]) : bool
  (and
    (<= (string.string-length text) limit)
    (match (utf8.validate text)
      [(utf8.Valid) true]
      [_ false])))

;: Accept RFC 4254 signal names or a printable extension with one interior @.
(define (valid-signal? [name : (& str)] [limit : i64]) : bool
  (let
    [n (string.string-length name)]
    [i : i64 0]
    [at : i64 -1]
    (when (or (= n 0) (> n limit)) (return false))
    (when
      (or
        (string.eq name "ABRT")
        (string.eq name "ALRM")
        (string.eq name "FPE")
        (string.eq name "HUP")
        (string.eq name "ILL")
        (string.eq name "INT")
        (string.eq name "KILL")
        (string.eq name "PIPE")
        (string.eq name "QUIT")
        (string.eq name "SEGV")
        (string.eq name "TERM")
        (string.eq name "USR1")
        (string.eq name "USR2"))
      (return true))
    (while (< i n)
      (let
        [c (cast (string.char-at name i) : i64)]
        (when (or (< c 33) (> c 126)) (return false))
        (when (= c 64) (when (>= at 0) (return false)) (set! at i)))
      (set! i (+ i 1)))
    (and (> at 0) (< at (- n 1)))))

;: Poison a channel on an illegal event or malformed semantic field.
(define (invalid) : Decision
  (Stop (ProtocolError) (Idle)))

;: End a session whose configured resource budget was spent.
(define (exhausted) : Decision
  (Stop (ResourceLimit) (Idle)))

;: Complete the observation without a send.
(define (quiet) : Decision
  (Progress (Idle)))

;: Start the new phase deadline at the latest observed time.
(define (enter! [c : (&mut Core)] [p : Phase]) : unit
  (set! c.phase p)
  (set! c.since c.now))

;: Test whether the exec reply authorized local input.
(define (running? [p : (& Phase)]) : bool
  (match p
    [(Running) true]
    [_ false]))

;: Test whether confirmation has bound the remote sender number.
(define (bound? [p : (& Phase)]) : bool
  (match p
    [(Configured) false]
    [(Opening) false]
    [_ true]))

;: Issue the one correlated exec request.
(define (send-exec! [c : (&mut Core)]) : Decision
  (set! c.exec-sent true)
  (set! c.awaiting-reply true)
  (enter! c (ExecPending))
  (Progress (SendExec c.remote (string.copy (& c.command)))))

;: Advertise acknowledged bytes while the peer can still send.
(define (adjust! [c : (&mut Core)]) : Decision
  (let
    [n c.pending-credit]
    (when (or (= n 0) c.flags.peer-eof c.flags.local-close) (return (quiet)))
    (set! c.pending-credit 0)
    (set! c.receive-window (+ c.receive-window n))
    (Progress (SendAdjust c.remote n))))

;: Send at most one bounded stdin packet, or EOF after the queue drains.
(define (drain! [c : (&mut Core)]) : Decision
  (let
    [n
      (math.i64-min
        c.input-count
        (math.i64-min
          c.send-window
          (math.i64-min
            c.peer-max
            (math.i64-min c.limits.chunk (- c.limits.send-payload 9)))))]
    (when
      (> n 0)
      (let
        [data (buf.with-capacity n)]
        [i : i64 0]
        (while (< i n)
          (set! data (buf.push data (array-ref c.input c.input-start)))
          (set! c.input-start (% (+ c.input-start 1) c.limits.stdin-cap))
          (set! i (+ i 1)))
        (set! c.input-count (- c.input-count n))
        (set! c.send-window (- c.send-window n))
        (return (Progress (SendData c.remote data)))))
    (when
      (and (= c.input-count 0) c.flags.input-ended (not c.flags.local-eof))
      (set! c.flags.local-eof true)
      (return (Progress (SendEof c.remote))))
    (quiet)))

;: Check a semantic buffer extent before borrowing its live bytes.
(define (valid-buffer? [data : (& buf.ByteBuf)]) : bool
  (bounded? (buf.len data) (buf.capacity data)))

;: Charge one shared window and append ordinary or extended data in receive order.
(define (receive! [c : (&mut Core)] [stream : Stream] [data : (& buf.ByteBuf)]) : Decision
  (let
    [n (buf.len data)]
    (when
      (or
        c.flags.peer-eof
        (not (valid-buffer? data))
        (> n c.receive-window)
        (> n c.limits.max-packet))
      (return (invalid)))
    (when (> n c.remaining-bytes) (return (exhausted)))
    (enqueue! (&mut c.output) stream (buf.as-bytes data))
    (set! c.remaining-bytes (- c.remaining-bytes n))
    (set! c.receive-window (- c.receive-window n))
    (quiet)))

;: Validate a durable prefix, freeing storage and accumulating exact window credit.
(define (ack! [c : (&mut Core)] [stream : Stream] [sequence : i64] [n : i64]) : Decision
  (let
    [q (queue-for (& c.output) stream)]
    [i : i64 0]
    [slot q.head]
    (when
      (or
        (not c.flags.accepted)
        (<= n 0)
        (> n q.count)
        (> n c.limits.chunk)
        (!= (array-ref c.output.sequences slot) sequence))
      (return (invalid)))
    ;; Acknowledgments can cover only a prefix of one observable run.
    (while (< i n)
      (when
        (!= (array-ref c.output.sequences slot) (+ sequence i))
        (return (invalid)))
      (set! slot (cast (array-ref c.output.links slot) : i64))
      (set! i (+ i 1)))
    (discard! (&mut c.output) stream n)
    (when (= c.pending-credit 0) (set! c.credit-since c.now))
    (set! c.pending-credit (+ c.pending-credit n))
    (if (or
      (= c.receive-window 0)
      (>= c.pending-credit c.limits.adjust-threshold))
      (adjust! c)
      (quiet))))

;: Validate recipient and handshake state before dispatching channel traffic.
(define (channel! [c : (&mut Core)] [id : u32] [event : ChannelEvent]) : Decision
  (when (!= id c.local) (return (Stop (WrongRecipient) (Idle))))
  ;; Confirmation and refusal bind the one pending open. No channel control
  ;; other than its reply can precede binding the peer's sender number.
  (match event
    [(Confirmed remote window packet suffix)
      (when
        (not
          (match c.phase
            [(Opening) true]
            [_ false]))
        (return (Stop (LateReply) (Idle))))
      (when (or (!= suffix 0) (= packet 0)) (return (invalid)))
      (set! c.remote remote)
      (set! c.send-window (cast window : i64))
      (set! c.peer-max (cast packet : i64))
      (match (& c.env)
        [(NoEnv) (send-exec! c)]
        [(SetEnv name value)
          (let
            [action (SendEnv remote (string.copy name) (string.copy value))]
            (set! c.env (NoEnv))
            (set! c.awaiting-reply true)
            (enter! c (EnvPending))
            (Progress action))])]
    [(OpenFailure code text language)
      (when
        (not
          (match c.phase
            [(Opening) true]
            [_ false]))
        (return (Stop (LateReply) (Idle))))
      (when
        (not
          (and
            (valid-text? (& text) c.limits.metadata-cap)
            (valid-text? (& language) c.limits.metadata-cap)))
        (return (invalid)))
      (Stop (OpenRefused (cast code : i64) text language) (Idle))]
    [_ (established! c event)]))

;: Apply flow, request and closure events to the bound channel.
(define (established! [c : (&mut Core)] [event : ChannelEvent]) : Decision
  (when
    (not (bound? (& c.phase)))
    (return
      (match event
        [(RequestReply _) (Stop (UnexpectedReply) (Idle))]
        [_ (invalid)])))
  ;; Replies alone advance env/exec. Output and connection control share
  ;; this dispatch so none of them can inadvertently pop the request slot.
  (match event
    [(RequestReply ok)
      (when (not c.awaiting-reply) (return (Stop (LateReply) (Idle))))
      (set! c.awaiting-reply false)
      (when c.flags.local-close (return (quiet)))
      (if c.exec-sent
        (if ok
          (begin
            (set! c.flags.accepted true)
            (enter! c (Running))
            (quiet))
          (refuse! c (RefusedExec)))
        (if ok
          (send-exec! c)
          (refuse! c (RefusedEnv))))]
    [(Adjustment amount)
      (let
        [n (cast amount : i64)]
        (when (> n (- 4294967295 c.send-window)) (return (invalid)))
        (set! c.send-window (+ c.send-window n))
        (if (and (> n 0) (running? (& c.phase)))
          (drain! c)
          (quiet)))]
    [(Output stream data) (receive! c stream (& data))]
    [(PeerEof)
      (when c.flags.peer-eof (return (invalid)))
      (set! c.flags.peer-eof true)
      (quiet)]
    [(PeerClose)
      (let
        [action
          (if c.flags.local-close
            (Idle)
            (SendClose c.remote))]
        (set! c.flags.peer-close true)
        (set! c.flags.local-close true)
        (Stop
          (match c.close-cause
            [(CancelledClose) (Cancelled)]
            [(RefusedEnv) (EnvRefused)]
            [(RefusedExec) (ExecRefused)]
            [(NormalClose)
              (if c.flags.accepted
                (Complete)
                (MissingReply (phase-value (& c.phase))))])
          action))]
    [(ExitStatus reply code)
      (when (or reply c.has-exit (not c.exec-sent)) (return (invalid)))
      (set! c.has-exit true)
      (set! c.exit (Status (cast code : i64)))
      (quiet)]
    [(ExitSignal reply name core-dumped text language)
      (when
        (or
          reply
          c.has-exit
          (not c.exec-sent)
          (not (valid-signal? (& name) c.limits.metadata-cap))
          (not (valid-text? (& text) c.limits.metadata-cap))
          (not (valid-text? (& language) c.limits.metadata-cap)))
        (return (invalid)))
      (set! c.has-exit true)
      (set! c.exit (Signal name core-dumped text language))
      (quiet)]
    [(UnknownRequest reply n)
      (when (not (bounded? n c.limits.metadata-cap)) (return (invalid)))
      (if reply
        (Progress (ChannelFailure c.remote))
        (quiet))]
    [_ (invalid)]))

;: Begin the close handshake while retaining refusal and partial output.
(define (refuse! [c : (&mut Core)] [cause : CloseCause]) : Decision
  (set! c.close-cause cause)
  (set! c.flags.local-close true)
  (enter! c (Closing))
  (Progress (SendClose c.remote)))

;: Admit stdin against remaining queue space and the aggregate transfer budget.
(define (application-input! [c : (&mut Core)] [data : (& buf.ByteBuf)]) : Decision
  (when
    (or
      (not (running? (& c.phase)))
      c.flags.input-ended
      (not (valid-buffer? data)))
    (return (invalid)))
  (let
    [n (buf.len data)]
    [i : i64 0]
    (when
      (or (> n (- c.limits.stdin-cap c.input-count)) (> n c.remaining-bytes))
      (return (exhausted)))
    (while (< i n)
      (let
        [slot (% (+ c.input-start c.input-count i) c.limits.stdin-cap)]
        (set! (array-ref c.input slot) (buf.ref data i)))
      (set! i (+ i 1)))
    (set! c.input-count (+ c.input-count n))
    (set! c.remaining-bytes (- c.remaining-bytes n))
    (drain! c)))

;: Expire elapsed deadlines or flush pending credit on the first later observation.
(define (observe! [c : (&mut Core)] [now : i64]) : Decision
  (when (< now c.now) (return (invalid)))
  (set! c.now now)
  (let
    [elapsed (- now c.since)]
    (when
      (or
        (>= now c.limits.overall-deadline)
        (match c.phase
          [(Running) false]
          [(Closing) (>= elapsed c.limits.close-time)]
          [_ (>= elapsed c.limits.phase-time)]))
      (return (Stop (TimedOut (phase-value (& c.phase))) (Idle))))
    (if (> now c.credit-since)
      (adjust! c)
      (quiet))))

;: At most one cancellation changes state or emits sends. Repeated local
;: cancellation observations are inert even after ordinary work is exhausted.
(define (cancel! [c : (&mut Core)]) : Decision
  (set! c.close-cause (CancelledClose))
  (when (not (bound? (& c.phase))) (return (Stop (Cancelled) (Idle))))
  (set! c.flags.local-close true)
  (let
    [send-eof (and c.flags.accepted (not c.flags.local-eof))]
    (enter! c (Closing))
    (if send-eof
      (begin
        (set! c.flags.local-eof true)
        (Pair (SendEof c.remote) (SendClose c.remote)))
      (Progress (SendClose c.remote)))))

;: Charge one operation and apply one semantic input.
(define (transition! [c : (&mut Core)] [event : Event]) : Decision
  ;; An existing close owns its outcome and deadline. Repeated cancellation
  ;; cannot consume the budget for observations while awaiting the peer.
  (when
    (and
      c.flags.local-close
      (match (& event)
        [(Cancel) true]
        [_ false]))
    (return (quiet)))
  ;; Reserve teardown progress after a data or control flood. Cancellation
  ;; can issue one close attempt. Peer close and disconnect terminate.
  (when
    (= c.remaining-events 0)
    (return
      (match event
        [(Channel id (PeerEof)) (channel! c id (PeerEof))]
        [(Channel id (PeerClose)) (channel! c id (PeerClose))]
        [(Cancel) (cancel! c)]
        [(Disconnect) (Stop (Disconnected) (Idle))]
        [_ (exhausted)])))
  (set! c.remaining-events (- c.remaining-events 1))
  ;; One injected observation yields at most two ordered sends.
  (match event
    [(Start)
      (when
        (not
          (match c.phase
            [(Configured) true]
            [_ false]))
        (return (invalid)))
      (enter! c (Opening))
      (Progress (SendOpen c.local c.limits.window c.limits.max-packet))]
    [(Channel id message) (channel! c id message)]
    [(GlobalRequest reply n)
      (when (not (bounded? n c.limits.metadata-cap)) (return (invalid)))
      (if reply
        (Progress (GlobalFailure))
        (quiet))]
    [(GlobalReply) (Stop (UnexpectedReply) (Idle))]
    [(PeerOpen sender n)
      (when (not (bounded? n c.limits.metadata-cap)) (return (invalid)))
      (Progress (DenyOpen sender 1))]
    [(Disconnect) (Stop (Disconnected) (Idle))]
    [(Cancel) (cancel! c)]
    [(Observe now) (observe! c now)]
    [(Stdin data) (application-input! c (& data))]
    [(EndInput)
      (when
        (or (not (running? (& c.phase))) c.flags.input-ended)
        (return (invalid)))
      (set! c.flags.input-ended true)
      (drain! c)]
    [(Poll)
      (if (running? (& c.phase))
        (drain! c)
        (quiet))]
    [(Close)
      (when
        (or
          (not (running? (& c.phase)))
          (> c.input-count 0)
          (and c.flags.input-ended (not c.flags.local-eof)))
        (return (invalid)))
      (set! c.flags.local-close true)
      (enter! c (Closing))
      (Progress (SendClose c.remote))]
    [(Consumed stream first n) (ack! c stream first n)]))

;: Consume the unique session and return the next state and ordered sends.
(define (drive [s : Session] [event : Event]) : Step
  (match (transition! (&mut s.core) event)
    [(Progress a) (Continue s (Actions a (Idle)))]
    [(Pair a b) (Continue s (Actions a b))]
    [(Stop reason a)
      (Terminal
        (Result
          reason
          s.core.close-cause
          s.core.flags
          s.core.exit
          s.core.output)
        (Actions a (Idle)))]))