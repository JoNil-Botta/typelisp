(import stdlib.ssh_aes128_gcm as ssh)

(define (bad [state : ssh.SshSealState]) : u32
  (let
    [usage : (& state ssh.SshUsage) (ssh.seal-usage (& state))]
    (ssh.close-seal state)
    usage.sequence))