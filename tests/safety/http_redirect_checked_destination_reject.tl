(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_types as http)
(import stdlib.net.url)

(define (checked-destination
  [destination : url.HttpUrl]
  [method : http.HttpMethod]
  [action : redirect.HttpRedirectBodyAction]) : redirect.HttpRedirectCheckedDestination
  (redirect.HttpRedirectCheckedDestination destination method action))

(define (main) : i64
  42)