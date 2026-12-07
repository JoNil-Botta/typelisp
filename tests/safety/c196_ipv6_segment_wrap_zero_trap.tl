;: SPEC ipv6-segment bounds: doubled index that wraps to byte zero traps before byte-offset arithmetic.
(import stdlib.net.ip as net_ip)

(define (main) : i64
  (let
    [address : net_ip.Ipv6Addr (net_ip.ipv6 0 0 0 0 0 0 0xc000 0x0280)]
    (cast (net_ip.ipv6-segment (& address) (- -9223372036854775807 1)) : i64)))