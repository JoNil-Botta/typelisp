(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.net.http_auth as auth)
(import stdlib.net.http_head_codec as codec)
(import stdlib.net.http_types as http)
(import stdlib.str_cat)
(import stdlib.test)

(define (parse-head [wire : String]) : codec.HttpResponseFeedResult
  (codec.response-parser-feed
    (codec.response-parser-default (HttpResponseToOther) (HttpConnectDenied))
    (byte_buf.str-as-bytes (& wire))))

(define (checked-head [fields : String]) : http.HttpResponseHead
  (match (parse-head
    (str_cat.str-cat "HTTP/1.1 401 Unauthorized\r\n" fields "\r\n"))
    [(HttpResponseFeedComplete head _) head]
    [_ (io.panic "invalid fixture response head")]))

(define (parse [fields : String]) : auth.HttpAuthChallenges
  (let
    [head : http.HttpResponseHead (checked-head fields)]
    (match (auth.parse-challenges (& head) (auth.default-auth-limits))
      [(OkHttpAuthParse items) items]
      [_ (io.panic "expected challenges")])))

(define (assert-bytes
  [actual : (& actual byte_buf.ByteBuf)]
  [expected : String]) : unit
  (let
    [text : String (byte_buf.bytes-to-string (byte_buf.as-bytes actual))]
    (test.assert-string-eq (& text) (& expected) "challenge bytes")))

(define (assert-param
  [item : (& item auth.HttpAuthChallenge)]
  [index : i64]
  [name : String]
  [value : String]) : unit
  (let
    [param : (& item auth.HttpAuthParam) (auth.param-ref item index)]
    (assert-bytes (& param.name) name)
    (assert-bytes (& param.value) value)))

(define (assert-order) : unit
  (let
    [items : auth.HttpAuthChallenges
      (parse
        (str_cat.str-cat
          "WWW-Authenticate: , UnKnown ReALm=\"a,b\\\"c\\\\d\",, Mode\t=\tCase, Empty=\"\"\r\n"
          "X-Other: ignored\r\n"
          "www-authenticate: EXTRA=still-first, Bearer mA+/_.~-==, Basic, Odd name=\r\n"
          "Proxy-Authenticate: \"ignored-malformed\r\n"
          "WWW-Authenticate: , Final key=value,\r\n"))]
    (test.assert-i64-eq
      (auth.challenge-count (& items))
      5
      "challenge order/count")
    (let
      [unknown : (& items auth.HttpAuthChallenge)
        (auth.challenge-ref (& items) 0)]
      [bearer : (& items auth.HttpAuthChallenge)
        (auth.challenge-ref (& items) 1)]
      [basic : (& items auth.HttpAuthChallenge)
        (auth.challenge-ref (& items) 2)]
      [odd : (& items auth.HttpAuthChallenge) (auth.challenge-ref (& items) 3)]
      [final : (& items auth.HttpAuthChallenge)
        (auth.challenge-ref (& items) 4)]
      (assert-bytes (& unknown.scheme) "unknown")
      (assert-bytes (& unknown.token68) "")
      (test.assert-i64-eq (auth.param-count unknown) 4 "parameter order/count")
      (assert-param unknown 0 "realm" "a,b\"c\\d")
      (assert-param unknown 1 "mode" "Case")
      (assert-param unknown 2 "empty" "")
      (assert-param unknown 3 "extra" "still-first")
      (assert-bytes (& bearer.scheme) "bearer")
      (assert-bytes (& bearer.token68) "mA+/_.~-==")
      (test.assert-i64-eq
        (auth.param-count bearer)
        0
        "token68 excludes parameters")
      (assert-bytes (& basic.scheme) "basic")
      (assert-bytes (& basic.token68) "")
      (test.assert-i64-eq (auth.param-count basic) 0 "bare challenge")
      (assert-bytes (& odd.scheme) "odd")
      (assert-bytes (& odd.token68) "name=")
      (assert-bytes (& final.scheme) "final")
      (assert-param final 0 "key" "value"))))

(define (kind-code [kind : auth.HttpAuthErrorKind]) : i64
  (match kind
    [(HttpAuthInvalidLimits) 0]
    [(HttpAuthSyntax) 1]
    [(HttpAuthDuplicateParam) 2]
    [(HttpAuthFieldTooLong) 3]
    [(HttpAuthTooManyChallenges) 4]
    [(HttpAuthTooManyParams) 5]
    [(HttpAuthTokenTooLong) 6]
    [(HttpAuthRetainedLimit) 7]
    [(HttpAuthWorkLimit) 8]))

(define (assert-error
  [head : (& head http.HttpResponseHead)]
  [limits : auth.HttpAuthLimits]
  [kind : auth.HttpAuthErrorKind]
  [field-index : i64]
  [offset : i64]) : unit
  (match (auth.parse-challenges head limits)
    [(OkHttpAuthParse _) (io.panic "expected challenge parse error")]
    [(ErrHttpAuthParse error)
      (test.assert-i64-eq
        (kind-code error.kind)
        (kind-code kind)
        "challenge error kind")
      (test.assert-i64-eq
        error.field-index
        field-index
        "challenge error header index")
      (test.assert-i64-eq error.offset offset "challenge error byte offset")]))

(define (assert-invalid [fields : String] [offset : i64]) : unit
  (let
    [head : http.HttpResponseHead (checked-head fields)]
    (assert-error (& head) (auth.default-auth-limits) (HttpAuthSyntax) 0 offset)))

(define (assert-syntax) : unit
  (assert-invalid "WWW-Authenticate: =secret\r\n" 0)
  (assert-invalid "WWW-Authenticate: X\tsecret\r\n" 2)
  (assert-invalid "WWW-Authenticate: A abc==x\r\n" 6)
  (assert-invalid "WWW-Authenticate: A p=\"secret\r\n" 11)
  (assert-invalid "WWW-Authenticate: A p=\"secret\\\r\n" 12)
  (assert-invalid "WWW-Authenticate: A p =\r\n" 5)
  (assert-invalid "WWW-Authenticate: A p=\"private\"x\r\n" 13)
  (assert-invalid "WWW-Authenticate: A p=\"private\" q=text\r\n" 14)
  (assert-invalid "WWW-Authenticate: A abc==, q=text\r\n" 10)
  (let
    [duplicate : http.HttpResponseHead
      (checked-head
        "WWW-Authenticate: A SECRET=First\r\nX-Other: ignored\r\nWWW-Authenticate: ,sECRET=\"Second\"\r\n")]
    (assert-error
      (& duplicate)
      (auth.default-auth-limits)
      (HttpAuthDuplicateParam)
      2
      1))
  (let
    [prefix : byte_buf.ByteBuf
      (byte_buf.from-string
        "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: A p=\"x")]
    [wire : byte_buf.ByteBuf
      (byte_buf.append-string (byte_buf.push prefix 127) "y\"\r\n\r\n")]
    (match (codec.response-parser-feed
      (codec.response-parser-default (HttpResponseToOther) (HttpConnectDenied))
      (byte_buf.as-bytes (& wire)))
      [(HttpResponseFeedErr _ _) unit]
      [_ (io.panic "checked head allowed a forbidden control")])))

(define (assert-limits) : unit
  (let
    [head : http.HttpResponseHead
      (checked-head "WWW-Authenticate: X a=abc, b=\"x\\,y\", Z\r\n")]
    (match (auth.parse-challenges
      (& head)
      (auth.HttpAuthLimits 20 2 2 4 10 164))
      [(OkHttpAuthParse items)
        (test.assert-i64-eq
          (auth.challenge-count (& items))
          2
          "all caps inclusive")]
      [_ (io.panic "exact caps rejected")])
    (assert-error
      (& head)
      (auth.HttpAuthLimits 19 2 2 4 10 164)
      (HttpAuthFieldTooLong)
      0
      19)
    (assert-error
      (& head)
      (auth.HttpAuthLimits 20 1 2 4 10 164)
      (HttpAuthTooManyChallenges)
      0
      19)
    (assert-error
      (& head)
      (auth.HttpAuthLimits 20 2 1 4 10 164)
      (HttpAuthTooManyParams)
      0
      9)
    (assert-error
      (& head)
      (auth.HttpAuthLimits 20 2 2 3 10 164)
      (HttpAuthTokenTooLong)
      0
      15)
    (assert-error
      (& head)
      (auth.HttpAuthLimits 20 2 2 4 9 164)
      (HttpAuthRetainedLimit)
      0
      19)
    (assert-error
      (& head)
      (auth.HttpAuthLimits 20 2 2 4 10 163)
      (HttpAuthWorkLimit)
      0
      9)
    (assert-error
      (& head)
      (auth.HttpAuthLimits 20 2 2 4 10 160)
      (HttpAuthWorkLimit)
      0
      0)
    (assert-error
      (& head)
      (auth.HttpAuthLimits -1 2 2 4 10 164)
      (HttpAuthInvalidLimits)
      -1
      0))
  (let
    [head : http.HttpResponseHead (checked-head "WWW-Authenticate: X abc=\r\n")]
    (assert-error
      (& head)
      (auth.HttpAuthLimits 6 1 0 3 5 49)
      (HttpAuthTokenTooLong)
      0
      5))
  (let
    [head : http.HttpResponseHead
      (checked-head
        "WWW-Authenticate: X a=\"\", b=\"\"\r\nWWW-Authenticate: c=\"\"\r\n")]
    (assert-error
      (& head)
      (auth.HttpAuthLimits 32 1 2 10 32 1000)
      (HttpAuthTooManyParams)
      1
      0)
    (assert-error
      (& head)
      (auth.HttpAuthLimits 32 1 3 10 3 1000)
      (HttpAuthRetainedLimit)
      1
      0))
  (let
    [head : http.HttpResponseHead
      (checked-head "X-Other: ignored\r\nWWW-Authenticate:   \r\n")]
    (assert-error
      (& head)
      (auth.HttpAuthLimits 0 0 0 0 0 1)
      (HttpAuthWorkLimit)
      1
      0)
    (match (auth.parse-challenges (& head) (auth.HttpAuthLimits 0 0 0 0 0 2))
      [(OkHttpAuthParse items)
        (test.assert-i64-eq
          (auth.challenge-count (& items))
          0
          "no challenge bytes")]
      [_ (io.panic "empty field rejected")]))
  (let
    [head : http.HttpResponseHead (checked-head "")]
    (match (auth.parse-challenges (& head) (auth.HttpAuthLimits 0 0 0 0 0 0))
      [(OkHttpAuthParse items)
        (test.assert-i64-eq (auth.challenge-count (& items)) 0 "no headers")]
      [_ (io.panic "zero-work empty list rejected")])))

(define (main) : i64
  (assert-order)
  (assert-syntax)
  (assert-limits)
  0)