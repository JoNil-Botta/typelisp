(import stdlib.ssh_aes128_gcm as ssh)

(define (bad [state : ssh.SshOpenState]) : u32
  (ssh.close-open state)
  (ssh.open-usage (& state)).sequence)