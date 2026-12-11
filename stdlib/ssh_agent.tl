;# RFC 9987 identity enumeration and signing over a caller-selected local agent.
;# Connect with a checked platform adapter and peer policy, then give this
;# provider exclusive use of that client connection through its lifetime.
;#
;# Pass an explicit address to `endpoint`, or supply the presence and value of
;# a caller-authorized SSH_AUTH_SOCK lookup to `auth-sock`. These helpers only
;# validate and copy bounded names. Pass the selected endpoint to
;# `local_ipc.connect` with the platform adapter and an explicit peer policy.
;# Inspect `local_ipc.connection-result` for the detailed, typed setup outcome.
;# On Linux use `local_ipc_linux.adapter` with the expected socket owner and
;# forbidden permission bits, and require the expected peer credentials. The
;# caller should choose a path in a directory controlled by the trusted owner.
;# On Windows use `local_ipc_windows.adapter` with the expected server PID and
;# session policy, and a pipe whose server and security descriptor the caller
;# trusts. The name and reported metadata alone do not authenticate the agent.
;#
;# After `open`, use the ordinary credential enumerate, identity-view, sign,
;# and close transitions. One request is in flight on the exclusive connection
;# borrow. Each transfer checks the shared work budget, deadline and cancellation
;# between bounded local IPC slices. A desynchronized stream is retired and
;# cancellation closes only the borrowed client connection. RFC 9987's single
;# failure packet maps to Refused, including when a locked agent uses that reply.
;# An EOF at a frame boundary maps to Stale. Truncated frames map to Corrupt.
;#
;# Key comments are length-checked then discarded. The snapshot contains only
;# canonical public key blobs and the common credential metadata. Ed25519,
;# RSA-SHA2-256 and RSA-SHA2-512 signatures are verified against the selected
;# key and exact preimage before admission. Frame buffers with
;# preimages, comments or signatures are wiped before leaving their scope.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_rsa_core as rsa)
(import stdlib.crypto_rsa_verify as rsav)
(import stdlib.local_ipc as ipc)
(import stdlib.iterator)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_key_blob as key)
(import stdlib.ssh_wire_core as wire)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.crypto_random as random)

;: Maximum bytes of the frame body, including its message type.
(define frame-max : i64
  262144)

;: Maximum bytes of one agent comment. Comments are discarded.
(define comment-max : i64
  1024)

;: Explicit address or the value of SSH_AUTH_SOCK supplied under caller policy.
;: None represents an authorized lookup that found no variable.
(defenum EndpointResult
  (:must-use)
  (Endpoint ipc.LocalIpcEndpoint)
  (EndpointUnset)
  (EndpointInvalid))

;: Validate a candidate before copying it. The caller chooses its source and
;: may pass an authorized SSH_AUTH_SOCK value here without any fallback lookup.
(define (endpoint [address : (& str)]) : EndpointResult
  (let
    [unix (ipc.unix-path-valid? address)]
    (unless
      (or unix (ipc.windows-pipe-valid? address))
      (return EndpointInvalid))
    (for [i (iterator.range 0 (string.string-length address))]
      (let
        [c (cast (string.string-ref address i) : i64)]
        (when (or (< c 32) (= c 127)) (return EndpointInvalid))))
    (Endpoint
      (if unix
        (ipc.LocalIpcEndpoint.UnixPath (string.copy address))
        (ipc.LocalIpcEndpoint.WindowsPipe (string.copy address))))))

;: Select a caller-authorized SSH_AUTH_SOCK value. An empty value is invalid.
(define (auth-sock [present : bool] [value : (& str)]) : EndpointResult
  (if present
    (endpoint value)
    EndpointUnset))

;: Checked public keys with available verifiers. EmptyKey is the zero value
;: for unused vector slots and cannot be returned by successful key admission.
(defenum VerificationKey
  (EmptyKey)
  (EdKey (Box ed.Ed25519PublicKey))
  (RsaKey (Box rsa.RsaPublicKey)))

;: Checked public key or a redacted credential failure.
(defenum KeyCheck
  (:must-use)
  (Checked VerificationKey)
  (Rejected credentials.Failure))

;: Reserve bounded work for strict Ed25519 public-key validation.
(define ed-key-work : i64
  65536)

;: Reserve bounded work for the fixed-width Ed25519 verification equation.
(define ed-signature-work : i64
  131072)

;: Validate the public key for later use. Reserve work before the fixed
;: Ed25519 validation or the RSA modulus setup of 64 doublings per limb,
;: charging four limb passes per doubling for the update and reductions.
(define (check-public-key
  [parsed : key.PublicKey]
  [frame : (& bytes)]
  [sink : (&mut (credentials.IdentitySink ctl cancel-life))]) : KeyCheck
  (match parsed
    [(Ed25519 q)
      (match (credentials.enumeration-checkpoint! sink ed-key-work)
        [(Failed why) (return (Rejected why))]
        [(Done) unit])
      (match (ed.public-key-parse (wire.span-bytes frame (& q)))
        [(Ed25519KeyOk public) (Checked (EdKey (box public)))]
        [_ (Rejected Corrupt)])]
    [(Rsa e n)
      (when
        (> n.magnitude.count rsa.rsa-maximum-modulus-bytes)
        (return (Rejected Corrupt)))
      (let
        [limbs (/ (+ n.magnitude.count 3) 4)]
        (match (credentials.enumeration-checkpoint!
          sink
          (* 256 (* limbs limbs)))
          [(Failed why) (return (Rejected why))]
          [(Done) unit])
        (match (rsa.parse-public-key
          (wire.span-bytes frame (& n.magnitude))
          (wire.span-bytes frame (& e.magnitude)))
          [(OkRsaPublicKey public) (Checked (RsaKey (box public)))]
          [_ (Rejected Corrupt)]))]
    [(OtherFormat _) (Rejected Unsupported)]))

;: Reserve the selected verifier's arithmetic and one pass over the message.
(define (verification-work
  [public : (& VerificationKey)]
  [message-length : i64]) : i64
  (+
    message-length
    (match public
      [(EmptyKey) 0]
      [(EdKey _) ed-signature-work]
      [(RsaKey rsa-key)
        (let
          [limbs (/ (rsa.modulus-class-bits (& (deref rsa-key))) 32)]
          (*
            4
            (*
              (rsa.public-exponentiation-multiplication-count
                (& (deref rsa-key)))
              (* limbs limbs))))])))

;: Verify the canonical signature with the selected, validated key and algorithm.
(define (signature-valid?
  [public : (& VerificationKey)]
  [algorithm : (& credentials.SignatureAlgorithm)]
  [preimage : (& bytes)]
  [signature : (& bytes)]) : bool
  (match algorithm
    ;; Ed25519 verifies outside the scratch arena: #11241.
    [(Ed25519)
      (match public
        [(EdKey pk)
          (match (ed.verify (deref pk) preimage signature)
            [(Ed25519Valid) true]
            [_ false])]
        [_ false])]
    [(RsaSha256)
      (with-arena
        scratch
        (match public
          [(RsaKey pk)
            (match (rsav.verify-pkcs1
              (& (rsav.RsaSha256))
              (& (deref pk))
              preimage
              signature)
              [(RsaVerifyOk) true]
              [_ false])]
          [_ false]))]
    [(RsaSha512)
      (with-arena
        scratch
        (match public
          [(RsaKey pk)
            (match (rsav.verify-pkcs1
              (& (rsav.RsaSha512))
              (& (deref pk))
              preimage
              signature)
              [(RsaVerifyOk) true]
              [_ false])]
          [_ false]))]))

;: The exact canonical key and signature width for a backend identity slot.
(defstruct AgentKey
  (blob buf.ByteBuf)
  (width i64)
  (public VerificationKey))

(import (vector.vector AgentKey core) as keys)

;: Exclusive connection borrow and bounded public-key snapshot for dispatch.
(defstruct Context
  (:lifetimes r)
  (connection (&mut r ipc.LocalIpcConnection) (:opaque))
  (limits credentials.Limits (:opaque))
  (keys keys.Vec (:opaque)))

;: Translate only stable IPC classifications. Partial frames are corrupt even
;: when the reason a read stopped was orderly peer shutdown.
(define (transfer-status [transfer : ipc.LocalIpcTransfer] [frame-start : bool]) : credentials.Status
  (match transfer.status
    [(Ok) Done]
    [(Err error)
      (Failed
        (match error.kind
          [(Canceled) Canceled]
          [(TimedOut) Deadline]
          [(Closed) Stale]
          [(PeerClosed)
            (if (and frame-start (= transfer.count 0))
              Stale
              Corrupt)]
          [(or (ResourceExhausted) (WorkExhausted)) ResourceLimit]
          [(or (PermissionDenied) (PolicyRejected)) Refused]
          [(or (AdapterCorrupt) (InvalidRange) (InvalidEndpoint)) Corrupt]
          [_ Unavailable]))]))

;: Translate an explicit close result through the common failure categories.
(define (agent-close! [context : (&mut c (Context r))]) : credentials.Status
  (transfer-status
    (ipc.LocalIpcTransfer 0 (ipc.close! context.connection) 0)
    true))

;: Transfer one range with the caller's deadline, cancellation and work budget.
(define (transfer!
  [context : (&mut (Context r))]
  [buffer : (&mut buf.ByteBuf)]
  [budget : (credentials.WorkBudget work ctl cancel-life)]
  [writing : bool]
  [frame-start : bool]) : credentials.Status
  (let
    [length (buf.len buffer)]
    [reserve
      (if (< length 120)
        (+ (* 2 length) 16)
        256)]
    (match (credentials.work-checkpoint! (&mut budget) reserve)
      [(Failed why) (return (Failed why))]
      [(Done) unit])
    (let
      [deadline (credentials.work-deadline-ms (& budget))]
      [cancel : (ipc.LocalIpcCancel cancel-life)
        (AtomicFlag (credentials.work-cancellation (& budget)))]
      [allowance (+ reserve (credentials.work-remaining (& budget)))]
      [result
        (if writing
          (ipc.write-all-with-cancel!
            context.connection
            (buf.as-bytes buffer)
            0
            length
            deadline
            (& cancel)
            allowance)
          (ipc.read-exact-with-cancel!
            context.connection
            (buf.as-mut-bytes buffer)
            0
            length
            deadline
            (& cancel)
            allowance))]
      [extra (- (- allowance result.work-left) reserve)]
      (match (credentials.work-checkpoint!
        (&mut budget)
        (if (> extra 0)
          extra
          0))
        [(Failed why) (Failed why)]
        [(Done) (transfer-status result frame-start)]))))

;: Wipe transient frame or signature storage before it leaves scope.
(define (wipe-buffer [buffer : buf.ByteBuf]) : unit
  (random.wipe! (buf.as-mut-bytes (&mut buffer))))

;: Allocate a bounded buffer with all bytes initially zero.
(define (zero-buffer [length : i64]) : buf.ByteBuf
  (buf.from-array (__tl_make-array u8 length)))

;: Compare exact public blobs, including length and interior zeros.
(define (duplicate-key? [context : (& c (Context r))] [blob : (& bytes)]) : bool
  (let
    [items : (& c (Slice AgentKey)) (keys.view (& context.keys))]
    (for [index (iterator.range 0 (length items))]
      (when
        (credentials.same-preimage?
          (buf.as-bytes (& (array-ref items index).blob))
          blob)
        (return true)))
    false))

;: RFC 9987 uses the same one-byte failure reply for refused and locked agents.
(define (unexpected-response [response : (& bytes)] [kind : i64]) : credentials.Status
  (Failed
    (if (and (= kind 5) (= (buf.bytes-length response) 1))
      Refused
      Corrupt)))

;: Decode one bounded response and admit its ordered keys through the common sink.
(define (admit-identities!
  [context : (&mut c (Context r))]
  [response : (& frame bytes)]
  [sink : (&mut (credentials.IdentitySink ctl cancel-life))]) : credentials.Status
  (let
    [decoder (wire.decoder-new response)]
    [kind (wire.decoder-byte! (&mut decoder) response)]
    (unless (= kind 12) (return (unexpected-response response kind)))
    (let
      [count (wire.decoder-uint32! (&mut decoder) response)]
      [limits (wire.default-limits)]
      (when decoder.failed (return (Failed Corrupt)))
      (when (> count context.limits.identities) (return (Failed ResourceLimit)))
      (for [index (iterator.range 0 count)]
        (let
          [span
            (wire.decoder-string!
              (&mut decoder)
              response
              context.limits.blob-bytes)]
          [_comment (wire.decoder-string! (&mut decoder) response comment-max)]
          (when decoder.failed (return (Failed Corrupt)))
          (let
            [blob : (& frame bytes) (wire.span-bytes response (& span))]
            (match (credentials.enumeration-checkpoint!
              sink
              (* (+ index 1) span.count))
              [(Failed why) (return (Failed why))]
              [(Done) unit])
            (match (key.key-blob response (& span) (& limits))
              [(InvalidKey _) (return (Failed Corrupt))]
              [(Key parsed)
                (let
                  [width : i64
                    (match parsed.key
                      [(Ed25519 _) 64]
                      [(Rsa _ modulus) modulus.magnitude.count]
                      [(OtherFormat _) 0])]
                  [algorithms : credentials.Algorithms
                    (match parsed.key
                      [(Ed25519 _) (One Ed25519)]
                      [_ (Two RsaSha512 RsaSha256)])]
                  (when (= width 0) (continue))
                  (when (duplicate-key? context blob) (return (Failed Corrupt)))
                  (match (credentials.admit-identity!
                    sink
                    (keys.len (& context.keys))
                    blob
                    algorithms)
                    [(Failed why) (return (Failed why))]
                    [(Done)
                      (match (check-public-key parsed.key response sink)
                        [(Rejected why) (return (Failed why))]
                        [(Checked public)
                          (keys.push-ref!
                            (&mut context.keys)
                            (AgentKey (buf.from-bytes blob) width public))])]))]))))
      (wire.decoder-finish! (&mut decoder))
      (if decoder.failed
        (Failed Corrupt)
        Done))))

;: Enumerate once through the common credential driver.
(define (agent-enumerate!
  [context : (&mut c (Context r))]
  [sink : (&mut (credentials.IdentitySink ctl cancel-life))]) : credentials.Status
  (let
    [request (wire.push-byte (wire.push-uint32 (buf.with-capacity 5) 1) 11)]
    [header (zero-buffer 4)]
    (match (transfer!
      context
      (&mut request)
      (credentials.enumeration-budget sink)
      true
      true)
      [(Failed why) (return (Failed why))]
      [(Done) unit])
    (match (transfer!
      context
      (&mut header)
      (credentials.enumeration-budget sink)
      false
      true)
      [(Failed why) (return (Failed why))]
      [(Done) unit])
    (let
      [length (wire.read-be (buf.as-bytes (& header)) 0 4)]
      (when (or (= length 0) (> length frame-max)) (return (Failed Corrupt)))
      (match (credentials.enumeration-checkpoint! sink length)
        [(Failed why) (return (Failed why))]
        [(Done) unit])
      (with
        ([response (zero-buffer length) wipe-buffer])
        (match (transfer!
          context
          (&mut response)
          (credentials.enumeration-budget sink)
          false
          false)
          [(Failed why) (Failed why)]
          [(Done) (admit-identities! context (buf.as-bytes (& response)) sink)])))))

;: Admit the bytes only after proving the signature over the exact request.
(define (admit-verified!
  [public : (& VerificationKey)]
  [preimage : (& bytes)]
  [algorithm : credentials.SignatureAlgorithm]
  [signature : (& bytes)]
  [sink : (&mut (credentials.SignSink ctl cancel-life))]) : credentials.Status
  (match (credentials.signing-checkpoint! sink 0)
    [(Failed why) (return (Failed why))]
    [(Done) unit])
  (if (signature-valid? public (& algorithm) preimage signature)
    (credentials.admit-signature! sink algorithm signature)
    (Failed Corrupt)))

;: Decode one nested signature and canonicalize a shorter positive RSA value.
(define (admit-response!
  [response : (& frame bytes)]
  [algorithm : credentials.SignatureAlgorithm]
  [identity : (& AgentKey)]
  [preimage : (& bytes)]
  [sink : (&mut (credentials.SignSink ctl cancel-life))]) : credentials.Status
  (let
    [decoder (wire.decoder-new response)]
    [kind (wire.decoder-byte! (&mut decoder) response)]
    (unless (= kind 14) (return (unexpected-response response kind)))
    (let
      [width identity.width]
      [span (wire.decoder-string! (&mut decoder) response (+ width 20))]
      [limits (wire.default-limits)]
      (wire.decoder-finish! (&mut decoder))
      (when decoder.failed (return (Failed Corrupt)))
      (match (key.signature-blob response (& span) (& limits))
        [(InvalidSignature _) (Failed Corrupt)]
        [(Signature parsed)
          (unless
            (wire.span-equals?
              response
              (& parsed.algorithm)
              (credentials.algorithm-name
                (credentials.copy-algorithm (& algorithm))))
            (return (Failed Corrupt)))
          (let
            [length parsed.signature.count]
            [signature : (& frame bytes)
              (wire.span-bytes response (& parsed.signature))]
            (cond
              [(= length width)
                (admit-verified!
                  (& identity.public)
                  preimage
                  algorithm
                  signature
                  sink)]
              [(or
                  (= length 0)
                  (> length width)
                  (= (credentials.algorithm-index (& algorithm)) 0))
                (Failed Corrupt)]
              [else
                (let
                  [nonzero : i64 0]
                  (for [i (iterator.range 0 length)]
                    (set!
                      nonzero
                      (bit-or nonzero (cast (buf.bytes-ref signature i) : i64))))
                  (when (= nonzero 0) (return (Failed Corrupt)))
                  (match (credentials.signing-checkpoint! sink width)
                    [(Failed why) (return (Failed why))]
                    [(Done) unit])
                  (with
                    ([normalized
                        (buf.append-bytes
                          (zero-buffer (- width length))
                          signature)
                        wipe-buffer])
                    (admit-verified!
                      (& identity.public)
                      preimage
                      algorithm
                      (buf.as-bytes (& normalized))
                      sink)))]))]))))

;: RFC 9987 signing flags for the selected algorithm.
(define (sign-flags [algorithm : (& credentials.SignatureAlgorithm)]) : i64
  (match algorithm
    [(Ed25519) 0]
    [(RsaSha256) 2]
    [(RsaSha512) 4]))

;: Sign the exact supplied bytes for a previously admitted key.
(define (agent-sign!
  [context : (&mut c (Context r))]
  [source : i64]
  [algorithm : credentials.SignatureAlgorithm]
  [preimage : (& bytes)]
  [sink : (&mut (credentials.SignSink ctl cancel-life))]) : credentials.Status
  (unless (ipc.connection-open? context.connection) (return (Failed Stale)))
  (unless
    (and (>= source 0) (< source (keys.len (& context.keys))))
    (return (Failed Corrupt)))
  (let
    [flags (sign-flags (& algorithm))]
    [items : (& c (Slice AgentKey)) (keys.view (& context.keys))]
    [width (array-ref items source).width]
    [payload
      (+ 13 (+ (array-ref items source).blob.len (buf.bytes-length preimage)))]
    [header (zero-buffer 4)]
    (when (> payload frame-max) (return (Failed ResourceLimit)))
    (match (credentials.signing-checkpoint!
      sink
      (+
        (+ payload 4)
        (verification-work
          (& (array-ref items source).public)
          (buf.bytes-length preimage))))
      [(Failed why) (return (Failed why))]
      [(Done) unit])
    (with
      ([request
          (wire.push-uint32
            (wire.push-string
              (wire.push-string
                (wire.push-byte
                  (wire.push-uint32 (buf.with-capacity (+ payload 4)) payload)
                  13)
                (buf.as-bytes (& (array-ref items source).blob)))
              preimage)
            flags)
          wipe-buffer])
      (match (transfer!
        context
        (&mut request)
        (credentials.signing-budget sink)
        true
        true)
        [(Failed why)
          (credentials.retire-signing! sink)
          (return (Failed why))]
        [(Done) unit]))
    (match (transfer!
      context
      (&mut header)
      (credentials.signing-budget sink)
      false
      true)
      [(Failed why)
        (credentials.retire-signing! sink)
        (return (Failed why))]
      [(Done) unit])
    (let
      [length (wire.read-be (buf.as-bytes (& header)) 0 4)]
      (when
        (or (= length 0) (> length frame-max) (> length (+ width 25)))
        (return (Failed Corrupt)))
      (match (credentials.signing-checkpoint! sink length)
        [(Failed why)
          (credentials.retire-signing! sink)
          (return (Failed why))]
        [(Done) unit])
      (with
        ([response (zero-buffer length) wipe-buffer])
        (match (transfer!
          context
          (&mut response)
          (credentials.signing-budget sink)
          false
          false)
          [(Failed why)
            (credentials.retire-signing! sink)
            (Failed why)]
          [(Done)
            (let
              [keys : (& c (Slice AgentKey)) (keys.view (& context.keys))]
              (admit-response!
                (buf.as-bytes (& response))
                algorithm
                (& (array-ref keys source))
                preimage
                sink))])))))

(import (credentials.backend
  stdlib.ssh_agent
  (adapter.Context r)
  adapter.agent-enumerate!
  adapter.agent-sign!
  adapter.agent-close!
  stdlib.ssh_agent.provider) as provider)

;: Register an already checked client connection with the common driver.
;: The provider borrows it exclusively and closes it on retirement.
(define (open
  [connection : (&mut r ipc.LocalIpcConnection)]
  [limits : credentials.Limits]) : (provider.OpenResult r)
  (match (ipc.connection-result connection)
    [(Err error)
      (match (transfer-status (ipc.LocalIpcTransfer 0 (Err error) 0) true)
        [(Failed why) (OpenFailed why)]
        [_ (OpenFailed Corrupt)])]
    [(Ok)
      (unless (ipc.connection-open? connection) (return (OpenFailed Stale)))
      (unless
        (credentials.limits-valid? (& limits))
        (let
          [_closed (ipc.close! connection)]
          unit)
        (return (OpenFailed ResourceLimit)))
      (provider.open (context connection (& limits)) limits)]))

;: The registration context over a checked client connection, for a backend
;: registered outside this module, such as an `ssh_key_login.login` module.
;: Check `local_ipc.connection-result` first; `open` registers it directly.
(define (context
  [connection : (&mut r ipc.LocalIpcConnection)]
  [limits : (& credentials.Limits)]) : (Context r)
  (Context
    connection
    (credentials.copy-limits limits)
    (keys.with-capacity limits.identities)))

;: Enumerate the agent's public identities and freeze the common snapshot.
(define (enumerate!
  [owner : (&mut (provider.Provider r))]
  [control : (&mut (credentials.CallControl cancel-life))]) : credentials.Status
  (provider.enumerate! owner control))

;: Borrow the frozen common credential snapshot.
(define (identity-view [owner : (& p (provider.Provider r))]) : (&
    p
    (Slice credentials.Identity))
  (provider.identity-view owner))

;: Sign with a live token using the common credential contract.
(define (sign!
  [owner : (&mut (provider.Provider r))]
  [token : credentials.IdentityToken]
  [algorithm : credentials.SignatureAlgorithm]
  [preimage : (& bytes)]
  [control : (&mut (credentials.CallControl cancel-life))]) : credentials.SignResult
  (provider.sign! owner token algorithm preimage control))

;: Retire every token and close the client connection.
(define (close! [owner : (&mut (provider.Provider r))]) : credentials.Status
  (provider.close! owner))

;: Discharge lexical cleanup for the generated provider owner.
(define (release-provider [owner : (provider.Provider r)]) : unit
  (provider.release-provider owner))

;: Discharge lexical cleanup for an uninspected registration result.
(define (drop-open-result [result : (provider.OpenResult r)]) : unit
  (provider.drop-open-result result))