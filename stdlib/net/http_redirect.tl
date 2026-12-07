;# Pure HTTP redirect policy for checked URL and HTTP/1.1 request plans.
;#
;# Pass the current request with per-field provenance, a checked final
;# response head, and the history from the previous exchange (empty for
;# the initial request). A fresh exchange includes a checked wire head
;# and the request and history to use for the next decision.
;#
;# All owned results allocate in the active arena. History is bounded and
;# opaque because it contains canonical paths and queries. Audit records
;# expose checked field names and canonical origins only.
;#
;# Usage: `(import stdlib.net.http_redirect)`.
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_head_codec as codec)
(import stdlib.net.http_types as http)
(import stdlib.net.url)
(import stdlib.str_cat)
(import stdlib.string)

;: Method policy for 301 and 302. Compatibility rewriting applies only to POST.
(defenum HttpRedirectMethodMode
  (HttpRedirectPreservePost)
  (HttpRedirectPostToGet))

;: Whether redirects may issue a follow-up with an unsafe method.
(defenum HttpRedirectUnsafeMode
  (HttpRedirectSafeMethodsOnly)
  (HttpRedirectAllowUnsafeMethods))

;: A named caller field may cross to the specified canonical origin.
;: Policy-controlled fields and generated fields are ineligible.
(defenum HttpRedirectDisclosure
  (HttpRedirectNoDisclosure)
  (HttpRedirectDiscloseField http.HttpHeaderName url.HttpOrigin))

;: Redirect-only configuration. Count, Location and head limits are checked before resolution.
(defstruct HttpRedirectPolicy
  (method-mode HttpRedirectMethodMode)
  (unsafe-mode HttpRedirectUnsafeMode)
  (max-redirects i64)
  (max-location-bytes i64)
  (head-limits http.HttpHeadLimits)
  (disclosure HttpRedirectDisclosure))

;: Preserve POST on 301/302 and automatically follow only safe follow-up
;: methods. Between zero and 64 redirects can be configured.
(define (default-redirect-policy) : HttpRedirectPolicy
  (HttpRedirectPolicy
    (HttpRedirectPreservePost)
    (HttpRedirectSafeMethodsOnly)
    20
    8192
    (http.default-head-limits)
    (HttpRedirectNoDisclosure)))

;: Whether the caller or the HTTP implementation supplied a field.
(defenum HttpRedirectHeaderSource
  (HttpRedirectCaller)
  (HttpRedirectGenerated))

;: Per-occurrence metadata in the same order as the checked headers.
;: Mark caller extensions that are origin/resource-scoped or body-specific.
(defstruct HttpRedirectProvenance
  (source HttpRedirectHeaderSource)
  (scoped bool)
  (body-specific bool))

;: A checked current request with field provenance paired in wire order.
(defstruct HttpRedirectRequest
  (url url.HttpUrl)
  (method http.HttpMethod)
  (body-plan http.HttpRequestBodyPlan)
  (headers http.HttpHeaders (:opaque))
  (provenance (__tl_dyn-array HttpRedirectProvenance) (:opaque)))

;: Result of associating provenance with a checked request.
(defenum HttpRedirectRequestResult
  (HttpRedirectRequestOk HttpRedirectRequest)
  (HttpRedirectProvenanceMismatch))

;: Pair a validated request's fields and codec body plan with provenance.
(define (redirect-request
  [current-url : url.HttpUrl]
  [method : http.HttpMethod]
  [body-plan : http.HttpRequestBodyPlan]
  [headers : http.HttpHeaders]
  [provenance : (& (Slice HttpRedirectProvenance))]) : HttpRedirectRequestResult
  (let
    [count : i64 (http.headers-len (& headers))]
    (when
      (!= count (length provenance))
      (return (HttpRedirectProvenanceMismatch)))
    (let
      [sources : (__tl_dyn-array HttpRedirectProvenance)
        (__tl_make-array HttpRedirectProvenance count)]
      (for [index (iterator.range 0 count)]
        (set! (array-ref sources index) (array-ref provenance index)))
      (HttpRedirectRequestOk
        (HttpRedirectRequest current-url method body-plan headers sources)))))

;: Borrow the ordered checked headers of a request.
(define (redirect-request-headers [request : (& request HttpRedirectRequest)]) : (&
    request
    http.HttpHeaders)
  (& request.headers))

;: Identities of completed requests, oldest first. The current request is
;: considered separately when testing a follow-up for loops.
(defstruct HttpRedirectHistory
  (identities (__tl_dyn-array String) (:opaque)))

;: Create the history for an initial exchange.
(define (redirect-history-empty) : HttpRedirectHistory
  (HttpRedirectHistory (__tl_make-array String 0)))

;: Return the number of accepted redirects in the chain.
(define (redirect-count [history : (& HttpRedirectHistory)]) : i64
  (length history.identities))

;: Body handling for a follow-up. Replay names the factory that must create
;: a fresh attempt after approval.
(defenum HttpRedirectBodyAction
  (HttpRedirectBodyNone)
  (HttpRedirectBodyDrop)
  (HttpRedirectBodyEmptyFixed)
  (HttpRedirectBodyReplay source.HttpBodyReplayToken))

;: Compare actions, including the issuing factory generation when replaying.
(define (same-body-action?
  [a : (& HttpRedirectBodyAction)]
  [b : (& HttpRedirectBodyAction)]) : bool
  (match a
    [(HttpRedirectBodyReplay token)
      (match b
        [(HttpRedirectBodyReplay other)
          (source.body-replay-token-eq? token other)]
        [_ false])]
    [(HttpRedirectBodyNone)
      (match b
        [(HttpRedirectBodyNone) true]
        [_ false])]
    [(HttpRedirectBodyDrop)
      (match b
        [(HttpRedirectBodyDrop) true]
        [_ false])]
    [(HttpRedirectBodyEmptyFixed)
      (match b
        [(HttpRedirectBodyEmptyFixed) true]
        [_ false])]))

;: Describe a request whose bytes are offered once by the caller.
(define (manual-body-capability [plan : (& input http.HttpRequestBodyPlan)]) : (source.HttpBodyCapability
    input)
  (source.body-one-shot
    (source.body-descriptor
      plan
      (source.HttpBodySourceLimits
        9223372036854775807
        1
        1
        (http.default-head-limits))
      (http.HttpHeaderPublic))))

;: Check policy evidence against the actual checked framing.
(define (capability-matches-plan?
  [body : (& (source.HttpBodyCapability input))]
  [plan : (& http.HttpRequestBodyPlan)]) : bool
  (match body
    [(HttpBodyNoBody)
      (match plan
        [(HttpRequestPlanNone) true]
        [_ false])]
    [(HttpBodyTrivialZero)
      (match plan
        [(HttpRequestPlanFixed 0) true]
        [_ false])]
    [(HttpBodyOneShot descriptor)
      (and
        (source.body-requires-producer? descriptor)
        (source.body-matches-plan? descriptor plan))]
    [(HttpBodyReplay replay)
      (let
        [descriptor (source.body-replay-descriptor replay)]
        (source.body-matches-plan? (& descriptor) plan))]))

;: Compare exact lengths and normalized trailer declarations.
(define (same-body-plan?
  [a : (& a http.HttpRequestBodyPlan)]
  [b : (& http.HttpRequestBodyPlan)]) : bool
  (let
    [capability (manual-body-capability a)]
    (capability-matches-plan? (& capability) b)))

;: Select the original body's checked framing or remove it completely.
(define (body-intent [plan : (& http.HttpRequestBodyPlan)]) : http.HttpRequestBodyIntent
  (match plan
    [(HttpRequestPlanNone) (http.HttpRequestBodyNone)]
    [(HttpRequestPlanFixed size) (http.HttpRequestBodyFixed size)]
    [(HttpRequestPlanChunked permission _)
      (http.HttpRequestBodyChunked permission)]))

;: Reason for removing, regenerating or retaining a checked field.
(defenum HttpRedirectHeaderDecision
  (HttpRedirectRemovedRebuilt)
  (HttpRedirectRemovedConnection)
  (HttpRedirectRemovedProxy)
  (HttpRedirectRemovedBody)
  (HttpRedirectRemovedGenerated)
  (HttpRedirectRemovedCrossOrigin)
  (HttpRedirectRetainedSameOrigin)
  (HttpRedirectRetainedByDisclosure)
  (HttpRedirectRecomputed))

;: One field decision containing its checked name and provenance.
(defstruct HttpRedirectAuditRecord
  (name http.HttpHeaderName)
  (source HttpRedirectHeaderSource)
  (decision HttpRedirectHeaderDecision))

;: Both canonical origin keys apply to every record. They contain only
;: ASCII scheme, host and effective port, without request data.
(defstruct HttpRedirectAudit
  (from-origin String)
  (to-origin String)
  (records (__tl_dyn-array HttpRedirectAuditRecord))
  (len i64))

;: Proof of the exact method, URL identity and replay decision accepted by
;: plan-redirect. Only the planner can issue it.
(defstruct HttpRedirectApproval
  (identity String (:opaque))
  (body-plan http.HttpRequestBodyPlan (:opaque))
  (action HttpRedirectBodyAction (:opaque)))

;: A fresh HTTP/1.1 exchange and the state for subsequent decisions.
(defstruct HttpRedirectExchange
  (request HttpRedirectRequest)
  (origin url.HttpOrigin)
  (target http.HttpRequestTarget)
  (head http.HttpSerializedRequestHead)
  (body-action HttpRedirectBodyAction)
  (history HttpRedirectHistory)
  (audit HttpRedirectAudit)
  (approval HttpRedirectApproval (:opaque)))

;: The request must still match the decision even when a caller subsequently
;: edits a public plan field.
(define (redirect-approval-matches? [plan : (& HttpRedirectExchange)]) : bool
  (and
    (same-body-action? (& plan.body-action) (& plan.approval.action))
    (same-body-plan? (& plan.request.body-plan) (& plan.approval.body-plan))
    (string.eq
      plan.approval.identity
      (redirect-identity (& plan.request.method) (& plan.request.url)))))

;: Responses and policy decisions that leave the current response as final.
(defenum HttpRedirectNonFollow
  (HttpRedirectStatus)
  (HttpRedirectMissingLocation)
  (HttpRedirectUnsafeMethod))

;: Terminal redirect failures. Errors carry no raw Location or header values.
(defenum HttpRedirectError
  (HttpRedirectInvalidLimits)
  (HttpRedirectInvalidRequest)
  (HttpRedirectLimitReached)
  (HttpRedirectMultipleLocations)
  (HttpRedirectInvalidLocation url.UrlError)
  (HttpRedirectDowngrade)
  (HttpRedirectLoop)
  (HttpRedirectReplayRequired)
  (HttpRedirectInvalidHead http.HttpHeadError))

;: The outcome of applying redirect policy once.
(defenum HttpRedirectResult
  (HttpDoNotRedirect HttpRedirectNonFollow)
  (HttpRedirectRejected HttpRedirectError)
  (HttpRedirectFreshExchange HttpRedirectExchange))

;: Match a method token byte-for-byte. HTTP methods are case-sensitive.
(define (redirect-method-is?
  [method : (& method http.HttpMethod)]
  [spelling : String]) : bool
  (let
    [text : (& method bytes) (http.method-bytes method)]
    [expected : (& spelling bytes) (byte_buf.str-as-bytes (& spelling))]
    (and
      (= (byte_buf.bytes-length text) (byte_buf.bytes-length expected))
      (all? [index (iterator.range 0 (byte_buf.bytes-length expected))]
        (= (byte_buf.bytes-ref text index) (byte_buf.bytes-ref expected index))))))

;: Whether the case-sensitive method is safe under HTTP semantics.
(define (redirect-safe-method? [method : (& http.HttpMethod)]) : bool
  (or
    (redirect-method-is? method "GET")
    (redirect-method-is? method "HEAD")
    (redirect-method-is? method "OPTIONS")
    (redirect-method-is? method "TRACE")))

;: Canonical request identity for loop detection. It may contain a private query.
(define (redirect-identity
  [method : (& http.HttpMethod)]
  [target : (& url.HttpUrl)]) : String
  (str_cat.str-cat
    (byte_buf.bytes-to-string (http.method-bytes method))
    " "
    (url.http-url-identity-key target)))

;: Format an HTTP Host field from the checked authority and effective port.
(define (redirect-host-value [target : (& url.HttpUrl)]) : String
  (let
    [host : String (url.url-host-to-string (& target.host))]
    (if (= target.port (url.http-default-port (& target.scheme)))
      host
      (str_cat.str-cat host ":" (string.int->string target.port)))))

;: Build a public generated field for subsequent head validation.
(define (redirect-generated-field [name : String] [value : String]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    (HttpHeaderPublic)))

;: An ASCII-folded trie node. Zero links mean absent; the root is at zero.
(defstruct HttpRedirectNameNode
  (byte u8)
  (child i64)
  (sibling i64)
  (nominated bool))

;: Trie storage reserved from the total byte length of actual field names.
(defstruct HttpRedirectNameIndex
  (nodes (__tl_dyn-array HttpRedirectNameNode))
  (len i64))

;: Walk an actual field name or a borrowed Connection option. Each sibling
;: chain is bounded by the byte alphabet, independent of the number of fields.
(define (redirect-name-node
  [index : (&mut HttpRedirectNameIndex)]
  [name : (& bytes)]
  [insert : bool]) : i64
  (let
    [node : i64 0]
    (for [offset (iterator.range 0 (byte_buf.bytes-length name))]
      (let
        [byte : u8 (http.ascii-lower (byte_buf.bytes-ref name offset))]
        [first : i64 (array-ref index.nodes node).child]
        [child : i64 first]
        (while (and (!= child 0) (!= (array-ref index.nodes child).byte byte))
          (set! child (array-ref index.nodes child).sibling))
        (when
          (= child 0)
          (unless insert (return 0))
          (set! child index.len)
          (set! index.len (+ index.len 1))
          (set!
            (array-ref index.nodes child)
            (HttpRedirectNameNode byte 0 first false))
          (set! (array-ref index.nodes node).child child))
        (set! node child)))
    node))

;: Index only actual fields, then mark the matching Connection nominations.
(define (redirect-connection-fields [headers : (& headers http.HttpHeaders)]) : (__tl_dyn-array
    bool)
  (let
    [count : i64 (http.headers-len headers)]
    [nominated : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [capacity : i64 1]
    [has-connection : bool false]
    (for [index (iterator.range 0 count)]
      (let
        [field : (& headers http.HttpHeaderField)
          (http.headers-ref headers index)]
        (set!
          capacity
          (+
            capacity
            (byte_buf.bytes-length (http.header-name-bytes (& field.name)))))
        (set!
          has-connection
          (or has-connection (codec.name-eq-string (& field.name) "connection")))))
    (unless has-connection (return nominated))
    (let
      [names : HttpRedirectNameIndex
        (HttpRedirectNameIndex
          (__tl_make-array HttpRedirectNameNode capacity)
          1)]
      [terminals : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      (for [index (iterator.range 0 count)]
        (let
          [field : (& headers http.HttpHeaderField)
            (http.headers-ref headers index)]
          (set!
            (array-ref terminals index)
            (redirect-name-node
              (&mut names)
              (http.header-name-bytes (& field.name))
              true))))
      (for [index (iterator.range 0 count)]
        (let
          [field : (& headers http.HttpHeaderField)
            (http.headers-ref headers index)]
          (when
            (codec.name-eq-string (& field.name) "connection")
            (let
              [value : (& headers bytes)
                (http.header-value-bytes (& field.value))]
              [cursor : i64 (codec.skip-ows value 0)]
              [size : i64 (byte_buf.bytes-length value)]
              (while (< cursor size)
                (let
                  [end : i64 (codec.skip-token value cursor)]
                  (when (= end cursor) (break))
                  (let
                    [node : i64
                      (redirect-name-node
                        (&mut names)
                        (byte_buf.bytes-slice-view value cursor (- end cursor))
                        false)]
                    (when
                      (!= node 0)
                      (set! (array-ref names.nodes node).nominated true)))
                  (set! cursor (codec.skip-ows value end))
                  (when
                    (< cursor size)
                    (set! cursor (codec.skip-ows value (+ cursor 1))))))))))
      (for [index (iterator.range 0 count)]
        (set!
          (array-ref nominated index)
          (array-ref names.nodes (array-ref terminals index)).nominated)))
    nominated))

;: Recognize standard request fields associated with the body or representation.
(define (redirect-content-field? [name : (& name http.HttpHeaderName)]) : bool
  (let
    [bytes : (& name bytes) (http.header-name-bytes name)]
    [prefix : String "content-"]
    (or
      (and
        (>= (byte_buf.bytes-length bytes) 8)
        (codec.byte-range-eq-ascii-string bytes 0 8 prefix))
      (codec.name-eq-string name "mime-version")
      (codec.name-eq-string name "expect")
      (codec.name-eq-string name "digest")
      (codec.name-eq-string name "repr-digest")
      (codec.name-eq-string name "want-digest")
      (codec.name-eq-string name "want-content-digest")
      (codec.name-eq-string name "want-repr-digest"))))

;: Recognize standard origin- and resource-scoped request fields.
(define (redirect-scoped-field? [name : (& http.HttpHeaderName)]) : bool
  (or
    (http.header-name-known-sensitive? name)
    (codec.name-eq-string name "origin")
    (codec.name-eq-string name "referer")
    (codec.name-eq-string name "access-control-request-headers")
    (codec.name-eq-string name "access-control-request-method")
    (codec.name-eq-string name "if-match")
    (codec.name-eq-string name "if-none-match")
    (codec.name-eq-string name "if-modified-since")
    (codec.name-eq-string name "if-unmodified-since")
    (codec.name-eq-string name "if-range")
    (codec.name-eq-string name "range")
    (codec.name-eq-string name "etag")
    (codec.name-eq-string name "last-modified")))

;: Internal field classification used when building the follow-up head.
(defenum HttpRedirectFilter
  (HttpRedirectKeep)
  (HttpRedirectKeepAudited HttpRedirectHeaderDecision)
  (HttpRedirectRemove HttpRedirectHeaderDecision))

;: Apply mandatory removals before any exact-origin disclosure grant.
(define (redirect-field-decision
  [field : (& field http.HttpHeaderField)]
  [provenance : HttpRedirectProvenance]
  [connection-nominated : bool]
  [drop-body : bool]
  [same-origin : bool]
  [disclosure : (& HttpRedirectDisclosure)]
  [destination : (& url.HttpOrigin)]) : HttpRedirectFilter
  (let
    [name : (& field http.HttpHeaderName) (& field.name)]
    (cond
      [(or
          (codec.name-eq-string name "host")
          (codec.request-field-replaced? name))
        (HttpRedirectRemove (HttpRedirectRemovedRebuilt))]
      [(or
          (codec.name-eq-string name "proxy-authorization")
          (codec.name-eq-string name "proxy-authenticate")
          (codec.name-eq-string name "proxy-connection")
          (codec.name-eq-string name "proxy-status"))
        (HttpRedirectRemove (HttpRedirectRemovedProxy))]
      [(or
          (codec.name-eq-string name "connection")
          (codec.name-eq-string name "keep-alive")
          (codec.name-eq-string name "te")
          (codec.name-eq-string name "upgrade")
          connection-nominated)
        (HttpRedirectRemove (HttpRedirectRemovedConnection))]
      [(and
          drop-body
          (or provenance.body-specific (redirect-content-field? name)))
        (HttpRedirectRemove (HttpRedirectRemovedBody))]
      [(match provenance.source
          [(HttpRedirectGenerated) true]
          [_ false])
        (HttpRedirectRemove (HttpRedirectRemovedGenerated))]
      [(or
          provenance.scoped
          (redirect-scoped-field? name)
          (match (http.header-field-sensitivity field)
            [(HttpHeaderSensitive) true]
            [_ false]))
        (cond
          [same-origin
            (HttpRedirectKeepAudited (HttpRedirectRetainedSameOrigin))]
          [(match disclosure
              [(HttpRedirectDiscloseField permitted origin)
                (and
                  (http.header-name-eq
                    name
                    (http.header-name-bytes (& permitted)))
                  (url.http-origin-eq? destination (& origin)))]
              [_ false])
            (HttpRedirectKeepAudited (HttpRedirectRetainedByDisclosure))]
          [else (HttpRedirectRemove (HttpRedirectRemovedCrossOrigin))])]
      [else (HttpRedirectKeep)])))

;: Insert a regenerated field and record its checked name in the audit.
(define (redirect-add-generated!
  [headers : (&mut http.HttpHeaders)]
  [provenance : (&mut (__tl_dyn-array HttpRedirectProvenance))]
  [audit : (&mut HttpRedirectAudit)]
  [field : http.HttpHeaderField]) : unit
  (set!
    (array-ref audit.records audit.len)
    (HttpRedirectAuditRecord
      (http.clone-http-header-name (& field.name))
      (HttpRedirectGenerated)
      (HttpRedirectRecomputed)))
  (+= audit.len 1)
  (set!
    (array-ref provenance (http.headers-len headers))
    (HttpRedirectProvenance (HttpRedirectGenerated) false false))
  (http.headers-push! headers field))

;: Destination, method and body action checked together by the planner.
(defstruct HttpRedirectCheckedDestination
  (destination url.HttpUrl (:opaque))
  (method http.HttpMethod (:opaque))
  (action HttpRedirectBodyAction (:opaque)))

;: Checked wire head and the metadata needed to finish the redirect decision.
(defenum HttpRedirectRebuild
  (HttpRedirectRebuilt
    http.HttpHeaders
    (__tl_dyn-array HttpRedirectProvenance)
    http.HttpRequestTarget
    http.HttpSerializedRequestHead
    url.HttpOrigin
    HttpRedirectAudit)
  (HttpRedirectRebuildRejected HttpRedirectError))

;: Rebuild ordered fields and authoritative framing for a planner-checked target.
(define (redirect-build-exchange
  [request : (& request HttpRedirectRequest)]
  [checked : (& checked HttpRedirectCheckedDestination)]
  [policy : (& HttpRedirectPolicy)]) : HttpRedirectRebuild
  (let
    [from-origin : url.HttpOrigin (url.http-url-origin (& request.url))]
    [to-origin : url.HttpOrigin (url.http-url-origin (& checked.destination))]
    [from-key : String (url.http-origin-key (& from-origin))]
    [to-key : String (url.http-origin-key (& to-origin))]
    [same-origin : bool (string.eq from-key to-key)]
    [count : i64 (http.headers-len (& request.headers))]
    [headers : http.HttpHeaders (http.headers-empty)]
    [provenance : (__tl_dyn-array HttpRedirectProvenance)
      (__tl_make-array HttpRedirectProvenance (+ count 3))]
    [audit : HttpRedirectAudit
      (HttpRedirectAudit
        from-key
        to-key
        (__tl_make-array HttpRedirectAuditRecord (+ count 6))
        0)]
    [connection-fields : (__tl_dyn-array bool)
      (redirect-connection-fields (& request.headers))]
    [drop-body : bool
      (match checked.action
        [(HttpRedirectBodyDrop) true]
        [_ false])]
    [target-text : String (url.http-url-request-target (& checked.destination))]
    [target : http.HttpRequestTarget
      (http.HttpRequestTarget (byte_buf.from-string target-text))]
    (for [index (iterator.range 0 count)]
      (let
        [field : (& request http.HttpHeaderField)
          (http.headers-ref (& request.headers) index)]
        [source : HttpRedirectProvenance (array-ref request.provenance index)]
        [keep : bool true]
        (match (redirect-field-decision
          field
          source
          (array-ref connection-fields index)
          drop-body
          same-origin
          (& policy.disclosure)
          (& to-origin))
          [(HttpRedirectKeep) unit]
          [(or (HttpRedirectKeepAudited reason) (HttpRedirectRemove reason))
            (set!
              (array-ref audit.records audit.len)
              (HttpRedirectAuditRecord
                (http.clone-http-header-name (& field.name))
                source.source
                reason))
            (set! audit.len (+ audit.len 1))
            (set!
              keep
              (match reason
                [(or (HttpRedirectRetainedSameOrigin)
                     (HttpRedirectRetainedByDisclosure))
                  true]
                [_ false]))])
        (when
          keep
          (set! (array-ref provenance (http.headers-len (& headers))) source)
          (http.headers-push!
            (&mut headers)
            (http.clone-http-header-field field)))))
    ;; The codec emits canonical framing even when no field supplied it.
    (let
      [framing : String
        (match request.body-plan
          [(HttpRequestPlanFixed _) "Content-Length"]
          [(HttpRequestPlanChunked _ _) "Transfer-Encoding"]
          [_ ""])]
      (when
        (and
          (not (string.eq framing ""))
          (<
            (http.headers-find
              (& request.headers)
              (byte_buf.str-as-bytes (& framing)))
            0))
        (set!
          (array-ref audit.records audit.len)
          (HttpRedirectAuditRecord
            (http.HttpHeaderName (byte_buf.from-string framing))
            (HttpRedirectGenerated)
            (HttpRedirectRemovedRebuilt)))
        (set! audit.len (+ audit.len 1))))
    (redirect-add-generated!
      (&mut headers)
      (&mut provenance)
      (&mut audit)
      (redirect-generated-field
        "Host"
        (redirect-host-value (& checked.destination))))
    (unless
      drop-body
      (match (& request.body-plan)
        [(HttpRequestPlanFixed size)
          (redirect-add-generated!
            (&mut headers)
            (&mut provenance)
            (&mut audit)
            (redirect-generated-field
              "Content-Length"
              (string.int->string size)))]
        [(HttpRequestPlanChunked _ _)
          (redirect-add-generated!
            (&mut headers)
            (&mut provenance)
            (&mut audit)
            (redirect-generated-field "Transfer-Encoding" "chunked"))]
        [_ unit]))
    (unless
      drop-body
      (match (& request.body-plan)
        [(HttpRequestPlanChunked _ names)
          (when
            (> names.len 0)
            (let
              [value (byte_buf.with-capacity 0)]
              [limit policy.head-limits.max-value-bytes]
              (for [index (iterator.range 0 names.len)]
                (let
                  [name (http.header-name-set-ref names index)]
                  [separator : i64
                    (if (> index 0)
                      2
                      0)]
                  (when
                    (<
                      (codec.bounded-length-add
                        (codec.bounded-length-add
                          (byte_buf.len (& value))
                          separator
                          limit)
                        (byte_buf.bytes-length name)
                        limit)
                      0)
                    (return
                      (HttpRedirectRebuildRejected
                        (HttpRedirectInvalidHead
                          (http.local-error (http.HttpValueTooLong) 0)))))
                  (when
                    (> separator 0)
                    (set! value (byte_buf.append-string value ", ")))
                  (set! value (byte_buf.append-bytes value name))))
              (redirect-add-generated!
                (&mut headers)
                (&mut provenance)
                (&mut audit)
                (http.HttpHeaderField
                  (http.HttpHeaderName (byte_buf.from-string "Trailer"))
                  (http.HttpHeaderValue value)
                  (http.HttpHeaderPublic)))))]
        [_ unit]))
    (match (codec.serialize-request-head
      (http.HttpMethod
        (byte_buf.from-bytes (http.method-bytes (& checked.method))))
      (http.HttpRequestTarget
        (byte_buf.from-bytes (http.request-target-bytes (& target))))
      (http.clone-http-headers (& headers))
      (if drop-body
        (http.HttpRequestBodyNone)
        (body-intent (& request.body-plan)))
      (http.HttpHeadLimits
        policy.head-limits.max-total-bytes
        policy.head-limits.max-line-bytes
        policy.head-limits.max-fields
        policy.head-limits.max-name-bytes
        policy.head-limits.max-value-bytes))
      [(HttpRequestSerializeErr error)
        (HttpRedirectRebuildRejected (HttpRedirectInvalidHead error))]
      [(HttpRequestSerializeOk head)
        (unless
          (or
            drop-body
            (same-body-plan? (& head.body-plan) (& request.body-plan)))
          (return (HttpRedirectRebuildRejected (HttpRedirectInvalidRequest))))
        (HttpRedirectRebuilt headers provenance target head to-origin audit)])))

;: Check the redirect count, Location and head limits before any planning.
(define (redirect-policy-valid? [policy : (& HttpRedirectPolicy)]) : bool
  (let
    [limits : url.UrlLimits (url.default-url-limits)]
    (and
      (>= policy.max-redirects 0)
      (<= policy.max-redirects 64)
      (> policy.max-location-bytes 0)
      (<= policy.max-location-bytes limits.max-input)
      (http.head-limits-valid? (& policy.head-limits)))))

;: Evaluate one final response. A method-preserving redirect with a
;: nonempty or unknown-length body requires a structural replay factory.
(define (plan-redirect-with-body
  [request : (& request HttpRedirectRequest)]
  [body : (& (source.HttpBodyCapability input))]
  [response : (& response http.HttpResponseHead)]
  [policy : (& HttpRedirectPolicy)]
  [history : (& HttpRedirectHistory)]) : HttpRedirectResult
  (let
    [status : i64 response.status.code]
    [legacy-status : bool (or (= status 301) (= status 302))]
    [limits : url.UrlLimits (url.default-url-limits)]
    (unless
      (or legacy-status (= status 303) (= status 307) (= status 308))
      (return (HttpDoNotRedirect (HttpRedirectStatus))))
    (unless
      (redirect-policy-valid? policy)
      (return (HttpRedirectRejected (HttpRedirectInvalidLimits))))
    (when
      (>= (redirect-count history) policy.max-redirects)
      (return (HttpRedirectRejected (HttpRedirectLimitReached))))
    (when
      (or
        (< request.headers.len 0)
        (> request.headers.len (length request.headers.slots))
        (> request.headers.len (- 9223372036854775807 6))
        (< (length request.provenance) request.headers.len))
      (return (HttpRedirectRejected (HttpRedirectInvalidRequest))))
    (let
      [location-name : String "location"]
      [location : (& location-name bytes)
        (byte_buf.str-as-bytes (& location-name))]
      [location-count : i64 (http.headers-count (& response.headers) location)]
      [rewrite : bool
        (or
          (and
            (= status 303)
            (not (redirect-method-is? (& request.method) "HEAD")))
          (and
            legacy-status
            (match policy.method-mode
              [(HttpRedirectPostToGet) true]
              [_ false])
            (redirect-method-is? (& request.method) "POST")))]
      [drop-body : bool (or (= status 303) rewrite)]
      [method : http.HttpMethod
        (http.HttpMethod
          (if rewrite
            (byte_buf.from-string "GET")
            (byte_buf.from-bytes (http.method-bytes (& request.method)))))]
      (cond
        [(= location-count 0)
          (return (HttpDoNotRedirect (HttpRedirectMissingLocation)))]
        [(> location-count 1)
          (return (HttpRedirectRejected (HttpRedirectMultipleLocations)))]
        [else unit])
      (when
        (and
          (match policy.unsafe-mode
            [(HttpRedirectSafeMethodsOnly) true]
            [_ false])
          (not (redirect-safe-method? (& method))))
        (return (HttpDoNotRedirect (HttpRedirectUnsafeMethod))))
      (let
        [index : i64 (http.headers-find (& response.headers) location)]
        [field : (& response http.HttpHeaderField)
          (http.headers-ref (& response.headers) index)]
        [value : (& response bytes) (http.header-value-bytes (& field.value))]
        (when
          (> (byte_buf.bytes-length value) policy.max-location-bytes)
          (return
            (HttpRedirectRejected
              (HttpRedirectInvalidLocation
                (url.url-error (UrlTooLong) policy.max-location-bytes)))))
        (let
          [reference : String (byte_buf.bytes-to-string value)]
          (set! limits.max-input policy.max-location-bytes)
          (match (url.http-url-resolve (& request.url) (& reference) limits)
            [(HttpUrlErr error)
              (HttpRedirectRejected (HttpRedirectInvalidLocation error))]
            [(HttpUrlOk destination)
              (when
                (and
                  (match request.url.scheme
                    [(HttpSchemeHttps) true]
                    [_ false])
                  (match destination.scheme
                    [(HttpSchemeHttp) true]
                    [_ false]))
                (return (HttpRedirectRejected (HttpRedirectDowngrade))))
              (when
                (> (string.string-length destination.path) limits.max-path)
                (return
                  (HttpRedirectRejected
                    (HttpRedirectInvalidLocation
                      (url.url-error (UrlTooLong) limits.max-path)))))
              ;; RFC 9110 Location inherits the original fragment when absent.
              (unless
                (url.url-part-present? (& destination.fragment))
                (set!
                  destination.fragment
                  (url.url-part-copy (& request.url.fragment))))
              (let
                [current-key : String
                  (redirect-identity (& request.method) (& request.url))]
                [next-key : String
                  (redirect-identity (& method) (& destination))]
                (when
                  (or
                    (string.eq current-key next-key)
                    (any? [index (iterator.range 0 (redirect-count history))]
                      (string.eq (array-ref history.identities index) next-key)))
                  (return (HttpRedirectRejected (HttpRedirectLoop))))
                (unless
                  (capability-matches-plan? body (& request.body-plan))
                  (return (HttpRedirectRejected (HttpRedirectInvalidRequest))))
                (let
                  [action : HttpRedirectBodyAction
                    (if drop-body
                      (HttpRedirectBodyDrop)
                      (match body
                        [(HttpBodyNoBody) (HttpRedirectBodyNone)]
                        [(HttpBodyTrivialZero) (HttpRedirectBodyEmptyFixed)]
                        [(HttpBodyReplay replay)
                          (HttpRedirectBodyReplay
                            (source.body-replay-token replay))]
                        [(HttpBodyOneShot _)
                          (return
                            (HttpRedirectRejected (HttpRedirectReplayRequired)))]))]
                  [count : i64 (redirect-count history)]
                  [identities : (__tl_dyn-array String)
                    (__tl_make-array String (+ count 1))]
                  (for [index (iterator.range 0 count)]
                    (set!
                      (array-ref identities index)
                      (string.copy (array-ref history.identities index))))
                  (set! (array-ref identities count) current-key)
                  (let
                    [checked
                      (HttpRedirectCheckedDestination destination method action)]
                    (match (redirect-build-exchange request (& checked) policy)
                      [(HttpRedirectRebuildRejected error)
                        (HttpRedirectRejected error)]
                      [(HttpRedirectRebuilt
                          headers
                          provenance
                          target
                          head
                          origin
                          audit)
                        (let
                          [authority
                            (HttpRedirectApproval
                              next-key
                              (http.clone-http-request-body-plan
                                (& head.body-plan))
                              action)]
                          (HttpRedirectFreshExchange
                            (HttpRedirectExchange
                              (HttpRedirectRequest
                                checked.destination
                                checked.method
                                (http.clone-http-request-body-plan
                                  (& head.body-plan))
                                headers
                                provenance)
                              origin
                              target
                              head
                              action
                              (HttpRedirectHistory identities)
                              audit
                              authority)))]))))]))))))

;: Plan a redirect for a request with no reusable body owner.
(define (plan-redirect
  [request : (& request HttpRedirectRequest)]
  [response : (& response http.HttpResponseHead)]
  [policy : (& HttpRedirectPolicy)]
  [history : (& HttpRedirectHistory)]) : HttpRedirectResult
  (let
    [body (manual-body-capability (& request.body-plan))]
    (plan-redirect-with-body request (& body) response policy history)))