(import stdlib.byte_buf)
(import stdlib.net)
(import stdlib.net.ip)
(import stdlib.test)
(import stdlib.net_fake as fake)
(import stdlib.tests.net_conformance as conformance)

(define (fixture) : conformance.Fixture
  (conformance.Fixture
    (fake.adapter (fake.new))
    fake.script!
    fake.calls
    fake.set-clock!
    fake.queue!
    fake.last-token
    fake.max-wait
    fake.written-sum))

(define (transfer-dispatch
  [context : i64]
  [req : net.NetRequest]
  [buffer : byte_buf.ByteBuf]) : net.NetReply
  (if conformance.transfer-active?
    (let
      [step
        (conformance.current-transfer
          req.operation
          (match req.operation
            [(or (Write) (SendTo) (Read) (ReceiveFrom)) buffer.len]
            [_ 0]))]
      (match req.operation
        [(or (Write) (SendTo))
          (unsafe
            (conformance.check-write
              step
              (ptr-cast (__tl_array-data buffer.slots) : (Ptr u8))))]
        [(ReceiveFrom) (fake.queue! context req.token step.result)]
        [_ unit])
      (fake.script!
        context
        req.operation
        (fake.calls context req.operation)
        step.result)
      (let
        [reply (fake.dispatch context req buffer)]
        ;; Publish progress only after the fake has run its cancellation check.
        (conformance.advance-transfer)
        reply))
    (fake.dispatch context req buffer)))

(define (transfer-adapter) : net.NetAdapter
  (net.NetAdapter (fake.new) fake.now-ms transfer-dispatch))

(define (main) : i64
  (test.assert-true
    (net.status-ok?
      (net.validate-address (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))))
    "port zero is valid")
  (test.assert-true
    (not
      (net.status-ok?
        (net.validate-address
          (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) -1)))))
    "negative port rejected")
  (conformance.run fixture)
  (conformance.run-tcp-transfers (transfer-adapter) (conformance.endpoint))
  (conformance.run-udp-transfers (transfer-adapter) (conformance.endpoint))
  42)