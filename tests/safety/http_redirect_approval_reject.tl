(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_types as http)

(define (approval
  [identity : String]
  [plan : http.HttpRequestBodyPlan]
  [action : redirect.HttpRedirectBodyAction]) : redirect.HttpRedirectApproval
  (redirect.HttpRedirectApproval identity plan action))

(define (main) : i64
  42)