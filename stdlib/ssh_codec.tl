;# Contextual SSH-2 payload codecs. The caller selects the negotiated method,
;# reply shape and EXT_INFO transition. Spans index the accepted payload.
;# For clear packets, retain the reader until done with the message. For
;# sealed packets, authenticate and open the body before calling decode.
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_message_fields as f)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.ssh_channel_bodies as ch)
(import stdlib.ssh_kex as kex)
(import stdlib.ssh_userauth as auth)
(import stdlib.ssh_key_blob as blob)

;: Selections from the caller’s state machine. Set forward-port-reply only for the reply to a zero-port forwarding request. Enable open-confirmation-extension only when the channel type permits extra confirmation data.
(defstruct Context
  (ext-info bool)
  (curve25519 bool)
  (public-key-probe bool)
  (forward-port-reply bool)
  (open-confirmation-extension bool))

;: Start with all method-private decoders and transition-specific extensions disabled.
(define (initial-context) : Context
  (Context false false false false false))

;: One SSH payload in wire field order. Construct outgoing spans over a caller-owned source view. For decoded KEXINIT and signed requests, retain the raw spans for transcript operations.
(defenum Message
  ;; reason, description, language.
  (Disconnect i64 wire.SshSpan wire.SshSpan)
  ;; data.
  (Ignore wire.SshSpan)
  ;; sequence.
  (Unimplemented i64)
  ;; display, message, language.
  (Debug bool wire.SshSpan wire.SshSpan)
  ;; service.
  (ServiceRequest wire.SshSpan)
  ;; service.
  (ServiceAccept wire.SshSpan)
  ;; extensions.
  (ExtInfo kex.Extensions)
  ;; init.
  (KexInit kex.KexInit)
  (NewKeys)
  ;; client-point.
  (EcdhInit wire.SshSpan)
  ;; host-key, server-point, signature.
  (EcdhReply wire.SshSpan wire.SshSpan wire.SshSpan)
  ;; request.
  (UserauthRequest auth.Request)
  ;; methods, partial.
  (UserauthFailure wire.SshNameList bool)
  (UserauthSuccess)
  ;; banner, language.
  (UserauthBanner wire.SshSpan wire.SshSpan)
  ;; algorithm, key.
  (PublicKeyOk wire.SshSpan wire.SshSpan)
  ;; reply, body.
  (GlobalRequest bool ch.GlobalRequest)
  ;; data.
  (GlobalSuccess wire.SshSpan)
  ;; port.
  (ForwardPort i64)
  (GlobalFailure)
  ;; sender, window, maximum, kind.
  (ChannelOpen i64 i64 i64 ch.ChannelKind)
  ;; recipient, sender, window, maximum, suffix.
  (OpenConfirmation i64 i64 i64 i64 wire.SshSpan)
  ;; recipient, reason, description, language.
  (OpenFailure i64 i64 wire.SshSpan wire.SshSpan)
  ;; recipient, increment.
  (WindowAdjust i64 i64)
  ;; recipient, data.
  (ChannelData i64 wire.SshSpan)
  ;; recipient, data-type, data.
  (ExtendedData i64 i64 wire.SshSpan)
  ;; recipient.
  (Eof i64)
  ;; recipient.
  (Close i64)
  ;; recipient, reply, body.
  (ChannelRequest i64 bool ch.ChannelRequest)
  ;; recipient.
  (ChannelSuccess i64)
  ;; recipient.
  (ChannelFailure i64)
  ;; number, body.
  (Unknown i64 wire.SshSpan))

;: One accepted payload, with distinct disconnect and unknown-number results. Malformed carries the first error offset in the payload.
(defenum Result
  (:must-use)
  (Frame Message)
  (PeerDisconnect i64 wire.SshSpan wire.SshSpan)
  (UnknownMessage i64 wire.SshSpan)
  (Malformed wire.SshWireError))

;: Stream consumption for clear framing. Complete carries the consumed count, sequence and payload result. PacketError carries a framing error.
(defenum Step
  (:must-use)
  (NeedMore i64)
  (Complete i64 i64 Result)
  (PacketError wire.SshWireError))

;: Whether this code has a typed grammar in the selected context. EXT_INFO always has a grammar and requires transition authorization.
(define (recognized? [number : i64] [ctx : (& Context)]) : bool
  (or
    (and (>= number 1) (<= number 7))
    (= number 20)
    (= number 21)
    (and ctx.curve25519 (or (= number 30) (= number 31)))
    (and (>= number 50) (<= number 53))
    (and ctx.public-key-probe (= number 60))
    (and (>= number 80) (<= number 82))
    (and (>= number 90) (<= number 100))))

;: Read the body after the message number. The outer decoder checks exact completion.
(define (read-message!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [ctx : (& Context)]
  [number : i64]) : Message
  (cond
    [(= number 1)
      (Disconnect
        (wire.decoder-uint32! d v)
        (f.text! d v lim.max-string-bytes)
        (wire.decoder-string! d v lim.max-string-bytes))]
    [(= number 2) (Ignore (wire.decoder-string! d v lim.max-string-bytes))]
    [(= number 3) (Unimplemented (wire.decoder-uint32! d v))]
    [(= number 4)
      (Debug
        (wire.decoder-boolean! d v)
        (f.text! d v lim.max-string-bytes)
        (wire.decoder-string! d v lim.max-string-bytes))]
    [(= number 5) (ServiceRequest (f.name! d v lim.max-string-bytes))]
    [(= number 6) (ServiceAccept (f.name! d v lim.max-string-bytes))]
    [(= number 7)
      (unless ctx.ext-info (wire.decoder-fail! d f.error-context 0))
      (ExtInfo (kex.read-extensions! d v lim))]
    [(= number 20) (KexInit (kex.read-init! d v lim))]
    [(= number 21) (NewKeys)]
    [(and (= number 30) ctx.curve25519)
      (EcdhInit (wire.decoder-string! d v lim.max-string-bytes))]
    [(and (= number 31) ctx.curve25519)
      (EcdhReply
        (wire.decoder-string! d v lim.max-string-bytes)
        (wire.decoder-string! d v lim.max-string-bytes)
        (wire.decoder-string! d v lim.max-string-bytes))]
    [(= number 50) (UserauthRequest (auth.read-request! d v lim false))]
    [(= number 51)
      (UserauthFailure
        (wire.decoder-name-list! d v lim)
        (wire.decoder-boolean! d v))]
    [(= number 52) (UserauthSuccess)]
    [(= number 53)
      (UserauthBanner
        (f.text! d v lim.max-string-bytes)
        (wire.decoder-string! d v lim.max-string-bytes))]
    [(and (= number 60) ctx.public-key-probe)
      (PublicKeyOk (f.name! d v lim.max-string-bytes) (auth.read-key! d v lim))]
    [(= number 80)
      (let
        [name (f.name! d v lim.max-string-bytes)]
        [reply (wire.decoder-boolean! d v)]
        (GlobalRequest reply (ch.read-global-request! d v lim name)))]
    [(and (= number 81) (not ctx.forward-port-reply))
      (GlobalSuccess (f.rest! d))]
    [(= number 81) (ForwardPort (wire.decoder-uint32! d v))]
    [(= number 82) (GlobalFailure)]
    [(= number 90)
      (let
        [name (f.name! d v lim.max-string-bytes)]
        [sender (wire.decoder-uint32! d v)]
        [window (wire.decoder-uint32! d v)]
        [maximum (wire.decoder-uint32! d v)]
        (ChannelOpen sender window maximum (ch.read-channel-kind! d v lim name)))]
    [(= number 91)
      (OpenConfirmation
        (wire.decoder-uint32! d v)
        (wire.decoder-uint32! d v)
        (wire.decoder-uint32! d v)
        (wire.decoder-uint32! d v)
        (if ctx.open-confirmation-extension
          (f.rest! d)
          (wire.SshSpan d.pos 0)))]
    [(= number 92)
      (OpenFailure
        (wire.decoder-uint32! d v)
        (wire.decoder-uint32! d v)
        (f.text! d v lim.max-string-bytes)
        (wire.decoder-string! d v lim.max-string-bytes))]
    [(= number 93)
      (WindowAdjust (wire.decoder-uint32! d v) (wire.decoder-uint32! d v))]
    [(= number 94)
      (ChannelData
        (wire.decoder-uint32! d v)
        (wire.decoder-string! d v lim.max-string-bytes))]
    [(= number 95)
      (ExtendedData
        (wire.decoder-uint32! d v)
        (wire.decoder-uint32! d v)
        (wire.decoder-string! d v lim.max-string-bytes))]
    [(= number 96) (Eof (wire.decoder-uint32! d v))]
    [(= number 97) (Close (wire.decoder-uint32! d v))]
    [(= number 98)
      (let
        [recipient (wire.decoder-uint32! d v)]
        [name (f.name! d v lim.max-string-bytes)]
        [reply (wire.decoder-boolean! d v)]
        (ChannelRequest
          recipient
          reply
          (ch.read-channel-request! d v lim name reply)))]
    [(= number 99) (ChannelSuccess (wire.decoder-uint32! d v))]
    [(= number 100) (ChannelFailure (wire.decoder-uint32! d v))]
    [else (Unknown number (f.rest! d))]))

;: Decode exactly one complete, clear or authenticated payload. All returned spans index the supplied view.
(define (decode
  [v : (& bytes)]
  [ctx : (& Context)]
  [lim : (& wire.SshWireLimits)]) : Result
  (unless
    (and
      (wire.limits-valid? lim)
      (<= (buf.bytes-length v) lim.max-packet-length))
    (return (Malformed (wire.SshWireError wire.error-length-range 0))))
  (let
    [d (wire.decoder-new v)]
    [number (wire.decoder-byte! (&mut d) v)]
    [message (read-message! (&mut d) v lim ctx number)]
    (wire.decoder-finish! (&mut d))
    (if d.failed
      (Malformed d.error)
      (match message
        [(Disconnect code desc lang) (PeerDisconnect code desc lang)]
        [(Unknown code suffix) (UnknownMessage code suffix)]
        [_ (Frame message)]))))

;: Consume at most one clear packet. Complete reports bytes consumed from this
;: chunk, packet sequence and a result whose spans index packet-reader-payload.
(define (next-clear!
  [reader : (&mut wire.SshPacketReader)]
  [chunk : (& bytes)]
  [ctx : (& Context)]) : Step
  (unless
    (= (wire.mode-tag-length (& reader.mode)) 0)
    (return
      (PacketError (wire.SshWireError f.error-context reader.stream-offset))))
  (match (wire.packet-reader-next! reader chunk)
    [(SshPacketNeedMore n) (NeedMore n)]
    [(SshPacketFailed e) (PacketError e)]
    [(SshPacketComplete n)
      (Complete
        n
        (wire.packet-reader-sequence reader)
        (decode (wire.packet-reader-payload reader) ctx (& reader.limits)))]))

;: Measure or write the wire number and fields for one typed payload.
(define (write-message!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [ctx : (& Context)]
  [message : (& Message)]) : unit
  (match message
    [(Disconnect reason description language)
      (f.integer! w 1 1)
      (f.integer! w reason 4)
      (f.part! w v (& description) true lim.max-string-bytes)
      (f.part! w v (& language) true lim.max-string-bytes)]
    [(Ignore data)
      (f.integer! w 2 1)
      (f.part! w v (& data) true lim.max-string-bytes)]
    [(Unimplemented sequence)
      (f.integer! w 3 1)
      (f.integer! w sequence 4)]
    [(Debug display message language)
      (f.integer! w 4 1)
      (f.flag! w display)
      (f.part! w v (& message) true lim.max-string-bytes)
      (f.part! w v (& language) true lim.max-string-bytes)]
    [(ServiceRequest service)
      (f.integer! w 5 1)
      (f.part! w v (& service) true lim.max-string-bytes)]
    [(ServiceAccept service)
      (f.integer! w 6 1)
      (f.part! w v (& service) true lim.max-string-bytes)]
    [(ExtInfo extensions)
      (f.integer! w 7 1)
      (kex.write-extensions! w v lim (& extensions))]
    [(KexInit init)
      (f.integer! w 20 1)
      (kex.write-init! w v lim (& init))]
    [(NewKeys) (f.integer! w 21 1)]
    [(EcdhInit client-point)
      (unless ctx.curve25519 (f.reject! w f.error-context))
      (f.integer! w 30 1)
      (f.part! w v (& client-point) true lim.max-string-bytes)]
    [(EcdhReply host-key server-point signature)
      (unless ctx.curve25519 (f.reject! w f.error-context))
      (f.integer! w 31 1)
      (f.part! w v (& host-key) true lim.max-string-bytes)
      (f.part! w v (& server-point) true lim.max-string-bytes)
      (f.part! w v (& signature) true lim.max-string-bytes)]
    [(UserauthRequest request)
      (f.integer! w 50 1)
      (auth.write-request! w v (& request) lim)]
    [(UserauthFailure methods partial)
      (f.integer! w 51 1)
      (f.part! w v (& methods.data) true lim.max-name-list-bytes)
      (f.flag! w partial)]
    [(UserauthSuccess) (f.integer! w 52 1)]
    [(UserauthBanner banner language)
      (f.integer! w 53 1)
      (f.part! w v (& banner) true lim.max-string-bytes)
      (f.part! w v (& language) true lim.max-string-bytes)]
    [(PublicKeyOk algorithm key)
      (unless ctx.public-key-probe (f.reject! w f.error-context))
      (f.integer! w 60 1)
      (f.part! w v (& algorithm) true lim.max-string-bytes)
      (f.part! w v (& key) true lim.max-string-bytes)]
    [(GlobalRequest reply body)
      (f.integer! w 80 1)
      (ch.write-global-request! w v lim (& body) true)
      (f.flag! w reply)
      (ch.write-global-request! w v lim (& body) false)]
    [(GlobalSuccess data)
      (when ctx.forward-port-reply (f.reject! w f.error-context))
      (f.integer! w 81 1)
      (f.part! w v (& data) false lim.max-packet-length)]
    [(ForwardPort port)
      (when (not ctx.forward-port-reply) (f.reject! w f.error-context))
      (f.integer! w 81 1)
      (f.integer! w port 4)]
    [(GlobalFailure) (f.integer! w 82 1)]
    [(ChannelOpen sender window maximum kind)
      (f.integer! w 90 1)
      (ch.write-channel-kind! w v lim (& kind) true)
      (f.integer! w sender 4)
      (f.integer! w window 4)
      (f.integer! w maximum 4)
      (ch.write-channel-kind! w v lim (& kind) false)]
    [(OpenConfirmation recipient sender window maximum suffix)
      (f.integer! w 91 1)
      (f.integer! w recipient 4)
      (f.integer! w sender 4)
      (f.integer! w window 4)
      (f.integer! w maximum 4)
      (f.part! w v (& suffix) false lim.max-packet-length)]
    [(OpenFailure recipient reason description language)
      (f.integer! w 92 1)
      (f.integer! w recipient 4)
      (f.integer! w reason 4)
      (f.part! w v (& description) true lim.max-string-bytes)
      (f.part! w v (& language) true lim.max-string-bytes)]
    [(WindowAdjust recipient increment)
      (f.integer! w 93 1)
      (f.integer! w recipient 4)
      (f.integer! w increment 4)]
    [(ChannelData recipient data)
      (f.integer! w 94 1)
      (f.integer! w recipient 4)
      (f.part! w v (& data) true lim.max-string-bytes)]
    [(ExtendedData recipient data-type data)
      (f.integer! w 95 1)
      (f.integer! w recipient 4)
      (f.integer! w data-type 4)
      (f.part! w v (& data) true lim.max-string-bytes)]
    [(Eof recipient)
      (f.integer! w 96 1)
      (f.integer! w recipient 4)]
    [(Close recipient)
      (f.integer! w 97 1)
      (f.integer! w recipient 4)]
    [(ChannelRequest recipient reply body)
      (f.integer! w 98 1)
      (f.integer! w recipient 4)
      (ch.write-channel-request! w v lim (& body) true)
      (f.flag! w reply)
      (ch.write-channel-request! w v lim (& body) false)]
    [(ChannelSuccess recipient)
      (f.integer! w 99 1)
      (f.integer! w recipient 4)]
    [(ChannelFailure recipient)
      (f.integer! w 100 1)
      (f.integer! w recipient 4)]
    [(Unknown number body)
      (when (recognized? number ctx) (f.reject! w f.error-context))
      (f.integer! w number 1)
      (f.part! w v (& body) false lim.max-packet-length)]))

;: An owned encoded buffer, or the first rejected field.
(defenum Encoded
  (:must-use)
  (Payload buf.ByteBuf)
  (EncodeError wire.SshWireError))

;: Construct from typed fields whose spans index source. Validation uses the
;: receive grammar, including nested blobs, named request bodies and context.
(define (encode
  [message : (& Message)]
  [source : (& bytes)]
  [ctx : (& Context)]
  [lim : (& wire.SshWireLimits)]) : Encoded
  (unless
    (wire.limits-valid? lim)
    (return (EncodeError (wire.SshWireError wire.error-length-range 0))))
  (let
    [w
      (f.Writer
        (buf.new)
        0
        lim.max-packet-length
        false
        false
        (wire.SshWireError 0 0))]
    (write-message! (&mut w) source lim ctx message)
    (when w.failed (return (EncodeError w.error)))
    (set! w.out (buf.with-capacity w.size))
    (set! w.size 0)
    (set! w.emit true)
    (write-message! (&mut w) source lim ctx message)
    (match (decode (buf.as-bytes (& w.out)) ctx lim)
      [(Malformed e) (EncodeError e)]
      [_ (Payload w.out)])))

;: Encode a complete TRUE public-key request through the key blob, ready to sign.
(define (signed-prefix
  [fields : (& auth.PublicKeyFields)]
  [source : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : Encoded
  (unless
    (wire.limits-valid? lim)
    (return (EncodeError (wire.SshWireError wire.error-length-range 0))))
  (let
    [w
      (f.Writer
        (buf.new)
        0
        lim.max-packet-length
        false
        false
        (wire.SshWireError 0 0))]
    (for [pass (iterator.range 0 2)]
      (when
        (= pass 1)
        (set! w.out (buf.with-capacity w.size))
        (set! w.size 0)
        (set! w.emit true))
      (f.integer! (&mut w) 50 1)
      (auth.write-prefix! (&mut w) source fields true lim.max-string-bytes)
      (when w.failed (return (EncodeError w.error))))
    (match (auth.check-prefix (buf.as-bytes (& w.out)) lim)
      [(SshWireErr e) (EncodeError e)]
      [(SshWireOk) (Payload w.out)])))

;: Prepend the SSH string containing the first session ID to the exact supplied TRUE prefix.
(define (signing-data
  [session-id : (& bytes)]
  [prefix : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : Encoded
  (match (auth.check-prefix prefix lim)
    [(SshWireErr e) (return (EncodeError e))]
    [(SshWireOk) unit])
  (let
    [n (buf.bytes-length session-id)]
    (when
      (> n lim.max-string-bytes)
      (return (EncodeError (wire.SshWireError wire.error-length-range 0))))
    (Payload
      (buf.append-bytes
        (wire.push-string
          (buf.with-capacity (+ (+ 4 n) (buf.bytes-length prefix)))
          session-id)
        prefix))))

;: Append the validated signature blob as one SSH string to the original TRUE prefix.
(define (finish-signed
  [prefix : (& bytes)]
  [signature : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : Encoded
  (match (auth.check-prefix prefix lim)
    [(SshWireErr e) (return (EncodeError e))]
    [(SshWireOk) unit])
  (let
    [n (buf.bytes-length signature)]
    [start (buf.bytes-length prefix)]
    (when
      (or
        (> n lim.max-string-bytes)
        (> (+ 4 n) (- lim.max-packet-length start)))
      (return (EncodeError (wire.SshWireError wire.error-length-range start))))
    (match (blob.signature-blob signature (& (wire.SshSpan 0 n)) lim)
      [(InvalidSignature e)
        (EncodeError (wire.SshWireError e.code (+ (+ start 4) e.offset)))]
      [(Signature _)
        (Payload
          (wire.push-string
            (buf.append-bytes (buf.with-capacity (+ start (+ 4 n))) prefix)
            signature))])))