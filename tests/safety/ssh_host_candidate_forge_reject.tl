(import stdlib.byte_buf as buf)
(import stdlib.ssh_kex_exchange as kex)
(import stdlib.ssh_known_hosts_parse as hosts)
(import stdlib.ssh_proposal as proposal)

(define (fabricate) : kex.HostCandidate
  (kex.HostCandidate
    (hosts.KnownHostsIdentity "example.com" (hosts.KnownHostsHostName) 22)
    (proposal.Ed25519)
    (buf.new)))

(define (main) : i64
  42)