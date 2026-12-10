;; #10635: ssh_aes128_gcm.seal! and open! only store inline non-allocation
;; usage scalars/enums and raw u8 bytes via ptr-write!, so calling them under
;; with-scratch must succeed.
(import stdlib.ssh_aes128_gcm as ssh)
(import stdlib.byte_buf as buf)
(import stdlib.tests.ssh_aes128_gcm_api as fx)

(define (main) : i64
  (let
    [s : ssh.SshSealState
      (fx.sender (fx.key-hex false) (fx.iv-hex false) (cast 0 : u32))]
    [r : ssh.SshOpenState
      (fx.receiver (fx.key-hex false) (fx.iv-hex false) (cast 0 : u32))]
    [aad : buf.ByteBuf (buf.with-capacity 4)]
    [body : buf.ByteBuf (buf.with-capacity 16)]
    [auth : buf.ByteBuf (buf.with-capacity 16)]
    (with-scratch
      (let
        [_a : i64
          (match (ssh.seal!
            (&mut s)
            (cast 0 : u32)
            (buf.as-bytes (& aad))
            (buf.as-bytes (& body)))
            [_ 0])]
        [_b : i64
          (match (ssh.open!
            (&mut r)
            (cast 0 : u32)
            (buf.as-bytes (& aad))
            (buf.as-bytes (& body))
            (buf.as-bytes (& auth)))
            [_ 0])]
        0))
    (ssh.close-seal s)
    (ssh.close-open r)
    42))