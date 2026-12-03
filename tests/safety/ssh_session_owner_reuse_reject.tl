(import stdlib.ssh_session as ssh)

(define (reuse [owner : ssh.Session]) : ssh.Step
  (ssh.drive owner (ssh.Start))
  (ssh.drive owner (ssh.Start)))