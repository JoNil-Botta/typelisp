;: SPEC ipv6-segment bounds: positive index whose double overflows to negative traps before byte-offset arithmetic.
(import stdlib.net.ip as net_ip)

(define (main) : i64
  (let
    [address : net_ip.Ipv6Addr (net_ip.ipv6 0 0 0 0 0 0 0xc000 0x0280)]
    (cast (net_ip.ipv6-segment (& address) 4611686018427387904) : i64)))