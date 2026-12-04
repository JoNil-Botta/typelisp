(import stdlib.ssh_credentials as credentials)
(import (credentials.backend
  stdlib.ssh_credentials
  (adapter.MockContext r)
  adapter.mock-enumerate!
  adapter.mock-sign!
  adapter.mock-close!
  stdlib.ssh_credentials.mock_backend) as mock)

(define (reuse [provider : (mock.Provider r)]) : unit
  (mock.release-provider provider)
  (mock.release-provider provider))

(define (main) : i64
  42)