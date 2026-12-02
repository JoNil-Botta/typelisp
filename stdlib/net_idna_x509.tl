;# Opt-in handoff from a canonical IDNA lookup domain to an owned X.509 DNS
;# reference. X.509 applies its reference policy when the caller uses the value.
(import stdlib.net_idna as idna)
(import stdlib.string)
(import stdlib.x509)

;: Copy the rootless canonical domain into the active arena as a DNS reference.
;: Numeric-looking domains retain the DNS variant. The X.509 consumer rejects
;: exact IPv4 spellings under its existing DNS-reference policy.
(define (dns-reference [domain : (& idna.CanonicalDomain)]) : x509.ServiceReference
  (x509.Dns (x509.ServiceDnsName (string.copy (idna.ascii domain)))))