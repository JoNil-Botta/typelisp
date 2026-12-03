(import stdlib.ssh_aes128_gcm as ssh)

(define (bad [input : ssh.ServerToClient]) : ssh.SshSealMaterial
  (ssh.ClientSeal input))