; Built-in equality accepts safe comparisons of these memory-class owners.
; These are compile witnesses for the language limitation in the adapter.
(import stdlib.ssh_aes128_gcm as ssh)

(define (equal-seal? [a : (& ssh.SshSealState)] [b : (& ssh.SshSealState)]) : bool
  (= (deref a) (deref b)))

(define (different-open? [a : (& ssh.SshOpenState)] [b : (& ssh.SshOpenState)]) : bool
  (!= (deref a) (deref b)))