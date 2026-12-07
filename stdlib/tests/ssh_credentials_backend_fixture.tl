;# A typed, independently registered backend for the public conformance test.
(import stdlib.atomic)
(import stdlib.byte_buf as buf)
(import stdlib.ssh_credentials as credentials)

(defenum Behavior
  (EmitOnce)
  (EmitTwice)
  (FailEnumeration))

(defstruct Context
  (:lifetimes r)
  (closes (& r atomic.AtomicI64Buffer))
  (public-key buf.ByteBuf)
  (signature buf.ByteBuf)
  (behavior Behavior))

(define (enumerate!
  [context : (&mut (Context r))]
  [sink : (&mut (credentials.IdentitySink ctl cancel-life))]) : credentials.Status
  (match context.behavior
    [(FailEnumeration)
      ;; Ignore the first work failure and an invalid offer, then claim success.
      (let
        [_ignored-status (credentials.enumeration-checkpoint! sink 8192)]
        unit)
      (let
        [_ignored-status
          (credentials.admit-identity!
            sink
            -1
            (buf.as-bytes (& context.public-key))
            (One Ed25519))]
        unit)
      Done]
    [_
      (credentials.admit-identity!
        sink
        4
        (buf.as-bytes (& context.public-key))
        (One Ed25519))]))

(define (sign!
  [context : (&mut (Context r))]
  [source : i64]
  [algorithm : credentials.SignatureAlgorithm]
  [preimage : (& bytes)]
  [sink : (&mut (credentials.SignSink ctl cancel-life))]) : credentials.Status
  (unless
    (and
      (= source 4)
      (= (buf.bytes-length preimage) 1)
      (= (buf.bytes-ref preimage 0) (cast 42 : u8)))
    (return (Failed Corrupt)))
  (let
    [_ignored-status
      (credentials.admit-signature!
        sink
        algorithm
        (buf.as-bytes (& context.signature)))]
    unit)
  (let
    [_ignored-status
      (match context.behavior
        [(EmitTwice)
          (let
            [_ignored-status
              (credentials.admit-signature!
                sink
                Ed25519
                (buf.as-bytes (& context.signature)))]
            unit)
          (credentials.signing-checkpoint! sink 8192)]
        [_ credentials.Status.Done])]
    unit)
  Done)

(define (close! [context : (&mut (Context r))]) : credentials.Status
  (atomic.atomic-i64-add! context.closes 0 1)
  (Failed Locked))