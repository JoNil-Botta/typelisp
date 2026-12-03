(import stdlib.clone)
(import stdlib.ssh_aes128_gcm as ssh)

(define (bad [state : (& state ssh.SshSealState)]) : ssh.SshSealState
  (clone.deep (deref state)))