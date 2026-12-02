(import stdlib.byte_buf)
(import stdlib.net)

;; An adapter cannot return caller-owned storage to the shared pool with a forged receipt.
(define (forge [buffer : byte_buf.ByteBuf]) : unit
  (net.return-transfer!
    (net.TransferReceipt (net.transfer-pool) 0 net.datagram-max)
    buffer))

(define (main) : i64
  42)