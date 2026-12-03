;# RFC 4254 request and channel-open bodies. Unknown names retain their exact suffix.
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_message_fields as f)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)

;: Typed session request suffixes. Unknown requests retain the original name and bytes.
(defenum ChannelRequest
  ;; term, columns, rows, pixel-width, pixel-height, modes.
  (Pty wire.SshSpan i64 i64 i64 i64 wire.SshSpan)
  ;; single, protocol, cookie, screen.
  (X11Request bool wire.SshSpan wire.SshSpan i64)
  ;; variable, value.
  (Environment wire.SshSpan wire.SshSpan)
  (Shell)
  ;; command.
  (Exec wire.SshSpan)
  ;; subsystem.
  (Subsystem wire.SshSpan)
  ;; columns, rows, pixel-width, pixel-height.
  (WindowChange i64 i64 i64 i64)
  ;; enabled.
  (FlowControl bool)
  ;; signal.
  (Signal wire.SshSpan)
  ;; status.
  (ExitStatus i64)
  ;; signal, core, explanation, language.
  (ExitSignal wire.SshSpan bool wire.SshSpan wire.SshSpan)
  ;; name, suffix.
  (OtherChannelRequest wire.SshSpan wire.SshSpan))

;: Recognized wire names for channel request dispatch.
(defenum ChannelRequestName
  (PtyReqName)
  (X11ReqName)
  (EnvName)
  (ShellName)
  (ExecName)
  (SubsystemName)
  (WindowChangeName)
  (XonXoffName)
  (SignalName)
  (ExitStatusName)
  (ExitSignalName)
  (OtherChannelRequestName))

;: Identify a bounded wire name without converting it to text.
(define (channel-request-id [v : (& bytes)] [name : (& wire.SshSpan)]) : ChannelRequestName
  (cond
    [(wire.span-equals? v name "pty-req") (PtyReqName)]
    [(wire.span-equals? v name "x11-req") (X11ReqName)]
    [(wire.span-equals? v name "env") (EnvName)]
    [(wire.span-equals? v name "shell") (ShellName)]
    [(wire.span-equals? v name "exec") (ExecName)]
    [(wire.span-equals? v name "subsystem") (SubsystemName)]
    [(wire.span-equals? v name "window-change") (WindowChangeName)]
    [(wire.span-equals? v name "xon-xoff") (XonXoffName)]
    [(wire.span-equals? v name "signal") (SignalName)]
    [(wire.span-equals? v name "exit-status") (ExitStatusName)]
    [(wire.span-equals? v name "exit-signal") (ExitSignalName)]
    [else (OtherChannelRequestName)]))

;: RFC 4254 carries the X11 authorization cookie as a hexadecimal string.
(define (read-x11-cookie!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [max : i64]) : wire.SshSpan
  (let
    [cookie (wire.decoder-string! d v max)]
    (unless
      (= (% cookie.count 2) 0)
      (wire.decoder-fail! d f.error-field cookie.start))
    (for [i (iterator.range 0 cookie.count)]
      (let
        [at (+ cookie.start i)]
        [c (cast (buf.bytes-ref v at) : i64)]
        (unless
          (or
            (and (>= c 48) (<= c 57))
            (and (>= c 65) (<= c 70))
            (and (>= c 97) (<= c 102)))
          (wire.decoder-fail! d f.error-field at))))
    cookie))

;: Validate the bounded RFC 4254 mode stream. Future opcodes stop parsing
;: because their operand width is unknown. Preserve the whole string span.
(define (read-modes! [d : (&mut wire.SshDecoder)] [v : (& bytes)] [max : i64]) : wire.SshSpan
  (let
    [modes (wire.decoder-string! d v max)]
    [cursor (wire.decoder-sub (& modes))]
    (unless
      d.failed
      (while (not cursor.failed)
        (let
          [opcode (wire.decoder-byte! (&mut cursor) v)]
          (cond
            [(= opcode 0)
              (wire.decoder-finish! (&mut cursor))
              (break)]
            [(>= opcode 160) (break)]
            [else
              (wire.decoder-take! (&mut cursor) 4)
              unit])))
      (when
        cursor.failed
        (wire.decoder-fail! d cursor.error.code cursor.error.offset)))
    modes))

;: Decode the type-specific fields after the common envelope.
(define (read-channel-request!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [name : wire.SshSpan]
  [reply : bool]) : ChannelRequest
  (let
    [id (channel-request-id v (& name))]
    (match id
      [(PtyReqName)
        (Pty
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v)
          (wire.decoder-uint32! d v)
          (wire.decoder-uint32! d v)
          (wire.decoder-uint32! d v)
          (read-modes! d v lim.max-string-bytes))]
      [(X11ReqName)
        (X11Request
          (wire.decoder-boolean! d v)
          (wire.decoder-string! d v lim.max-string-bytes)
          (read-x11-cookie! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v))]
      [(EnvName)
        (Environment
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-string! d v lim.max-string-bytes))]
      [(ShellName) (Shell)]
      [(ExecName) (Exec (wire.decoder-string! d v lim.max-string-bytes))]
      [(SubsystemName) (Subsystem (f.name! d v lim.max-string-bytes))]
      [(WindowChangeName)
        (when reply (wire.decoder-fail! d f.error-field (- d.pos 1)))
        (WindowChange
          (wire.decoder-uint32! d v)
          (wire.decoder-uint32! d v)
          (wire.decoder-uint32! d v)
          (wire.decoder-uint32! d v))]
      [(XonXoffName)
        (when reply (wire.decoder-fail! d f.error-field (- d.pos 1)))
        (FlowControl (wire.decoder-boolean! d v))]
      [(SignalName)
        (when reply (wire.decoder-fail! d f.error-field (- d.pos 1)))
        (Signal (f.name! d v lim.max-string-bytes))]
      [(ExitStatusName)
        (when reply (wire.decoder-fail! d f.error-field (- d.pos 1)))
        (ExitStatus (wire.decoder-uint32! d v))]
      [(ExitSignalName)
        (when reply (wire.decoder-fail! d f.error-field (- d.pos 1)))
        (ExitSignal
          (f.name! d v lim.max-string-bytes)
          (wire.decoder-boolean! d v)
          (f.text! d v lim.max-string-bytes)
          (wire.decoder-string! d v lim.max-string-bytes))]
      [(OtherChannelRequestName) (OtherChannelRequest name (f.rest! d))])))

;: Write the name before the common envelope fields, or the suffix after them.
(define (write-channel-request!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [body : (& ChannelRequest)]
  [name-only : bool]) : unit
  (match body
    [(Pty term columns rows pixel-width pixel-height modes)
      (if name-only
        (f.literal! w "pty-req" lim.max-string-bytes)
        (begin
          (f.part! w v (& term) true lim.max-string-bytes)
          (f.integer! w columns 4)
          (f.integer! w rows 4)
          (f.integer! w pixel-width 4)
          (f.integer! w pixel-height 4)
          (f.part! w v (& modes) true lim.max-string-bytes)))]
    [(X11Request single protocol cookie screen)
      (if name-only
        (f.literal! w "x11-req" lim.max-string-bytes)
        (begin
          (f.flag! w single)
          (f.part! w v (& protocol) true lim.max-string-bytes)
          (f.part! w v (& cookie) true lim.max-string-bytes)
          (f.integer! w screen 4)))]
    [(Environment variable value)
      (if name-only
        (f.literal! w "env" lim.max-string-bytes)
        (begin
          (f.part! w v (& variable) true lim.max-string-bytes)
          (f.part! w v (& value) true lim.max-string-bytes)))]
    [(Shell)
      (if name-only
        (f.literal! w "shell" lim.max-string-bytes)
        unit)]
    [(Exec command)
      (if name-only
        (f.literal! w "exec" lim.max-string-bytes)
        (f.part! w v (& command) true lim.max-string-bytes))]
    [(Subsystem subsystem)
      (if name-only
        (f.literal! w "subsystem" lim.max-string-bytes)
        (f.part! w v (& subsystem) true lim.max-string-bytes))]
    [(WindowChange columns rows pixel-width pixel-height)
      (if name-only
        (f.literal! w "window-change" lim.max-string-bytes)
        (begin
          (f.integer! w columns 4)
          (f.integer! w rows 4)
          (f.integer! w pixel-width 4)
          (f.integer! w pixel-height 4)))]
    [(FlowControl enabled)
      (if name-only
        (f.literal! w "xon-xoff" lim.max-string-bytes)
        (f.flag! w enabled))]
    [(Signal signal)
      (if name-only
        (f.literal! w "signal" lim.max-string-bytes)
        (f.part! w v (& signal) true lim.max-string-bytes))]
    [(ExitStatus status)
      (if name-only
        (f.literal! w "exit-status" lim.max-string-bytes)
        (f.integer! w status 4))]
    [(ExitSignal signal core explanation language)
      (if name-only
        (f.literal! w "exit-signal" lim.max-string-bytes)
        (begin
          (f.part! w v (& signal) true lim.max-string-bytes)
          (f.flag! w core)
          (f.part! w v (& explanation) true lim.max-string-bytes)
          (f.part! w v (& language) true lim.max-string-bytes)))]
    [(OtherChannelRequest name suffix)
      (if name-only
        (begin
          (when
            (f.valid-span? v (& name))
            (match (channel-request-id v (& name))
              [(OtherChannelRequestName) unit]
              [_ (f.reject! w f.error-field)]))
          (f.part! w v (& name) true lim.max-string-bytes))
        (f.part! w v (& suffix) false lim.max-packet-length))]))

;: Type-specific channel-open fields following the common flow-control parameters.
(defenum ChannelKind
  (Session)
  ;; origin, port.
  (X11 wire.SshSpan i64)
  ;; address, port, origin, origin-port.
  (ForwardedTcp wire.SshSpan i64 wire.SshSpan i64)
  ;; address, port, origin, origin-port.
  (DirectTcp wire.SshSpan i64 wire.SshSpan i64)
  ;; name, suffix.
  (OtherChannelKind wire.SshSpan wire.SshSpan))

;: Recognized wire names for channel kind dispatch.
(defenum ChannelKindName
  (SessionName)
  (X11Name)
  (ForwardedTcpipName)
  (DirectTcpipName)
  (OtherChannelKindName))

;: Identify a bounded wire name without converting it to text.
(define (channel-kind-id [v : (& bytes)] [name : (& wire.SshSpan)]) : ChannelKindName
  (cond
    [(wire.span-equals? v name "session") (SessionName)]
    [(wire.span-equals? v name "x11") (X11Name)]
    [(wire.span-equals? v name "forwarded-tcpip") (ForwardedTcpipName)]
    [(wire.span-equals? v name "direct-tcpip") (DirectTcpipName)]
    [else (OtherChannelKindName)]))

;: Decode the type-specific fields after the common envelope.
(define (read-channel-kind!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [name : wire.SshSpan]) : ChannelKind
  (let
    [id (channel-kind-id v (& name))]
    (match id
      [(SessionName) (Session)]
      [(X11Name)
        (X11
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v))]
      [(ForwardedTcpipName)
        (ForwardedTcp
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v)
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v))]
      [(DirectTcpipName)
        (DirectTcp
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v)
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v))]
      [(OtherChannelKindName) (OtherChannelKind name (f.rest! d))])))

;: Write the name before the common envelope fields, or the suffix after them.
(define (write-channel-kind!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [body : (& ChannelKind)]
  [name-only : bool]) : unit
  (match body
    [(Session)
      (if name-only
        (f.literal! w "session" lim.max-string-bytes)
        unit)]
    [(X11 origin port)
      (if name-only
        (f.literal! w "x11" lim.max-string-bytes)
        (begin
          (f.part! w v (& origin) true lim.max-string-bytes)
          (f.integer! w port 4)))]
    [(ForwardedTcp address port origin origin-port)
      (if name-only
        (f.literal! w "forwarded-tcpip" lim.max-string-bytes)
        (begin
          (f.part! w v (& address) true lim.max-string-bytes)
          (f.integer! w port 4)
          (f.part! w v (& origin) true lim.max-string-bytes)
          (f.integer! w origin-port 4)))]
    [(DirectTcp address port origin origin-port)
      (if name-only
        (f.literal! w "direct-tcpip" lim.max-string-bytes)
        (begin
          (f.part! w v (& address) true lim.max-string-bytes)
          (f.integer! w port 4)
          (f.part! w v (& origin) true lim.max-string-bytes)
          (f.integer! w origin-port 4)))]
    [(OtherChannelKind name suffix)
      (if name-only
        (begin
          (when
            (f.valid-span? v (& name))
            (match (channel-kind-id v (& name))
              [(OtherChannelKindName) unit]
              [_ (f.reject! w f.error-field)]))
          (f.part! w v (& name) true lim.max-string-bytes))
        (f.part! w v (& suffix) false lim.max-packet-length))]))

;: Port forwarding requests or the complete suffix of another global request.
(defenum GlobalRequest
  ;; address, port.
  (TcpForward wire.SshSpan i64)
  ;; address, port.
  (CancelForward wire.SshSpan i64)
  ;; name, suffix.
  (OtherGlobalRequest wire.SshSpan wire.SshSpan))

;: Recognized wire names for global request dispatch.
(defenum GlobalRequestName
  (TcpipForwardName)
  (CancelTcpipForwardName)
  (OtherGlobalRequestName))

;: Identify a bounded wire name without converting it to text.
(define (global-request-id [v : (& bytes)] [name : (& wire.SshSpan)]) : GlobalRequestName
  (cond
    [(wire.span-equals? v name "tcpip-forward") (TcpipForwardName)]
    [(wire.span-equals? v name "cancel-tcpip-forward") (CancelTcpipForwardName)]
    [else (OtherGlobalRequestName)]))

;: Decode the type-specific fields after the common envelope.
(define (read-global-request!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [name : wire.SshSpan]) : GlobalRequest
  (let
    [id (global-request-id v (& name))]
    (match id
      [(TcpipForwardName)
        (TcpForward
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v))]
      [(CancelTcpipForwardName)
        (CancelForward
          (wire.decoder-string! d v lim.max-string-bytes)
          (wire.decoder-uint32! d v))]
      [(OtherGlobalRequestName) (OtherGlobalRequest name (f.rest! d))])))

;: Write the name before the common envelope fields, or the suffix after them.
(define (write-global-request!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [body : (& GlobalRequest)]
  [name-only : bool]) : unit
  (match body
    [(TcpForward address port)
      (if name-only
        (f.literal! w "tcpip-forward" lim.max-string-bytes)
        (begin
          (f.part! w v (& address) true lim.max-string-bytes)
          (f.integer! w port 4)))]
    [(CancelForward address port)
      (if name-only
        (f.literal! w "cancel-tcpip-forward" lim.max-string-bytes)
        (begin
          (f.part! w v (& address) true lim.max-string-bytes)
          (f.integer! w port 4)))]
    [(OtherGlobalRequest name suffix)
      (if name-only
        (begin
          (when
            (f.valid-span? v (& name))
            (match (global-request-id v (& name))
              [(OtherGlobalRequestName) unit]
              [_ (f.reject! w f.error-field)]))
          (f.part! w v (& name) true lim.max-string-bytes))
        (f.part! w v (& suffix) false lim.max-packet-length))]))