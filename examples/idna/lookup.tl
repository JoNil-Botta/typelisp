; Convert a UTF-8 service identity, then build a DNS A query in memory.
(import stdlib.net_idna as idna)
(import stdlib.net.dns.wire as dns)

(define (main) : i64
  (match (idna.to-ascii "bücher.Example.")
    [(idna.Ok domain)
      (match (dns.encode-query (idna.ascii (& domain)) 1 0x1234 true false)
        [(dns.DnsQueryOk _) 0]
        [(dns.DnsQueryErr _) 1])]
    [(idna.Err _) 1]))