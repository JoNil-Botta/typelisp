;; #8853: let-binding an array element borrow of an elided-lifetime struct param.
(import stdlib.net.dns.wire)

(define (count-first [message : (& wire.DnsMessage)]) : i64
  (let
    [record (& (array-ref message.records 0))]
    record.ttl))

(define (main) : i64
  0)