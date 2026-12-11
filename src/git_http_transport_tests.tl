;; git_http_transport_tests.tl - The #7074 fetch session over scripted smart
;; HTTP/1.1 exchanges (#7079): real `git http-backend` v2 and v0 captures in
;; every small read split, fixed and chunked framing, connection hand-off,
;; status, media type, preamble, size, truncation and cancellation failures.
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf_core)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)
(import git_pkt_line_core as pkt)
(import git_protocol_core as proto)
(import git_http_transport_core as gh)

(define (gh-require [ok : bool] [message : String]) : unit
  (unless ok (io.panic message)))

(define (gh-hex-digit [byte : i64]) : i64
  (if (<= byte 57)
    (- byte 48)
    (+ 10 (- byte 97))))

(define (gh-unhex [text : String]) : String
  (let
    [count : i64 (/ (string.string-length (& text)) 2)]
    [out : buf_core.ByteBufBuilder
      (buf_core.byte-buf-builder-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (buf_core.byte-buf-builder-push
        (&mut out)
        (cast
          (+
            (*
              16
              (gh-hex-digit
                (cast (string.string-ref (& text) (* 2 index)) : i64)))
            (gh-hex-digit
              (cast (string.string-ref (& text) (+ 1 (* 2 index))) : i64)))
          : u8)))
    (buf_core.byte-buf-builder-finish-string (& out))))

(define (gh-hex [value : i64]) : String
  (let
    [digits : String "0123456789abcdef"]
    [out : String ""]
    (while true
      (set!
        out
        (str_cat.str-cat (string.substring (& digits) (% value 16) 1) out))
      (set! value (/ value 16))
      (when (= value 0) (return out)))
    out))

(define (gh-pkt [text : String]) : String
  (match (pkt.git-pkt-encode-data (& text))
    [(Ok bytes) bytes]
    [(Err _) (io.panic "gh-pkt")]))

;; --- fixtures ----------------------------------------------------------------
;; Regenerate with the recipe in docs/git-http-transport.md.
(define gh-want : String
  "f8b5a0a4a14b1c03b92881af972930cd93adf4a6")

;: The v2 request the session plans for `gh-want` with shallow and ofs-delta.
(define gh-v2-request : String
  (str_cat.str-cat
    (gh-pkt "command=fetch\n")
    (gh-pkt "object-format=sha1\n")
    "0001"
    (gh-pkt "ofs-delta\n")
    (gh-pkt (str_cat.str-cat "want " gh-want "\n"))
    (gh-pkt "deepen 1\n")
    (gh-pkt "done\n")
    "0000"))

;: The v0 request for the same fetch.
(define gh-v0-request : String
  (str_cat.str-cat
    (gh-pkt
      (str_cat.str-cat
        "want "
        gh-want
        " side-band-64k ofs-delta shallow object-format=sha1\n"))
    (gh-pkt "deepen 1\n")
    "0000"
    (gh-pkt "done\n")))

;: `git http-backend` info/refs body with GIT_PROTOCOL=version=2 (137 bytes).
(define gh-v2-refs : String
  (gh-unhex
    (str_cat.str-cat
      "3030306576657273696f6e20320a303031626167656e743d6769742f322e35362e302d4c"
      "696e75780a303031336c732d726566733d756e626f726e0a3030323066657463683d7368"
      "616c6c6f7720776169742d666f722d646f6e650a303031327365727665722d6f7074696f"
      "6e0a303031376f626a6563742d666f726d61743d736861310a30303030")))

;: `git http-backend` info/refs body without GIT_PROTOCOL (372 bytes).
(define gh-v0-refs : String
  (gh-unhex
    (str_cat.str-cat
      "303031652320736572766963653d6769742d75706c6f61642d7061636b0a303030303031"
      "313166386235613061346131346231633033623932383831616639373239333063643933"
      "6164663461362048454144006d756c74695f61636b207468696e2d7061636b2073696465"
      "2d62616e6420736964652d62616e642d36346b206f66732d64656c7461207368616c6c6f"
      "772064656570656e2d73696e63652064656570656e2d6e6f742064656570656e2d72656c"
      "6174697665206e6f2d70726f677265737320696e636c7564652d746167206d756c74695f"
      "61636b5f64657461696c6564206e6f2d646f6e652073796d7265663d484541443a726566"
      "732f68656164732f6d61696e206f626a6563742d666f726d61743d73686131206167656e"
      "743d6769742f322e35362e302d4c696e75780a3030336466386235613061346131346231"
      "63303362393238383161663937323933306364393361646634613620726566732f686561"
      "64732f6d61696e0a30303030")))

;: `git http-backend` upload-pack result for `gh-v2-request` (510 bytes).
(define gh-v2-fetch : String
  (gh-unhex
    (str_cat.str-cat
      "303031317368616c6c6f772d696e666f0a303033347368616c6c6f772066386235613061"
      "346131346231633033623932383831616639373239333063643933616466346136303030"
      "31303030647061636b66696c650a3030323302456e756d65726174696e67206f626a6563"
      "74733a20332c20646f6e652e0a3030383502436f756e74696e67206f626a656374733a20"
      "203333252028312f33290d436f756e74696e67206f626a656374733a2020363625202832"
      "2f33290d436f756e74696e67206f626a656374733a20313030252028332f33290d436f75"
      "6e74696e67206f626a656374733a20313030252028332f33292c20646f6e652e0a546f74"
      "616c30303365022033202864656c74612030292c207265757365642030202864656c7461"
      "2030292c207061636b2d7265757365642030202866726f6d2030290a3030623801504143"
      "4b00000002000000039407789c75ca310e83300c05d03da7f0dee5933ac1962ac4555ce2"
      "a80c1009b9f7e704bcf9c5e54e1babe8dcb37695490df6ad52d066cf99f95d203659d656"
      "92fde3372e0afac4ea0b29d72a2c00bd00206de338f6087f1e699c9e6e3e201e8ead0178"
      "9c33343030333151486470ddd9bccf6cbb0d7bc79d397bb6e7ec6ef853bd211c00987d0c"
      "b833789ccbc8e40200021700dc0cdf63038937614872eb6dcd5302a78441698230303036"
      "012a30303030")))

;: `git http-backend` upload-pack result for `gh-v0-request` (488 bytes).
(define gh-v0-fetch : String
  (gh-unhex
    (str_cat.str-cat
      "303033347368616c6c6f7720663862356130613461313462316330336239323838316166"
      "3937323933306364393361646634613630303030303030384e414b0a3030323302456e75"
      "6d65726174696e67206f626a656374733a20332c20646f6e652e0a3030383002436f756e"
      "74696e67206f626a656374733a20203333252028312f33290d436f756e74696e67206f62"
      "6a656374733a20203636252028322f33290d436f756e74696e67206f626a656374733a20"
      "313030252028332f33290d436f756e74696e67206f626a656374733a2031303025202833"
      "2f33292c20646f6e652e0a3030343302546f74616c2033202864656c74612030292c2072"
      "65757365642030202864656c74612030292c207061636b2d726575736564203020286672"
      "6f6d2030290a30306238015041434b00000002000000039407789c75ca310e83300c05d0"
      "3da7f0dee5933ac1962ac4555ce2a80c1009b9f7e704bcf9c5e54e1babe8dcb37695490d"
      "f6ad52d066cf99f95d203659d65692fde3372e0afac4ea0b29d72a2c00bd00206de338f6"
      "087f1e699c9e6e3e201e8ead01789c33343030333151486470ddd9bccf6cbb0d7bc79d39"
      "7bb6e7ec6ef853bd211c00987d0cb833789ccbc8e40200021700dc0cdf63038937614872"
      "eb6dcd5302a78441698230303036012a30303030")))

;: `git http-backend` upload-pack result for `gh-ls-request` (145 bytes).
(define gh-ls-refs : String
  (gh-unhex
    (str_cat.str-cat
      "303035306638623561306134613134623163303362393238383161663937323933306364"
      "393361646634613620484541442073796d7265662d7461726765743a726566732f686561"
      "64732f6d61696e0a30303364663862356130613461313462316330336239323838316166"
      "3937323933306364393361646634613620726566732f68656164732f6d61696e0a303030"
      "30")))

;: The v2 ls-refs request an ls-refs session plans for `gh-ls-prefixes`.
(define gh-ls-request : String
  (str_cat.str-cat
    (gh-pkt "command=ls-refs\n")
    (gh-pkt "object-format=sha1\n")
    "0001"
    (gh-pkt "peel\n")
    (gh-pkt "symrefs\n")
    (gh-pkt "unborn\n")
    (gh-pkt "ref-prefix HEAD\n")
    (gh-pkt "ref-prefix refs/heads/\n")
    "0000"))

;: The pack both fetch results carry on sideband 1 (180 bytes).
(define gh-pack : String
  (gh-unhex
    (str_cat.str-cat
      "5041434b00000002000000039407789c75ca310e83300c05d03da7f0dee5933ac1962ac4"
      "555ce2a80c1009b9f7e704bcf9c5e54e1babe8dcb37695490df6ad52d066cf99f95d2036"
      "59d65692fde3372e0afac4ea0b29d72a2c00bd00206de338f6087f1e699c9e6e3e201e8e"
      "ad01789c33343030333151486470ddd9bccf6cbb0d7bc79d397bb6e7ec6ef853bd211c00"
      "987d0cb833789ccbc8e40200021700dc0cdf63038937614872eb6dcd5302a7844169822a")))

;; --- scripted transport ------------------------------------------------------
;; Connection 1 serves `gh-input-1`, a fresh connection 2 serves `gh-input-2`.
;; Each read returns at most `gh-split` bytes; writes are taken whole. Bytes of
;; connection 1 past `gh-gate` are withheld (WouldBlock) until more than
;; `gh-gate-sent` request bytes were written, and connection 2 answers only
;; after more than `gh-gate-sent-2`: a server answers the POST once it arrived.
(define gh-input-1 : String
  "")
(define gh-input-2 : String
  "")
(define gh-at-1 : i64
  0)
(define gh-at-2 : i64
  0)
(define gh-sent-1 : String
  "")
(define gh-sent-2 : String
  "")
(define gh-closed-1 : i64
  0)
(define gh-closed-2 : i64
  0)
(define gh-split : i64
  65536)
(define gh-gate : i64
  -1)
(define gh-gate-sent : i64
  0)
(define gh-gate-sent-2 : i64
  -1)
(define gh-connects : i64
  0)
(define gh-pack-out : String
  "")
(define gh-progress : i64
  0)
(define gh-shallow : i64
  0)
(define gh-steps : i64
  0)
(define gh-refs-out : String
  "")
(define gh-chosen : String
  "")
(define gh-interrupt-at : i64
  -1)
(define gh-interrupt : exchange.HttpExchangeControl
  (exchange.HttpExchangeCancel))

(define (gh-reset [first : String] [second : String] [split : i64]) : unit
  (set! gh-input-1 first)
  (set! gh-input-2 second)
  (set! gh-at-1 0)
  (set! gh-at-2 0)
  (set! gh-sent-1 "")
  (set! gh-sent-2 "")
  (set! gh-closed-1 0)
  (set! gh-closed-2 0)
  (set! gh-split split)
  (set! gh-connects 0)
  (set! gh-pack-out "")
  (set! gh-progress 0)
  (set! gh-shallow 0)
  (set! gh-steps 0)
  (set! gh-refs-out "")
  (set! gh-chosen "")
  (set! gh-interrupt-at -1)
  (set! gh-gate -1)
  (set! gh-gate-sent 0)
  (set! gh-gate-sent-2 -1))

;: Withhold `second` on connection 1 until `sent` request bytes arrived.
(define (gh-reset-two
  [first : String]
  [second : String]
  [split : i64]
  [sent : i64]) : unit
  (let
    [gate : i64 (string.string-length (& first))]
    (gh-reset (str_cat.str-cat first second) "" split)
    (set! gh-gate gate)
    (set! gh-gate-sent (- sent 1))))

;: Request bytes of a whole fetch.
(define (gh-exchanged [v2 : bool]) : i64
  (let
    [post : String
      (if v2
        (gh-post-request (& gh-v2-request) true)
        (gh-post-request (& gh-v0-request) false))]
    (+
      (string.string-length (& gh-get-request))
      (string.string-length (& post)))))

(define (gh-fill [input : (& input str)] [at : i64] [output : (&mut bytes)]) : i64
  (let
    [count : i64 (- (string.string-length input) at)]
    (when
      (and (< at gh-gate) (> (+ at count) gh-gate))
      (set! count (- gh-gate at)))
    (when (> count gh-split) (set! count gh-split))
    (when
      (> count (byte_buf.bytes-mut-length output))
      (set! count (byte_buf.bytes-mut-length output)))
    (for [index (iterator.range 0 count)]
      (byte_buf.bytes-set!
        output
        index
        (cast (string.string-ref input (+ at index)) : u8)))
    count))

(define (gh-read [context : i64] [output : (&mut bytes)]) : exchange.HttpExchangeIo
  (gh-require
    (=
      (if (= context 1)
        gh-closed-1
        gh-closed-2)
      0)
    "read after close")
  (when
    (and
      (= context 1)
      (= gh-at-1 gh-gate)
      (< gh-at-1 (string.string-length (& gh-input-1)))
      (<= (string.string-length (& gh-sent-1)) gh-gate-sent))
    (return (exchange.HttpExchangeWouldBlock)))
  (when
    (and (= context 2) (<= (string.string-length (& gh-sent-2)) gh-gate-sent-2))
    (return (exchange.HttpExchangeWouldBlock)))
  (let
    [count : i64
      (if (= context 1)
        (gh-fill (& gh-input-1) gh-at-1 output)
        (gh-fill (& gh-input-2) gh-at-2 output))]
    (if (= context 1)
      (set! gh-at-1 (+ gh-at-1 count))
      (set! gh-at-2 (+ gh-at-2 count)))
    (if (= count 0)
      (exchange.HttpExchangeTerminal (body.HttpBodyOrderlyEof))
      (exchange.HttpExchangeProgress count))))

(define (gh-write [context : i64] [input : (& bytes)]) : exchange.HttpExchangeIo
  (gh-require
    (=
      (if (= context 1)
        gh-closed-1
        gh-closed-2)
      0)
    "write after close")
  (let
    [text : String (byte_buf.bytes-to-string input)]
    (if (= context 1)
      (set! gh-sent-1 (str_cat.str-cat (string.copy (& gh-sent-1)) text))
      (set! gh-sent-2 (str_cat.str-cat (string.copy (& gh-sent-2)) text)))
    (exchange.HttpExchangeProgress (byte_buf.bytes-length input))))

(define (gh-close [context : i64]) : unit
  (if (= context 1)
    (set! gh-closed-1 (+ gh-closed-1 1))
    (set! gh-closed-2 (+ gh-closed-2 1))))

(define (gh-connection [context : i64]) : exchange.HttpExchangeConnection
  (exchange.exchange-open
    (exchange.exchange-adapter
      context
      gh-read
      gh-write
      gh-close
      (body.HttpBodyPlainTransport))))

;; --- outcomes ----------------------------------------------------------------
(define (gh-decimal [value : i64]) : String
  (let
    [digits : String "0123456789"]
    [out : String ""]
    (while true
      (set!
        out
        (str_cat.str-cat (string.substring (& digits) (% value 10) 1) out))
      (set! value (/ value 10))
      (when (= value 0) (return out)))
    out))

(define (gh-kind-name [kind : (& kind gh.GitHttpRequestKind)]) : String
  (match kind
    [(GitHttpDiscovery) "discovery"]
    [(GitHttpUploadPack) "upload-pack"]))

(define (gh-fault-name [fault : (& fault gh.GitHttpFault)]) : String
  (match fault
    [(GitHttpFaultEof) "Eof"]
    [(GitHttpFaultReset) "Reset"]
    [(GitHttpFaultTls) "Tls"]
    [(GitHttpFaultIo) "Io"]
    [(GitHttpFaultHead) "Head"]
    [(GitHttpFaultRequestBody) "RequestBody"]
    [(GitHttpFaultBody) "Body"]
    [(GitHttpFaultSuffix) "Suffix"]))

(define (gh-protocol-name [error : (& error pkt.GitProtocolError)]) : String
  (match error
    [(TruncatedPacket) "TruncatedPacket"]
    [(TruncatedResponse) "TruncatedResponse"]
    [(TrailingBytes) "TrailingBytes"]
    [(InvalidLengthHex) "InvalidLengthHex"]
    [(MissingAdvertisement) "MissingAdvertisement"]
    [(MalformedAdvertisement) "MalformedAdvertisement"]
    [(MalformedRef) "MalformedRef"]
    [(UnexpectedPacket) "UnexpectedPacket"]
    [_ "Other"]))

(define (gh-error-name [error : (& error gh.GitHttpError)]) : String
  (match error
    [(GitHttpInvalidEndpoint) "InvalidEndpoint"]
    [(GitHttpInvalidLimits) "InvalidLimits"]
    [(GitHttpRequestRejected kind)
      (str_cat.str-cat "RequestRejected:" (gh-kind-name kind))]
    [(GitHttpRequestLimit) "RequestLimit"]
    [(GitHttpRedirect kind code)
      (str_cat.str-cat "Redirect:" (gh-kind-name kind) ":" (gh-decimal code))]
    [(GitHttpAuthentication kind code)
      (str_cat.str-cat
        "Authentication:"
        (gh-kind-name kind)
        ":"
        (gh-decimal code))]
    [(GitHttpStatus kind code)
      (str_cat.str-cat "Status:" (gh-kind-name kind) ":" (gh-decimal code))]
    [(GitHttpMediaType kind) (str_cat.str-cat "MediaType:" (gh-kind-name kind))]
    [(GitHttpServicePreamble) "ServicePreamble"]
    [(GitHttpTrailingResponse) "TrailingResponse"]
    [(GitHttpBodyLimit kind) (str_cat.str-cat "BodyLimit:" (gh-kind-name kind))]
    [(GitHttpCancelled kind) (str_cat.str-cat "Cancelled:" (gh-kind-name kind))]
    [(GitHttpTimedOut kind) (str_cat.str-cat "TimedOut:" (gh-kind-name kind))]
    [(GitHttpFaulted kind fault)
      (str_cat.str-cat "Faulted:" (gh-kind-name kind) ":" (gh-fault-name fault))]
    [(GitHttpProtocol kind protocol)
      (str_cat.str-cat
        "Protocol:"
        (gh-kind-name kind)
        ":"
        (gh-protocol-name protocol))]
    [(GitHttpRemoteFailed text) (str_cat.str-cat "Remote:" (string.copy text))]))

(define (gh-facts-name [facts : (& facts proto.GitFetchFacts)]) : String
  (str_cat.str-cat
    (match (& facts.version)
      [(V0) "v0"]
      [(V1) "v1"]
      [(V2) "v2"])
    (if facts.deepen
      " deepen"
      "")
    (if facts.ofs-delta
      " ofs-delta"
      "")))

(define (gh-control) : exchange.HttpExchangeControl
  (set! gh-steps (+ gh-steps 1))
  (if (= gh-steps gh-interrupt-at)
    (match (& gh-interrupt)
      [(HttpExchangeTimeout) (exchange.HttpExchangeTimeout)]
      [_ (exchange.HttpExchangeCancel)])
    (exchange.HttpExchangeContinue)))

;: Record listed refs as `name=id[->target]` and choose the id of
;: `refs/heads/main` as the want.
(define (gh-record-refs [refs : (& refs (__tl_dyn-array proto.GitLsRef))]) : unit
  (for [index (iterator.range 0 (array-length refs))]
    (match (& (array-ref refs index))
      [(Ref ref)
        (when
          (string.eq (& ref.name) "refs/heads/main")
          (set! gh-chosen (string.copy (& ref.id.hex))))
        (set!
          gh-refs-out
          (str_cat.str-cat
            (string.copy (& gh-refs-out))
            (string.copy (& ref.name))
            "="
            (string.copy (& ref.id.hex))
            (if ref.has-symref
              (str_cat.str-cat "->" (string.copy (& ref.symref-target)))
              "")
            ","))]
      [(Unborn name _)
        (set!
          gh-refs-out
          (str_cat.str-cat
            (string.copy (& gh-refs-out))
            "unborn "
            (string.copy name)
            ","))])))

;: Drive a fetch to its end. Pack bytes, progress and shallow events are
;: recorded; the result names the facts and connection disposition, or the
;: error.
(define (gh-drive [step : gh.GitHttpStep]) : String
  (gh-require (< gh-steps 20000) "the fetch makes progress")
  (match step
    [(GitHttpWait _ transport)
      (gh-drive (gh.git-http-step transport (gh-control)))]
    [(GitHttpNeedConnection transport)
      (set! gh-connects (+ gh-connects 1))
      (gh-drive (gh.git-http-connect transport (gh-connection 2)))]
    [(GitHttpPack bytes transport)
      (set! gh-pack-out (str_cat.str-cat (string.copy (& gh-pack-out)) bytes))
      (gh-drive (gh.git-http-step transport (gh-control)))]
    [(GitHttpProgress _ transport)
      (set! gh-progress (+ gh-progress 1))
      (gh-drive (gh.git-http-step transport (gh-control)))]
    [(GitHttpShallow id transport)
      (gh-require (string.eq (& id.hex) (& gh-want)) "shallow boundary")
      (set! gh-shallow (+ gh-shallow 1))
      (gh-drive (gh.git-http-step transport (gh-control)))]
    [(GitHttpRefs refs transport)
      (gh-record-refs (& refs))
      (gh-drive (gh.git-http-step transport (gh-control)))]
    [(GitHttpNeedWants transport)
      (let
        [wants : (__tl_dyn-array String) (__tl_make-array String 0)]
        (__tl_array-push! wants (string.copy (& gh-chosen)))
        (gh-drive (gh.git-http-want transport wants)))]
    [(GitHttpComplete facts disposition)
      (str_cat.str-cat
        (gh-facts-name (& facts))
        (match disposition
          [(HttpExchangeReusable connection)
            (exchange.exchange-close connection)
            " reusable"]
          [(HttpExchangeClosed) " closed"]))]
    [(GitHttpFailed error) (gh-error-name (& error))]))

(define (gh-url [text : String]) : url.HttpUrl
  (match (url.parse-http-url (& text) (url.default-url-limits))
    [(HttpUrlOk value) value]
    [(HttpUrlErr _) (io.panic "gh-url")]))

(define (gh-wants [count : i64]) : (__tl_dyn-array String)
  (let
    [wants : (__tl_dyn-array String) (__tl_make-array String 0)]
    (__tl_array-push! wants (string.copy (& gh-want)))
    (for [index (iterator.range 1 count)]
      (__tl_array-push!
        wants
        (str_cat.str-cat
          "00000000000000000000000000000000000000"
          (gh-hex (+ 16 index)))))
    wants))

(define (gh-fetch-with
  [limits : gh.GitHttpLimits]
  [protocol : proto.GitProtocolLimits]
  [wants : i64]) : String
  (match (gh.git-http-endpoint (& (gh-url "http://example.test/repo.git")))
    [(Err) (io.panic "endpoint")]
    [(Ok endpoint)
      (gh-drive
        (gh.git-http-start
          endpoint
          (proto.git-session-new
            (gh-wants wants)
            (proto.GitFetchOptions true true false)
            protocol)
          limits
          (gh-connection 1)))]))

(define (gh-fetch) : String
  (gh-fetch-with
    (gh.git-http-default-limits)
    (proto.git-protocol-default-limits)
    1))

;: Fetch `refs/heads/main` after listing `HEAD` and `refs/heads/`.
(define (gh-fetch-ls) : String
  (match (gh.git-http-endpoint (& (gh-url "http://example.test/repo.git")))
    [(Err) (io.panic "endpoint")]
    [(Ok endpoint)
      (let
        [prefixes : (__tl_dyn-array String) (__tl_make-array String 0)]
        (__tl_array-push! prefixes "HEAD")
        (__tl_array-push! prefixes "refs/heads/")
        (gh-drive
          (gh.git-http-start
            endpoint
            (proto.git-session-new-ls-refs
              (proto.GitLsRefsOptions prefixes true 65536 true)
              (proto.GitFetchOptions true true false)
              (proto.git-protocol-default-limits))
            (gh.git-http-default-limits)
            (gh-connection 1))))]))

;; --- HTTP responses ----------------------------------------------------------
(define (gh-chunks [payload : (& payload str)] [size : i64]) : String
  (let
    [out : String ""]
    [count : i64 (string.string-length payload)]
    [at : i64 0]
    (while (< at count)
      (let
        [take : i64
          (if (< (- count at) size)
            (- count at)
            size)]
        (set!
          out
          (str_cat.str-cat
            out
            (gh-hex take)
            "\r\n"
            (string.substring payload at take)
            "\r\n"))
        (set! at (+ at take))))
    (str_cat.str-cat out "0\r\n\r\n")))

(define (gh-http
  [status : String]
  [headers : String]
  [payload : String]
  [chunked : bool]) : String
  (if chunked
    (str_cat.str-cat
      "HTTP/1.1 "
      status
      "\r\n"
      headers
      "Transfer-Encoding: chunked\r\n\r\n"
      (gh-chunks (& payload) 97))
    (str_cat.str-cat
      "HTTP/1.1 "
      status
      "\r\n"
      headers
      "Content-Length: "
      (gh-decimal (string.string-length (& payload)))
      "\r\n\r\n"
      payload)))

(define gh-advert-type : String
  "Content-Type: application/x-git-upload-pack-advertisement\r\n")
(define gh-result-type : String
  "Content-Type: application/x-git-upload-pack-result\r\n")

(define (gh-advert [payload : (& payload str)] [chunked : bool]) : String
  (gh-http
    "200 OK"
    (string.copy (& gh-advert-type))
    (string.copy payload)
    chunked))

(define (gh-result [payload : (& payload str)] [chunked : bool]) : String
  (gh-http
    "200 OK"
    (string.copy (& gh-result-type))
    (string.copy payload)
    chunked))

(define gh-get-request : String
  "GET /repo.git/info/refs?service=git-upload-pack HTTP/1.1\r\nHost: example.test\r\nGit-Protocol: version=2\r\n\r\n")

(define (gh-post-request [body : (& body str)] [v2 : bool]) : String
  (str_cat.str-cat
    "POST /repo.git/git-upload-pack HTTP/1.1\r\nHost: example.test\r\nContent-Type: application/x-git-upload-pack-request\r\nAccept: application/x-git-upload-pack-result\r\n"
    (if v2
      "Git-Protocol: version=2\r\n"
      "")
    "Content-Length: "
    (gh-decimal (string.string-length body))
    "\r\n\r\n"
    (string.copy body)))

(define (gh-is [actual : String] [expected : String] [message : String]) : unit
  (unless
    (string.eq (& actual) (& expected))
    (io.panic (str_cat.str-cat message ": got " actual))))

;; --- endpoint ----------------------------------------------------------------
(define (gh-targets [text : String]) : String
  (match (gh.git-http-endpoint (& (gh-url text)))
    [(Err) "Err"]
    [(Ok endpoint)
      (str_cat.str-cat
        (url.http-url-request-target (& endpoint.discovery))
        " "
        (url.http-url-request-target (& endpoint.upload-pack)))]))

(test
  git-http-endpoint-derives-the-two-service-urls
  (gh-is
    (gh-targets "http://example.test/repo.git")
    "/repo.git/info/refs?service=git-upload-pack /repo.git/git-upload-pack"
    "plain repository path")
  (gh-is
    (gh-targets "https://example.test:8443/a/repo.git/")
    "/a/repo.git/info/refs?service=git-upload-pack /a/repo.git/git-upload-pack"
    "one trailing slash is dropped")
  (gh-is
    (gh-targets "http://example.test/repo.git//")
    "/repo.git//info/refs?service=git-upload-pack /repo.git//git-upload-pack"
    "only one trailing slash is dropped")
  (gh-is
    (gh-targets "http://example.test/")
    "/info/refs?service=git-upload-pack /git-upload-pack"
    "root repository")
  (gh-is
    (gh-targets "http://example.test/r?token=a&b=c")
    "/r/info/refs?token=a&b=c&service=git-upload-pack /r/git-upload-pack?token=a&b=c"
    "an existing query is kept on both requests")
  (gh-is
    (gh-targets "http://example.test/r?")
    "/r/info/refs?service=git-upload-pack /r/git-upload-pack?"
    "an empty query")
  (gh-is
    (gh-targets "http://example.test/r?servicex=1")
    "/r/info/refs?servicex=1&service=git-upload-pack /r/git-upload-pack?servicex=1"
    "a longer key is not service")
  (gh-is
    (gh-targets "http://example.test/r?service=x")
    "Err"
    "an existing service parameter")
  (gh-is
    (gh-targets "http://example.test/r?a=1&service")
    "Err"
    "a bare service key")
  (gh-is (gh-targets "http://example.test/r#frag") "Err" "a fragment")
  (gh-require
    (match (url.parse-http-url
      "http://user:secret@example.test/r"
      (url.default-url-limits))
      [(HttpUrlOk _) false]
      [(HttpUrlErr _) true])
    "userinfo never reaches the adapter"))

;; --- end to end --------------------------------------------------------------
(define (gh-v2-script [chunked : bool] [split : i64]) : unit
  (gh-reset-two
    (gh-advert (& gh-v2-refs) chunked)
    (gh-result (& gh-v2-fetch) chunked)
    split
    (gh-exchanged true)))

(define (gh-v0-script [chunked : bool] [split : i64]) : unit
  (gh-reset-two
    (gh-advert (& gh-v0-refs) chunked)
    (gh-result (& gh-v0-fetch) chunked)
    split
    (gh-exchanged false)))

(define (gh-check-fetch [v2 : bool] [label : String]) : unit
  (gh-is
    (string.copy (& gh-sent-1))
    (str_cat.str-cat
      (string.copy (& gh-get-request))
      (if v2
        (gh-post-request (& gh-v2-request) true)
        (gh-post-request (& gh-v0-request) false)))
    (str_cat.str-cat label " request bytes"))
  (gh-require
    (string.eq (& gh-pack-out) (& gh-pack))
    (str_cat.str-cat label " pack bytes"))
  (gh-require (= gh-shallow 1) (str_cat.str-cat label " shallow boundary"))
  (gh-require (> gh-progress 0) (str_cat.str-cat label " progress"))
  (gh-require (= gh-closed-1 1) (str_cat.str-cat label " closed once"))
  (gh-require (= gh-connects 0) (str_cat.str-cat label " one connection")))

(test
  git-http-v2-fetch-over-one-connection
  (gh-v2-script false 65536)
  (gh-is (gh-fetch) "v2 deepen ofs-delta closed" "v2 outcome")
  (gh-check-fetch true "v2"))

(test
  git-http-v0-fallback-sends-no-protocol-header
  (gh-v0-script false 65536)
  (gh-is (gh-fetch) "v0 deepen ofs-delta closed" "v0 outcome")
  (gh-check-fetch false "v0"))

(test
  git-http-every-small-read-split-and-framing
  (for [split (iterator.range 1 18)]
    (for [mode (iterator.range 0 4)]
      (let
        [v2 : bool (< mode 2)]
        [chunked : bool (= (% mode 2) 1)]
        (if v2
          (gh-v2-script chunked split)
          (gh-v0-script chunked split))
        (gh-is
          (gh-fetch)
          (if v2
            "v2 deepen ofs-delta closed"
            "v0 deepen ofs-delta closed")
          (str_cat.str-cat
            "split "
            (gh-decimal split)
            " mode "
            (gh-decimal mode)))
        (gh-check-fetch v2 (str_cat.str-cat "split " (gh-decimal split)))))))

(test
  git-http-larger-read-splits
  (for [index (iterator.range 0 6)]
    (let
      [split : i64 (* 61 (+ index 1))]
      (gh-v2-script (= (% index 2) 0) split)
      (gh-is (gh-fetch) "v2 deepen ofs-delta closed" "v2 split")
      (gh-check-fetch true "v2 split")
      (gh-v0-script (= (% index 2) 1) split)
      (gh-is (gh-fetch) "v0 deepen ofs-delta closed" "v0 split")
      (gh-check-fetch false "v0 split"))))

(test
  git-http-closed-discovery-connection-asks-for-a-fresh-one
  (gh-reset
    (gh-http
      "200 OK"
      (str_cat.str-cat "Connection: close\r\n" gh-advert-type)
      (string.copy (& gh-v2-refs))
      false)
    (gh-result (& gh-v2-fetch) true)
    7)
  (set!
    gh-gate-sent-2
    (- (gh-exchanged true) (+ (string.string-length (& gh-get-request)) 1)))
  (gh-is (gh-fetch) "v2 deepen ofs-delta closed" "fresh connection outcome")
  (gh-require (= gh-connects 1) "one fresh connection")
  (gh-is
    (string.copy (& gh-sent-1))
    (string.copy (& gh-get-request))
    "GET alone on the first")
  (gh-is
    (string.copy (& gh-sent-2))
    (gh-post-request (& gh-v2-request) true)
    "POST alone on the second")
  (gh-require (and (= gh-closed-1 1) (= gh-closed-2 1)) "both closed once")
  (gh-require
    (string.eq (& gh-pack-out) (& gh-pack))
    "pack over the fresh connection"))

;; --- failures ----------------------------------------------------------------
;: The outcome of a fetch whose discovery response is `first` and whose
;: upload-pack response (released once the v2 POST arrived) is `second`.
(define (gh-outcome [first : String] [second : String] [split : i64]) : String
  (gh-reset-two first second split (gh-exchanged true))
  (gh-fetch))

(define (gh-discovery-only [label : String]) : unit
  (gh-is
    (string.copy (& gh-sent-1))
    (string.copy (& gh-get-request))
    (str_cat.str-cat label ": nothing but the GET was sent"))
  (gh-require (= gh-closed-1 1) (str_cat.str-cat label ": closed once")))

(define (gh-good-advert) : String
  (gh-advert (& gh-v2-refs) false))

(define (gh-good-result) : String
  (gh-result (& gh-v2-fetch) false))

(test
  git-http-statuses-are-typed-and-never-followed
  (gh-is
    (gh-outcome
      (gh-http
        "301 Moved Permanently"
        "Location: http://user:secret@other.test/repo.git/info/refs?token=secret\r\n"
        ""
        false)
      ""
      65536)
    "Redirect:discovery:301"
    "discovery redirect")
  (gh-discovery-only "redirect")
  (gh-is
    (gh-outcome
      (gh-http "307 Temporary Redirect" "Location: /elsewhere\r\n" "" false)
      ""
      3)
    "Redirect:discovery:307"
    "temporary redirect")
  (gh-is
    (gh-outcome
      (gh-http
        "401 Unauthorized"
        "WWW-Authenticate: Basic realm=\"secret\"\r\n"
        "denied"
        false)
      ""
      65536)
    "Authentication:discovery:401"
    "authentication challenge")
  (gh-discovery-only "authentication")
  (gh-is
    (gh-outcome
      (gh-http "407 Proxy Authentication Required" "" "" false)
      ""
      65536)
    "Authentication:discovery:407"
    "proxy authentication")
  (gh-is
    (gh-outcome
      (gh-http "404 Not Found" "" "Repository not found\n" true)
      ""
      65536)
    "Status:discovery:404"
    "missing repository")
  (gh-is
    (gh-outcome (gh-http "204 No Content" "" "" false) "" 65536)
    "Status:discovery:204"
    "a success without content")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-http "500 Internal Server Error" "" "boom" false)
      65536)
    "Status:upload-pack:500"
    "upload-pack server error")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-http "302 Found" "Location: http://other.test/\r\n" "" false)
      65536)
    "Redirect:upload-pack:302"
    "upload-pack redirect")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-http "401 Unauthorized" "WWW-Authenticate: Basic\r\n" "" false)
      65536)
    "Authentication:upload-pack:401"
    "upload-pack authentication"))

(test
  git-http-media-types-are-exact
  (gh-is
    (gh-outcome
      (gh-http
        "200 OK"
        "Content-Type: text/plain\r\n"
        (str_cat.str-cat (string.copy (& gh-want)) "\trefs/heads/main\n")
        false)
      ""
      65536)
    "MediaType:discovery"
    "dumb HTTP refs")
  (gh-discovery-only "dumb HTTP")
  (gh-is
    (gh-outcome
      (gh-http "200 OK" "" (string.copy (& gh-v2-refs)) false)
      ""
      65536)
    "MediaType:discovery"
    "no content type")
  (gh-is
    (gh-outcome
      (gh-http
        "200 OK"
        (string.copy (& gh-result-type))
        (string.copy (& gh-v2-refs))
        false)
      ""
      65536)
    "MediaType:discovery"
    "the result type on discovery")
  (gh-is
    (gh-outcome
      (gh-http
        "200 OK"
        "Content-Type: application/x-git-upload-pack-advertisement-x\r\n"
        (string.copy (& gh-v2-refs))
        false)
      ""
      65536)
    "MediaType:discovery"
    "a longer media type")
  (gh-is
    (gh-outcome
      (gh-http
        "200 OK"
        (str_cat.str-cat
          (string.copy (& gh-advert-type))
          "Content-Type: text/html\r\n")
        (string.copy (& gh-v2-refs))
        false)
      ""
      65536)
    "MediaType:discovery"
    "two content types")
  (gh-is
    (gh-outcome
      (gh-http
        "200 OK"
        "Content-Type: Application/X-Git-Upload-Pack-Advertisement ; charset=utf-8\r\n"
        (string.copy (& gh-v2-refs))
        false)
      (gh-good-result)
      65536)
    "v2 deepen ofs-delta closed"
    "case and parameters do not change the media type")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-http
        "200 OK"
        (string.copy (& gh-advert-type))
        (string.copy (& gh-v2-fetch))
        false)
      65536)
    "MediaType:upload-pack"
    "the advertisement type on the result"))

(test
  git-http-service-preamble-is-required-for-legacy
  (gh-is
    (gh-outcome
      (gh-advert
        (&
          (string.substring
            (& gh-v0-refs)
            34
            (- (string.string-length (& gh-v0-refs)) 34)))
        false)
      ""
      65536)
    "ServicePreamble"
    "a v0 advertisement without its preamble")
  (gh-discovery-only "preamble")
  (gh-is
    (gh-outcome
      (gh-advert
        (&
          (str_cat.str-cat
            (gh-pkt "# service=git-receive-pack\n")
            "0000"
            (string.substring
              (& gh-v0-refs)
              34
              (- (string.string-length (& gh-v0-refs)) 34))))
        false)
      ""
      1)
    "ServicePreamble"
    "another service")
  (gh-is
    (gh-outcome (gh-advert "" false) "" 65536)
    "ServicePreamble"
    "an empty advertisement")
  (gh-is
    (gh-outcome (gh-advert "001e# service=git-upload-pack\n" true) "" 65536)
    "ServicePreamble"
    "a preamble without its flush"))

(test
  git-http-advertisement-must-end-at-its-flush
  (for [split (iterator.range 1 42)]
    (gh-is
      (gh-outcome
        (gh-advert
          (& (str_cat.str-cat (string.copy (& gh-v2-refs)) "0000"))
          (= (% split 2) 0))
        (gh-good-result)
        split)
      "TrailingResponse"
      (str_cat.str-cat "v2 trailing advertisement, split " (gh-decimal split)))
    (gh-discovery-only "trailing advertisement"))
  (gh-is
    (gh-outcome
      (gh-advert
        (& (str_cat.str-cat (string.copy (& gh-v0-refs)) "0008NAK\n"))
        false)
      (gh-good-result)
      65536)
    "TrailingResponse"
    "v0 trailing advertisement"))

(define (gh-limits [request : i64] [discovery : i64] [response : i64]) : gh.GitHttpLimits
  (gh.GitHttpLimits
    (exchange.default-exchange-limits)
    (encode.default-request-body-limits)
    request
    discovery
    response))

(define (gh-limited [limits : gh.GitHttpLimits] [chunked : bool]) : String
  (gh-v2-script chunked 64)
  (gh-fetch-with limits (proto.git-protocol-default-limits) 1))

(test
  git-http-bodies-and-requests-are-bounded
  (gh-is
    (gh-limited (gh-limits 1048576 100 4096) false)
    "BodyLimit:discovery"
    "a declared advertisement over the bound")
  (gh-is
    (gh-limited (gh-limits 1048576 100 4096) true)
    "BodyLimit:discovery"
    "a chunked advertisement over the bound")
  (gh-discovery-only "advertisement bound")
  (gh-is
    (gh-limited (gh-limits 1048576 137 4096) true)
    "v2 deepen ofs-delta closed"
    "an advertisement at the bound")
  (gh-is
    (gh-limited (gh-limits 1048576 4096 200) false)
    "BodyLimit:upload-pack"
    "a declared result over the bound")
  (gh-is
    (gh-limited (gh-limits 1048576 4096 200) true)
    "BodyLimit:upload-pack"
    "a chunked result over the bound")
  (gh-is
    (gh-limited (gh-limits 100 4096 4096) false)
    "RequestLimit"
    "a POST body over the request bound")
  (gh-discovery-only "request bound")
  (gh-v2-script false 64)
  (gh-is
    (gh-fetch-with
      (gh.git-http-default-limits)
      (proto.GitProtocolLimits 2 256 1024 1048576)
      3)
    "RequestLimit"
    "more wants than the session's ref limit")
  (gh-discovery-only "want limit")
  (gh-v2-script false 64)
  (gh-is
    (gh-fetch-with
      (gh-limits 0 4096 4096)
      (proto.git-protocol-default-limits)
      1)
    "InvalidLimits"
    "invalid limits")
  (gh-require
    (and (= gh-closed-1 1) (= (string.string-length (& gh-sent-1)) 0))
    "invalid limits close the connection before any write"))

(define (gh-prefix [text : (& text str)] [count : i64]) : String
  (string.substring text 0 count))

(define (gh-drop-tail [text : String] [count : i64]) : String
  (gh-prefix (& text) (- (string.string-length (& text)) count)))

(test
  git-http-truncation-is-typed
  (gh-is
    (gh-outcome "HTTP/1.1 200 OK\r\nContent-Ty" "" 5)
    "Faulted:discovery:Eof"
    "a truncated response head")
  (gh-is
    (gh-outcome
      (str_cat.str-cat
        "HTTP/1.1 200 OK\r\n"
        (string.copy (& gh-advert-type))
        "Content-Length: 200\r\n\r\n"
        (string.copy (& gh-v2-refs)))
      ""
      65536)
    "Faulted:discovery:Body"
    "an advertisement shorter than its length")
  (gh-is
    (gh-outcome (gh-advert (& (gh-prefix (& gh-v2-refs) 100)) false) "" 7)
    "Protocol:discovery:TruncatedPacket"
    "an advertisement cut inside a packet")
  (gh-is
    (gh-outcome (gh-advert (& (gh-prefix (& gh-v2-refs) 133)) true) "" 7)
    "Protocol:discovery:TruncatedResponse"
    "an advertisement without its flush")
  (gh-discovery-only "truncated advertisement")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-result (& (gh-prefix (& gh-v2-fetch) 300)) false)
      11)
    "Protocol:upload-pack:TruncatedPacket"
    "a result cut inside the pack")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-result
        (&
          (gh-prefix
            (& gh-v2-fetch)
            (- (string.string-length (& gh-v2-fetch)) 4)))
        true)
      11)
    "Protocol:upload-pack:TruncatedResponse"
    "a result without its terminal flush")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-drop-tail (gh-result (& gh-v2-fetch) true) 5)
      11)
    "Faulted:upload-pack:Body"
    "a chunked result without its last chunk")
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-result
        (& (str_cat.str-cat (string.copy (& gh-v2-fetch)) "0000"))
        false)
      11)
    "Protocol:upload-pack:TrailingBytes"
    "bytes after the pack's terminal flush"))

(define (gh-byte [value : i64]) : String
  (let
    [out : buf_core.ByteBufBuilder (buf_core.byte-buf-builder-with-capacity 1)]
    (buf_core.byte-buf-builder-push (&mut out) (cast value : u8))
    (buf_core.byte-buf-builder-finish-string (& out))))

(test
  git-http-remote-error-text-is-bounded-and-sanitized
  (gh-is
    (gh-outcome
      (gh-good-advert)
      (gh-result
        (&
          (gh-pkt
            (str_cat.str-cat
              "ERR upload-pack: not our ref "
              (gh-byte 27)
              "[31mred"
              (gh-byte 0)
              "\n")))
        false)
      9)
    "Remote:upload-pack: not our ref ?[31mred?"
    "remote fatal text")
  (let
    [long : buf_core.ByteBufBuilder
      (buf_core.byte-buf-builder-with-capacity 3000)]
    (for [_ (iterator.range 0 3000)]
      (buf_core.byte-buf-builder-push (&mut long) (cast 97 : u8)))
    (let
      [outcome : String
        (gh-outcome
          (gh-good-advert)
          (gh-result
            (&
              (gh-pkt
                (str_cat.str-cat
                  "ERR "
                  (buf_core.byte-buf-builder-finish-string (& long)))))
            true)
          65536)]
      (gh-require
        (= (string.string-length (& outcome)) (+ 7 1024))
        "remote text is cut to max-text-bytes"))))

(test
  git-http-cancellation-and-timeout-at-every-step
  (gh-v2-script false 13)
  (gh-is (gh-fetch) "v2 deepen ofs-delta closed" "uninterrupted run")
  (let
    [total : i64 gh-steps]
    [full : String (string.copy (& gh-sent-1))]
    (for [at (iterator.range 1 total)]
      (gh-v2-script (= (% at 2) 0) 13)
      (set! gh-interrupt-at at)
      (set!
        gh-interrupt
        (if (= (% at 3) 0)
          (exchange.HttpExchangeTimeout)
          (exchange.HttpExchangeCancel)))
      (let
        [outcome : String (gh-fetch)]
        (gh-require
          (or
            (proto.git-protocol-starts-with? (& outcome) "Cancelled:")
            (proto.git-protocol-starts-with? (& outcome) "TimedOut:"))
          (str_cat.str-cat "interrupted at " (gh-decimal at) ": " outcome))
        (gh-require (= gh-steps at) "the interrupted step is the last one")
        (gh-require
          (= gh-closed-1 1)
          "an interrupted fetch closes its connection once")
        (gh-require
          (proto.git-protocol-starts-with? (& full) (& gh-sent-1))
          "an interrupted fetch never repeats or splices a request")))))

;; --- ls-refs -----------------------------------------------------------------
;: The ls-refs flow over v2: discovery and the ls-refs result on connection 1
;: (the result released once the ls-refs POST arrived), the fetch result on
;: connection 2 once the fetch POST arrived.
(define (gh-ls-script
  [ls-result : String]
  [fetch-result : String]
  [split : i64]) : unit
  (let
    [ls-post : String (gh-post-request (& gh-ls-request) true)]
    [fetch-post : String (gh-post-request (& gh-v2-request) true)]
    (gh-reset-two
      (gh-advert (& gh-v2-refs) (= (% split 2) 0))
      ls-result
      split
      (+
        (string.string-length (& gh-get-request))
        (string.string-length (& ls-post))))
    (set! gh-input-2 fetch-result)
    (set! gh-gate-sent-2 (- (string.string-length (& fetch-post)) 1))))

(define (gh-main-refs) : String
  (str_cat.str-cat
    "HEAD="
    (string.copy (& gh-want))
    "->refs/heads/main,refs/heads/main="
    (string.copy (& gh-want))
    ","))

(test
  git-http-v2-ls-refs-then-fetch-in-every-small-split
  (for [split (iterator.range 1 18)]
    (let
      [chunked : bool (= (% split 3) 0)]
      (gh-ls-script
        (gh-result (& gh-ls-refs) chunked)
        (gh-result (& gh-v2-fetch) (not chunked))
        split)
      (gh-is
        (gh-fetch-ls)
        "v2 deepen ofs-delta closed"
        (str_cat.str-cat "ls-refs fetch, split " (gh-decimal split)))
      (gh-is (string.copy (& gh-refs-out)) (gh-main-refs) "listed refs")
      (gh-is
        (string.copy (& gh-sent-1))
        (str_cat.str-cat
          (string.copy (& gh-get-request))
          (gh-post-request (& gh-ls-request) true))
        "GET and ls-refs POST bytes")
      (gh-is
        (string.copy (& gh-sent-2))
        (gh-post-request (& gh-v2-request) true)
        "fetch POST bytes on a fresh connection")
      (gh-require (= gh-connects 1) "the closed ls-refs connection is replaced")
      (gh-require (string.eq (& gh-pack-out) (& gh-pack)) "ls-refs pack bytes")
      (gh-require
        (and (= gh-closed-1 1) (= gh-closed-2 1))
        "both connections closed once"))))

(test
  git-http-v0-ls-refs-lists-the-advertisement
  (for [split (iterator.range 1 6)]
    (gh-v0-script (= split 2) (* split 11))
    (gh-is
      (gh-fetch-ls)
      "v0 deepen ofs-delta closed"
      "v0 ls-refs fetch outcome")
    (gh-is
      (string.copy (& gh-refs-out))
      (str_cat.str-cat
        "HEAD="
        (string.copy (& gh-want))
        ",refs/heads/main="
        (string.copy (& gh-want))
        ",")
      "advertised refs (a v0 symref is only a capability)")
    (gh-check-fetch false "v0 ls-refs")))

(test
  git-http-ls-refs-response-failures
  (gh-ls-script
    (gh-result (& (str_cat.str-cat (string.copy (& gh-ls-refs)) "0000")) false)
    (gh-result (& gh-v2-fetch) false)
    5)
  (gh-is (gh-fetch-ls) "TrailingResponse" "bytes after the ls-refs flush")
  (gh-require
    (= (string.string-length (& gh-sent-2)) 0)
    "no fetch POST after a trailing ls-refs response")
  (gh-ls-script
    (gh-result (& (str_cat.str-cat (string.copy (& gh-ls-refs)) "0000")) false)
    (gh-result (& gh-v2-fetch) false)
    65536)
  (gh-is (gh-fetch-ls) "TrailingResponse" "trailing bytes in the same read")
  (gh-ls-script
    (gh-advert (& gh-ls-refs) false)
    (gh-result (& gh-v2-fetch) false)
    7)
  (gh-is (gh-fetch-ls) "MediaType:upload-pack" "an ls-refs result media type")
  (gh-ls-script
    (gh-result (& (gh-drop-tail (string.copy (& gh-ls-refs)) 4)) true)
    (gh-result (& gh-v2-fetch) false)
    7)
  (gh-is
    (gh-fetch-ls)
    "Protocol:upload-pack:TruncatedResponse"
    "an ls-refs result without its flush")
  (gh-ls-script
    (gh-result
      (&
        (str_cat.str-cat
          (gh-pkt
            (str_cat.str-cat (string.copy (& gh-want)) " refs/heads/../x\n"))
          "0000"))
      false)
    (gh-result (& gh-v2-fetch) false)
    7)
  (gh-is
    (gh-fetch-ls)
    "Protocol:upload-pack:MalformedRef"
    "an invalid ref name"))

(test
  git-http-ls-refs-cancellation-at-every-step
  (gh-ls-script
    (gh-result (& gh-ls-refs) false)
    (gh-result (& gh-v2-fetch) false)
    17)
  (gh-is (gh-fetch-ls) "v2 deepen ofs-delta closed" "uninterrupted ls-refs run")
  (let
    [total : i64 gh-steps]
    (for [at (iterator.range 1 total)]
      (gh-ls-script
        (gh-result (& gh-ls-refs) false)
        (gh-result (& gh-v2-fetch) false)
        17)
      (set! gh-interrupt-at at)
      (let
        [outcome : String (gh-fetch-ls)]
        (gh-require
          (proto.git-protocol-starts-with? (& outcome) "Cancelled:")
          (str_cat.str-cat
            "ls-refs interrupted at "
            (gh-decimal at)
            ": "
            outcome))
        (gh-require (= gh-closed-1 1) "connection 1 closed once")
        (gh-require (<= gh-closed-2 1) "connection 2 closed at most once")))))