; Native example: typelisp run tests/integration/http_redirect.tl --stdlib-root stdlib
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.http_head_codec as codec)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_types as http)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)

(define (checked-url [text : String]) : url.HttpUrl
  (match (url.parse-http-url (& text) (url.default-url-limits))
    [(HttpUrlOk target) target]
    [_ (io.panic (& "fixture URL rejected"))]))

(define (checked-response [status : i64] [fields : String]) : http.HttpResponseHead
  (let
    [wire : String
      (str_cat.str-cat
        "HTTP/1.1 "
        (string.int->string status)
        " Redirect\r\n"
        fields
        "\r\n")]
    [parser : codec.HttpResponseParser
      (codec.response-parser-default (HttpResponseToOther) (HttpConnectDenied))]
    (match (codec.response-parser-feed parser (byte_buf.str-as-bytes (& wire)))
      [(HttpResponseFeedComplete response _) response]
      [_ (io.panic (& "fixture response rejected"))])))

(define (checked-request
  [current : String]
  [verb : String]
  [headers : http.HttpHeaders]
  [provenance : (& (Slice redirect.HttpRedirectProvenance))]
  [intent : http.HttpRequestBodyIntent]) : redirect.HttpRedirectRequest
  (let
    [target : url.HttpUrl (checked-url current)]
    [serialized : http.HttpSerializedRequestHead
      (match (codec.serialize-request-head
        (http.HttpMethod (byte_buf.from-string (string.copy verb)))
        (http.HttpRequestTarget
          (byte_buf.from-string (url.http-url-request-target (& target))))
        (http.clone-http-headers (& headers))
        intent
        (http.default-head-limits))
        [(HttpRequestSerializeOk checked) checked]
        [_ (io.panic (& "fixture request rejected"))])]
    (match (redirect.redirect-request
      target
      (http.HttpMethod (byte_buf.from-string verb))
      serialized.body-plan
      headers
      provenance)
      [(HttpRedirectRequestOk request) request]
      [_ (io.panic (& "fixture request provenance rejected"))])))

(define (field [name : String] [value : String]) : http.HttpHeaderField
  (let
    [typed-name : http.HttpHeaderName
      (http.HttpHeaderName (byte_buf.from-string (string.copy name)))]
    (http.HttpHeaderField
      typed-name
      (http.HttpHeaderValue (byte_buf.from-string value))
      (if (or
        (http.header-name-bytes-known-sensitive?
          (byte_buf.str-as-bytes (& name)))
        (string.eq name "X-Secret"))
        (HttpHeaderSensitive)
        (HttpHeaderPublic)))))

(define (plain-request
  [current : String]
  [verb : String]
  [intent : http.HttpRequestBodyIntent]) : redirect.HttpRedirectRequest
  (let
    [target : url.HttpUrl (checked-url (string.copy current))]
    [headers : http.HttpHeaders
      (http.headers-append
        (http.headers-empty)
        (field "Host" (redirect.redirect-host-value (& target))))]
    [sources : (Array redirect.HttpRedirectProvenance 1)
      (array
        (redirect.HttpRedirectProvenance (HttpRedirectGenerated) false false))]
    (checked-request current verb headers (& sources) intent)))

(define (fresh [result : redirect.HttpRedirectResult]) : redirect.HttpRedirectExchange
  (match result
    [(HttpRedirectFreshExchange exchange) exchange]
    [_ (io.panic (& "expected fresh exchange"))]))

(define (wire-head [head : (& http.HttpSerializedRequestHead)]) : String
  (byte_buf.bytes-to-string (byte_buf.as-bytes (& head.bytes))))

(define (checked-method
  [request : (& redirect.HttpRedirectRequest)]
  [expected : String]) : unit
  (test.assert-true
    (redirect.redirect-method-is? (& request.method) expected)
    "follow-up method"))

(define (check-method-matrix) : unit
  (let
    [statuses : (Array i64 5) (array 301 302 303 307 308)]
    [methods : (Array String 6)
      (array "HEAD" "POST" "GET" "PUT" "post" "OPTIONS")]
    [policy : redirect.HttpRedirectPolicy (redirect.default-redirect-policy)]
    [history : redirect.HttpRedirectHistory (redirect.redirect-history-empty)]
    (set! policy.unsafe-mode (HttpRedirectAllowUnsafeMethods))
    (for [mode (iterator.range 0 2)]
      (set!
        policy.method-mode
        (if (= mode 0)
          (HttpRedirectPreservePost)
          (HttpRedirectPostToGet)))
      (for [status-index (iterator.range 0 (length statuses))]
        (let
          [status : i64 (array-ref statuses status-index)]
          [response : http.HttpResponseHead
            (checked-response status "Location: /next\r\n")]
          (for [verb (& methods)]
            (let
              [compat-post : bool
                (and (= mode 1) (< status 303) (string.eq verb "POST"))]
              [drops : bool (or compat-post (= status 303))]
              [expected : String
                (if (and drops (not (string.eq verb "HEAD")))
                  "GET"
                  (string.copy verb))]
              (for [body (iterator.range 0 4)]
                (let
                  [request : redirect.HttpRedirectRequest
                    (plain-request
                      "https://example.test/first"
                      (string.copy verb)
                      (cond
                        [(= body 0) (HttpRequestBodyNone)]
                        [(= body 1) (HttpRequestBodyFixed 0)]
                        [(= body 2) (HttpRequestBodyFixed 5)]
                        [else
                          (HttpRequestBodyChunked (Http11ChunkedAuthorized))]))]
                  [result : redirect.HttpRedirectResult
                    (redirect.plan-redirect
                      (& request)
                      (& response)
                      (& policy)
                      (& history))]
                  (if (and (>= body 2) (not drops))
                    (match result
                      [(HttpRedirectRejected (HttpRedirectReplayRequired)) unit]
                      [_ (io.panic (& "expected replay requirement"))])
                    (let
                      [exchange : redirect.HttpRedirectExchange (fresh result)]
                      (checked-method
                        (& exchange.request)
                        (string.copy expected))
                      (match exchange.body-action
                        [(HttpRedirectBodyDrop)
                          (test.assert-true drops "drop body action")]
                        [(HttpRedirectBodyNone)
                          (test.assert-true
                            (and (not drops) (= body 0))
                            "no body action")]
                        [(HttpRedirectBodyEmptyFixed)
                          (test.assert-true
                            (and (not drops) (= body 1))
                            "fixed-zero action")]
                        [(HttpRedirectBodyReplay _)
                          (io.panic "unexpected replay approval")])
                      (match exchange.head.body-plan
                        [(HttpRequestPlanFixed 0)
                          (test.assert-true
                            (and (not drops) (= body 1))
                            "fixed-zero framing")
                          (test.assert-owned-string-eq
                            (wire-head (& exchange.head))
                            (str_cat.str-cat
                              expected
                              " /next HTTP/1.1\r\nHost: example.test\r\nContent-Length: 0\r\n\r\n")
                            "fixed-zero wire bytes")]
                        [(HttpRequestPlanNone)
                          (test.assert-true
                            (or drops (= body 0))
                            "no body framing")
                          (test.assert-owned-string-eq
                            (wire-head (& exchange.head))
                            (str_cat.str-cat
                              expected
                              " /next HTTP/1.1\r\nHost: example.test\r\n\r\n")
                            "no body wire bytes")]
                        [_ (io.panic (& "unexpected follow-up framing"))]))))))))))))

(define (check-reference-and-history) : unit
  (let
    [request : redirect.HttpRedirectRequest
      (plain-request
        "https://EXAMPLE.test:443/a/%62?old=1#kept"
        "POST"
        (HttpRequestBodyFixed 7))]
    [policy : redirect.HttpRedirectPolicy (redirect.default-redirect-policy)]
    [history : redirect.HttpRedirectHistory (redirect.redirect-history-empty)]
    [same : http.HttpResponseHead
      (checked-response
        303
        "Location: HTTPS://example.test:0443/a/c/../b?old=1\r\n")]
    [first : redirect.HttpRedirectExchange
      (fresh
        (redirect.plan-redirect (& request) (& same) (& policy) (& history)))]
    [fragment : http.HttpResponseHead
      (checked-response 307 "Location: #different\r\n")]
    [query : http.HttpResponseHead
      (checked-response 308 "Location: ?next=2\r\n")]
    (checked-method (& first.request) "GET")
    (test.assert-i64-eq
      (redirect.redirect-count (& first.history))
      1
      "first redirect count")
    (test.assert-owned-string-eq
      (url.http-url-to-string (& first.request.url))
      "https://example.test/a/b?old=1#kept"
      "canonical same-target transition inherits fragment")
    (match (redirect.plan-redirect
      (& first.request)
      (& fragment)
      (& policy)
      (& first.history))
      [(HttpRedirectRejected (HttpRedirectLoop)) unit]
      [_ (io.panic (& "fragment-only loop missed"))])
    (set! policy.max-redirects 2)
    (let
      [second : redirect.HttpRedirectExchange
        (fresh
          (redirect.plan-redirect
            (& first.request)
            (& query)
            (& policy)
            (& first.history)))]
      [back : http.HttpResponseHead
        (checked-response 301 "Location: ../a/b?old=1#new\r\n")]
      [empty : http.HttpResponseHead (checked-response 302 "Location:\r\n")]
      [invalid : http.HttpResponseHead
        (checked-response 307 "Location: /%0D\r\n")]
      (test.assert-i64-eq
        (redirect.redirect-count (& second.history))
        2
        "exact count limit")
      (test.assert-owned-string-eq
        (url.http-url-to-string (& second.request.url))
        "https://example.test/a/b?next=2#kept"
        "query-only redirect keeps path and fragment")
      (match (redirect.plan-redirect
        (& second.request)
        (& invalid)
        (& policy)
        (& second.history))
        [(HttpRedirectRejected (HttpRedirectLimitReached)) unit]
        [_ (io.panic (& "limit must precede Location resolution"))])
      (set! policy.max-redirects 3)
      (match (redirect.plan-redirect
        (& second.request)
        (& back)
        (& policy)
        (& second.history))
        [(HttpRedirectRejected (HttpRedirectLoop)) unit]
        [_ (io.panic (& "multi-hop loop missed"))])
      (match (redirect.plan-redirect
        (& second.request)
        (& empty)
        (& policy)
        (& second.history))
        [(HttpRedirectRejected (HttpRedirectLoop)) unit]
        [_ (io.panic (& "empty reference loop missed"))])
      (let
        [relative : http.HttpResponseHead
          (checked-response 302 "Location: next#\r\n")]
        [third : redirect.HttpRedirectExchange
          (fresh
            (redirect.plan-redirect
              (& second.request)
              (& relative)
              (& policy)
              (& second.history)))]
        (test.assert-owned-string-eq
          (url.http-url-to-string (& third.request.url))
          "https://example.test/a/next#"
          "path relative reference with explicit empty fragment")))))

(define (check-refusals) : unit
  (let
    [policy : redirect.HttpRedirectPolicy (redirect.default-redirect-policy)]
    [history : redirect.HttpRedirectHistory (redirect.redirect-history-empty)]
    [request : redirect.HttpRedirectRequest
      (plain-request "https://example.test/from" "GET" (HttpRequestBodyNone))]
    [unsafe-request : redirect.HttpRedirectRequest
      (plain-request
        "https://example.test/from"
        "POST"
        (HttpRequestBodyFixed 3))]
    [down : http.HttpResponseHead
      (checked-response 307 "Location: http://example.test/from\r\n")]
    [unsupported : http.HttpResponseHead
      (checked-response 304 "Location: /next\r\n")]
    [missing : http.HttpResponseHead (checked-response 302 "ETag: example\r\n")]
    [multiple : http.HttpResponseHead
      (checked-response 302 "Location: /one\r\nloCation: /two\r\n")]
    [valid : http.HttpResponseHead (checked-response 302 "Location: /next\r\n")]
    (match (redirect.plan-redirect (& request) (& down) (& policy) (& history))
      [(HttpRedirectRejected (HttpRedirectDowngrade)) unit]
      [_ (io.panic (& "downgrade allowed"))])
    (match (redirect.plan-redirect
      (& request)
      (& unsupported)
      (& policy)
      (& history))
      [(HttpDoNotRedirect (HttpRedirectStatus)) unit]
      [_ (io.panic (& "non-follow status accepted"))])
    (match (redirect.plan-redirect
      (& request)
      (& missing)
      (& policy)
      (& history))
      [(HttpDoNotRedirect (HttpRedirectMissingLocation)) unit]
      [_ (io.panic (& "missing Location accepted"))])
    (match (redirect.plan-redirect
      (& request)
      (& multiple)
      (& policy)
      (& history))
      [(HttpRedirectRejected (HttpRedirectMultipleLocations)) unit]
      [_ (io.panic (& "multiple Locations accepted"))])
    (match (redirect.plan-redirect
      (& unsafe-request)
      (& valid)
      (& policy)
      (& history))
      [(HttpDoNotRedirect (HttpRedirectUnsafeMethod)) unit]
      [_ (io.panic (& "unsafe method should require opt-in"))])
    (set! policy.unsafe-mode (HttpRedirectAllowUnsafeMethods))
    (match (redirect.plan-redirect
      (& unsafe-request)
      (& down)
      (& policy)
      (& history))
      [(HttpRedirectRejected (HttpRedirectDowngrade)) unit]
      [_ (io.panic (& "downgrade should precede body replay refusal"))])
    (let
      [bad-targets : (Array String 6)
        (array
          "/%00"
          "/path with space"
          "/x\ty"
          "https://user:pass@example.test/"
          "ftp://example.test/"
          "/%GG")]
      (for [value (& bad-targets)]
        (let
          [bad : http.HttpResponseHead
            (checked-response 308 (str_cat.str-cat "Location: " value "\r\n"))]
          (match (redirect.plan-redirect
            (& request)
            (& bad)
            (& policy)
            (& history))
            [(HttpRedirectRejected (HttpRedirectInvalidLocation _)) unit]
            [_ (io.panic (& "invalid Location accepted"))]))))
    (set! policy.max-location-bytes 4)
    (match (redirect.plan-redirect (& request) (& valid) (& policy) (& history))
      [(HttpRedirectRejected (HttpRedirectInvalidLocation (fields kind)))
        (match kind
          [(UrlTooLong) unit]
          [_ (io.panic (& "unexpected URL error for Location byte limit"))])]
      [_ (io.panic (& "Location byte limit ignored"))])
    (set! policy.max-location-bytes 5)
    (let
      [at-limit : redirect.HttpRedirectExchange
        (fresh
          (redirect.plan-redirect (& request) (& valid) (& policy) (& history)))]
      (test.assert-i64-eq
        (redirect.redirect-count (& at-limit.history))
        1
        "exact Location byte limit"))
    (set! policy.max-redirects 0)
    (match (redirect.plan-redirect (& request) (& valid) (& policy) (& history))
      [(HttpRedirectRejected (HttpRedirectLimitReached)) unit]
      [_ (io.panic (& "zero redirects should disable following"))])
    (set! policy.max-redirects 65)
    (match (redirect.plan-redirect (& request) (& valid) (& policy) (& history))
      [(HttpRedirectRejected (HttpRedirectInvalidLimits)) unit]
      [_ (io.panic (& "invalid limit accepted"))])))

(define (audit-reason-code [reason : (& redirect.HttpRedirectHeaderDecision)]) : i64
  (match reason
    [(HttpRedirectRemovedRebuilt) 0]
    [(HttpRedirectRemovedConnection) 1]
    [(HttpRedirectRemovedProxy) 2]
    [(HttpRedirectRemovedBody) 3]
    [(HttpRedirectRemovedGenerated) 4]
    [(HttpRedirectRemovedCrossOrigin) 5]
    [(HttpRedirectRetainedSameOrigin) 6]
    [(HttpRedirectRetainedByDisclosure) 7]
    [(HttpRedirectRecomputed) 8]))

(define (audit-has?
  [audit : (& audit redirect.HttpRedirectAudit)]
  [name : String]
  [source : redirect.HttpRedirectHeaderSource]
  [decision : redirect.HttpRedirectHeaderDecision]) : bool
  (any? [index (iterator.range 0 audit.len)]
    (let
      [record : (& audit redirect.HttpRedirectAuditRecord)
        (& (array-ref audit.records index))]
      (and
        (codec.name-eq-string (& record.name) (string.copy name))
        (match record.source
          [(HttpRedirectCaller)
            (match source
              [(HttpRedirectCaller) true]
              [_ false])]
          [(HttpRedirectGenerated)
            (match source
              [(HttpRedirectGenerated) true]
              [_ false])])
        (=
          (audit-reason-code (& record.decision))
          (audit-reason-code (& decision)))))))

(define (check-headers) : unit
  (let
    [headers : http.HttpHeaders (http.headers-empty)]
    [caller : redirect.HttpRedirectProvenance
      (redirect.HttpRedirectProvenance (HttpRedirectCaller) false false)]
    [generated : redirect.HttpRedirectProvenance
      (redirect.HttpRedirectProvenance (HttpRedirectGenerated) false false)]
    [body-only : redirect.HttpRedirectProvenance
      (redirect.HttpRedirectProvenance (HttpRedirectCaller) false true)]
    [scoped : redirect.HttpRedirectProvenance
      (redirect.HttpRedirectProvenance (HttpRedirectCaller) true false)]
    [sources : (Array redirect.HttpRedirectProvenance 19)
      (array
        generated
        caller
        generated
        caller
        caller
        generated
        generated
        generated
        caller
        scoped
        caller
        caller
        caller
        caller
        caller
        caller
        body-only
        caller
        caller)]
    [policy : redirect.HttpRedirectPolicy (redirect.default-redirect-policy)]
    [history : redirect.HttpRedirectHistory (redirect.redirect-history-empty)]
    (http.headers-push! (&mut headers) (field "Host" "old.test"))
    (http.headers-push! (&mut headers) (field "Authorization" "caller-auth"))
    (http.headers-push! (&mut headers) (field "Authorization" "generated-auth"))
    (http.headers-push! (&mut headers) (field "Cookie" "private-cookie"))
    (http.headers-push! (&mut headers) (field "Origin" "https://old.test"))
    (http.headers-push!
      (&mut headers)
      (field "Referer" "https://old.test/private"))
    (http.headers-push!
      (&mut headers)
      (field "If-None-Match" "private-validator"))
    (http.headers-push! (&mut headers) (field "Cookie" "generated-cookie"))
    (http.headers-push! (&mut headers) (field "X-Secret" "private-secret"))
    (http.headers-push! (&mut headers) (field "X-Resource" "scoped-value"))
    (http.headers-push! (&mut headers) (field "Connection" "Keep-Alive, X-Hop"))
    (http.headers-push! (&mut headers) (field "X-Hop" "stale"))
    (http.headers-push! (&mut headers) (field "Keep-Alive" "timeout=5"))
    (http.headers-push! (&mut headers) (field "Content-Length" "5"))
    (http.headers-push! (&mut headers) (field "Expect" "100-continue"))
    (http.headers-push!
      (&mut headers)
      (field "Content-Type" "application/octet-stream"))
    (http.headers-push! (&mut headers) (field "X-Body" "body-specific"))
    (http.headers-push! (&mut headers) (field "Repr-Digest" "sha-256=:AAAA:"))
    (http.headers-push! (&mut headers) (field "X-Public" "first"))
    (let
      [request : redirect.HttpRedirectRequest
        (checked-request
          "https://old.test/post?secret=query"
          "POST"
          headers
          (& sources)
          (HttpRequestBodyFixed 5))]
      [same : http.HttpResponseHead
        (checked-response 303 "Location: https://OLD.test:443/next\r\n")]
      [cross : http.HttpResponseHead
        (checked-response 303 "Location: //other.test:0444/next?ok=yes\r\n")]
      [same-exchange : redirect.HttpRedirectExchange
        (fresh
          (redirect.plan-redirect (& request) (& same) (& policy) (& history)))]
      [cross-exchange : redirect.HttpRedirectExchange
        (fresh
          (redirect.plan-redirect (& request) (& cross) (& policy) (& history)))]
      (test.assert-owned-string-eq
        (wire-head (& same-exchange.head))
        "GET /next HTTP/1.1\r\nAuthorization: caller-auth\r\nCookie: private-cookie\r\nOrigin: https://old.test\r\nX-Secret: private-secret\r\nX-Resource: scoped-value\r\nX-Public: first\r\nHost: old.test\r\n\r\n"
        "same-origin caller fields and their order")
      (test.assert-owned-string-eq
        (wire-head (& cross-exchange.head))
        "GET /next?ok=yes HTTP/1.1\r\nX-Public: first\r\nHost: other.test:444\r\n\r\n"
        "origin change strips scoped fields and regenerates Host")
      (test.assert-string-eq
        (& cross-exchange.audit.from-origin)
        (& "https://old.test:443")
        "redacted origin key")
      (test.assert-string-eq
        (& cross-exchange.audit.to-origin)
        (& "https://other.test:444")
        "redacted destination key")
      (test.assert-i64-eq
        cross-exchange.audit.len
        19
        "all removals plus Host regeneration")
      (test.assert-true
        (audit-has?
          (& cross-exchange.audit)
          "Authorization"
          (HttpRedirectCaller)
          (HttpRedirectRemovedCrossOrigin))
        "caller audit")
      (test.assert-true
        (audit-has?
          (& cross-exchange.audit)
          "Authorization"
          (HttpRedirectGenerated)
          (HttpRedirectRemovedGenerated))
        "implementation audit")
      (test.assert-true
        (audit-has?
          (& cross-exchange.audit)
          "X-Hop"
          (HttpRedirectCaller)
          (HttpRedirectRemovedConnection))
        "connection nomination audit")
      (test.assert-true
        (audit-has?
          (& cross-exchange.audit)
          "X-Body"
          (HttpRedirectCaller)
          (HttpRedirectRemovedBody))
        "body metadata audit")
      (test.assert-true
        (audit-has?
          (& cross-exchange.audit)
          "Host"
          (HttpRedirectGenerated)
          (HttpRedirectRecomputed))
        "Host audit")
      (test.assert-true
        (audit-has?
          (& same-exchange.audit)
          "Cookie"
          (HttpRedirectCaller)
          (HttpRedirectRetainedSameOrigin))
        "same-origin retention audit")
      (let
        [allowed : url.HttpUrl (checked-url "https://OTHER.test:444/permit")]
        [wrong-port : http.HttpResponseHead
          (checked-response 303 "Location: //other.test/next\r\n")]
        [return-home : http.HttpResponseHead
          (checked-response 308 "Location: https://old.test/return\r\n")]
        (set!
          policy.disclosure
          (HttpRedirectDiscloseField
            (http.HttpHeaderName (byte_buf.from-string "AUTHORIZATION"))
            (url.http-url-origin (& allowed))))
        (let
          [disclosed : redirect.HttpRedirectExchange
            (fresh
              (redirect.plan-redirect
                (& request)
                (& cross)
                (& policy)
                (& history)))]
          [stripped : redirect.HttpRedirectExchange
            (fresh
              (redirect.plan-redirect
                (& request)
                (& wrong-port)
                (& policy)
                (& history)))]
          [returned : redirect.HttpRedirectExchange
            (fresh
              (redirect.plan-redirect
                (& disclosed.request)
                (& return-home)
                (& policy)
                (& disclosed.history)))]
          (test.assert-owned-string-eq
            (wire-head (& disclosed.head))
            "GET /next?ok=yes HTTP/1.1\r\nAuthorization: caller-auth\r\nX-Public: first\r\nHost: other.test:444\r\n\r\n"
            "exact disclosure keeps the caller occurrence")
          (test.assert-true
            (audit-has?
              (& disclosed.audit)
              "Authorization"
              (HttpRedirectCaller)
              (HttpRedirectRetainedByDisclosure))
            "explicit disclosure audit")
          (test.assert-owned-string-eq
            (wire-head (& stripped.head))
            "GET /next HTTP/1.1\r\nX-Public: first\r\nHost: other.test\r\n\r\n"
            "grant does not match a different port")
          (test.assert-owned-string-eq
            (wire-head (& returned.head))
            "GET /return HTTP/1.1\r\nX-Public: first\r\nHost: old.test\r\n\r\n"
            "retained sensitive field keeps provenance on subsequent hops"))
        (set!
          policy.disclosure
          (HttpRedirectDiscloseField
            (http.HttpHeaderName (byte_buf.from-string "X-Hop"))
            (url.http-url-origin (& allowed))))
        (let
          [hopped : redirect.HttpRedirectExchange
            (fresh
              (redirect.plan-redirect
                (& request)
                (& cross)
                (& policy)
                (& history)))]
          (test.assert-owned-string-eq
            (wire-head (& hopped.head))
            (wire-head (& cross-exchange.head))
            "grant cannot retain a connection nomination"))))))

(define (check-chunked-drop) : unit
  (let
    [headers : http.HttpHeaders (http.headers-empty)]
    [caller : redirect.HttpRedirectProvenance
      (redirect.HttpRedirectProvenance (HttpRedirectCaller) false false)]
    [sources : (Array redirect.HttpRedirectProvenance 4)
      (array caller caller caller caller)]
    [policy : redirect.HttpRedirectPolicy (redirect.default-redirect-policy)]
    [history : redirect.HttpRedirectHistory (redirect.redirect-history-empty)]
    (http.headers-push! (&mut headers) (field "Host" "example.test"))
    (http.headers-push! (&mut headers) (field "Transfer-Encoding" "chunked"))
    (http.headers-push! (&mut headers) (field "Trailer" "X-Checksum"))
    (http.headers-push! (&mut headers) (field "TE" "trailers"))
    (let
      [request : redirect.HttpRedirectRequest
        (checked-request
          "https://example.test/submit"
          "POST"
          headers
          (& sources)
          (HttpRequestBodyChunked (Http11ChunkedAuthorized)))]
      [response : http.HttpResponseHead (checked-response 302 "Location:\r\n")]
      (set! policy.method-mode (HttpRedirectPostToGet))
      (let
        [exchange : redirect.HttpRedirectExchange
          (fresh
            (redirect.plan-redirect
              (& request)
              (& response)
              (& policy)
              (& history)))]
        (test.assert-owned-string-eq
          (wire-head (& exchange.head))
          "GET /submit HTTP/1.1\r\nHost: example.test\r\n\r\n"
          "compatibility redirect drops chunked framing on the same target")
        (test.assert-i64-eq
          (http.headers-len
            (redirect.redirect-request-headers (& exchange.request)))
          1
          "only regenerated Host remains")
        (test.assert-i64-eq
          exchange.audit.len
          5
          "explicit framing is counted once")
        (test.assert-true
          (audit-has?
            (& exchange.audit)
            "Transfer-Encoding"
            (HttpRedirectCaller)
            (HttpRedirectRemovedRebuilt))
          "explicit framing keeps its caller provenance")))))

(define (check-synthesized-framing-audit) : unit
  (let
    [policy : redirect.HttpRedirectPolicy (redirect.default-redirect-policy)]
    [history : redirect.HttpRedirectHistory (redirect.redirect-history-empty)]
    [response : http.HttpResponseHead
      (checked-response 303 "Location: /next\r\n")]
    (for [mode (iterator.range 0 2)]
      (let
        [request : redirect.HttpRedirectRequest
          (plain-request
            "https://example.test/submit"
            "POST"
            (if (= mode 0)
              (HttpRequestBodyFixed 5)
              (HttpRequestBodyChunked (Http11ChunkedAuthorized))))]
        [exchange : redirect.HttpRedirectExchange
          (fresh
            (redirect.plan-redirect
              (& request)
              (& response)
              (& policy)
              (& history)))]
        (test.assert-owned-string-eq
          (wire-head (& exchange.head))
          "GET /next HTTP/1.1\r\nHost: example.test\r\n\r\n"
          "303 drops the body and its synthesized framing")
        (test.assert-i64-eq
          exchange.audit.len
          3
          "Host removal, framing removal, Host rebuild")
        (test.assert-true
          (audit-has?
            (& exchange.audit)
            (if (= mode 0)
              "Content-Length"
              "Transfer-Encoding")
            (HttpRedirectGenerated)
            (HttpRedirectRemovedRebuilt))
          "synthesized framing removal has generated provenance")))))

(define (connection-options [absent-count : i64]) : String
  (let
    [value : byte_buf.ByteBuf (byte_buf.with-capacity (* absent-count 8))]
    (for [index (iterator.range 0 absent-count)]
      (set! value (byte_buf.append-string value "z"))
      (set! value (byte_buf.append-string value (string.int->string index)))
      (set! value (byte_buf.append-string value ", ")))
    (set! value (byte_buf.append-string value "X-Nominated"))
    (byte_buf.bytes-to-string (byte_buf.as-bytes (& value)))))

(define (check-long-connection [absent-count : i64]) : unit
  (let
    [headers : http.HttpHeaders (http.headers-empty)]
    [caller : redirect.HttpRedirectProvenance
      (redirect.HttpRedirectProvenance (HttpRedirectCaller) false false)]
    [generated : redirect.HttpRedirectProvenance
      (redirect.HttpRedirectProvenance (HttpRedirectGenerated) false false)]
    [sources : (Array redirect.HttpRedirectProvenance 8)
      (array caller caller caller caller generated caller caller caller)]
    [policy : redirect.HttpRedirectPolicy (redirect.default-redirect-policy)]
    [history : redirect.HttpRedirectHistory (redirect.redirect-history-empty)]
    [response : http.HttpResponseHead
      (checked-response 307 "Location: /next\r\n")]
    (http.headers-push! (&mut headers) (field "Host" "example.test"))
    (http.headers-push!
      (&mut headers)
      (field "Connection" (connection-options absent-count)))
    (http.headers-push!
      (&mut headers)
      (field "cOnNeCtIoN" "x-nOMINATED,\tX-Second"))
    (http.headers-push! (&mut headers) (field "X-Nominated" "caller"))
    (http.headers-push! (&mut headers) (field "x-nominated" "generated"))
    (http.headers-push! (&mut headers) (field "X-Second" "other"))
    (http.headers-push! (&mut headers) (field "X-Nominate" "retained"))
    (http.headers-push! (&mut headers) (field "z0-Tail" "also retained"))
    (let
      [request : redirect.HttpRedirectRequest
        (checked-request
          "https://example.test/start"
          "GET"
          headers
          (& sources)
          (HttpRequestBodyNone))]
      [exchange : redirect.HttpRedirectExchange
        (fresh
          (redirect.plan-redirect
            (& request)
            (& response)
            (& policy)
            (& history)))]
      (test.assert-owned-string-eq
        (wire-head (& exchange.head))
        "GET /next HTTP/1.1\r\nX-Nominate: retained\r\nz0-Tail: also retained\r\nHost: example.test\r\n\r\n"
        "only whole-name matches are stripped")
      (test.assert-i64-eq
        exchange.audit.len
        7
        "each stripped occurrence is audited once")
      (test.assert-true
        (audit-has?
          (& exchange.audit)
          "X-Nominated"
          (HttpRedirectCaller)
          (HttpRedirectRemovedConnection))
        "caller occurrence removed by nomination")
      (test.assert-true
        (audit-has?
          (& exchange.audit)
          "x-nominated"
          (HttpRedirectGenerated)
          (HttpRedirectRemovedConnection))
        "generated occurrence removed by nomination")
      (test.assert-true
        (audit-has?
          (& exchange.audit)
          "X-Second"
          (HttpRedirectCaller)
          (HttpRedirectRemovedConnection))
        "nomination in second Connection field is audited"))))

(define (check-replay-approval) : unit
  (let
    [request
      (plain-request
        "https://example.test/submit"
        "POST"
        (HttpRequestBodyFixed 5))]
    [other
      (plain-request
        "https://example.test/submit"
        "POST"
        (HttpRequestBodyFixed 4))]
    [hop (checked-response 307 "Location: /copy\r\n")]
    [rewrite (checked-response 303 "Location: /done\r\n")]
    [history (redirect.redirect-history-empty)]
    [policy (redirect.default-redirect-policy)]
    [payload : String "hello"]
    [limits (source.default-source-limits)]
    (set! policy.unsafe-mode (HttpRedirectAllowUnsafeMethods))
    (match (source.body-bytes-factory
      (byte_buf.str-as-bytes (& payload))
      limits
      (HttpHeaderPublic)
      1)
      [(HttpBodyFactoryReady factory capability)
        (let
          [token (source.body-factory-token (& factory))]
          [approved
            (fresh
              (redirect.plan-redirect-with-body
                (& request)
                (& capability)
                (& hop)
                (& policy)
                (& history)))]
          (test.assert-owned-string-eq
            (wire-head (& approved.head))
            "POST /copy HTTP/1.1\r\nHost: example.test\r\nContent-Length: 5\r\n\r\n"
            "regenerated fixed framing")
          (match (& approved.body-action)
            [(HttpRedirectBodyReplay replay)
              (test.assert-true
                (source.body-replay-token-eq? replay token)
                "factory-bound approval")]
            [_ (io.panic "replay action required")])
          (test.assert-true
            (redirect.redirect-approval-matches? (& approved))
            "intact replay approval")
          (set! approved.request.body-plan (HttpRequestPlanFixed 4))
          (test.assert-true
            (not (redirect.redirect-approval-matches? (& approved)))
            "approval pins exact length")
          (match (redirect.plan-redirect-with-body
            (& other)
            (& capability)
            (& hop)
            (& policy)
            (& history))
            [(HttpRedirectRejected (HttpRedirectInvalidRequest)) unit]
            [_ (io.panic "factory descriptor must match the request")])
          (let
            [dropped
              (fresh
                (redirect.plan-redirect-with-body
                  (& request)
                  (& capability)
                  (& rewrite)
                  (& policy)
                  (& history)))]
            (test.assert-true
              (match dropped.body-action
                [(HttpRedirectBodyDrop) true]
                [_ false])
              "rewrite releases replay obligation"))
          (test.assert-i64-eq
            (source.body-factory-creates (& factory))
            0
            "planning creates no source")
          (let
            [_closed (source.body-factory-close factory)]
            unit))]
      [_ (io.panic "fixed factory fixture")])))

(define (main) : i64
  (check-method-matrix)
  (check-replay-approval)
  (check-reference-and-history)
  (check-refusals)
  (check-headers)
  (check-chunked-drop)
  (check-synthesized-framing-audit)
  (check-long-connection 1024)
  42)