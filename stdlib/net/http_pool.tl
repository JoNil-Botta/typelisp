;# Target-neutral bounded HTTP/1.1 connection pool and phase-deadline exchange
;# driver over plain TCP and, with `pool-new-with-tls`, verified TLS.
;#
;# Connections are partitioned by `connector.HttpTransportIdentity` (canonical
;# origin + policy key including the TLS trust source, validation time and
;# reference identity + wire transport) and connector address-family
;# policy, so a stream never crosses origins or TLS configurations. Exchanges
;# started for a URL or redirect plan record its method and URL identity, so
;# a response can be matched to the request that produced it. Their `Host`
;# field must equal the URL authority (`redirect.redirect-host-value`), for
;# `http` as well as `https`: a missing or different `Host` fails as
;# `HttpExchangeInvalidAuthority` before any connection is leased. Idle `HttpExchangeConnection` owners are stored in an owned slot
;# table with deterministic `:cleanup` and arena-stable keys allocated in the
;# pool's creating arena.
;#
;# Only `exchange.HttpExchangeReusable` connections (or untouched preflight
;# `HttpExchangeRejected` connections) re-enter the pool, subject to lifetime,
;# request-count, idle-age, per-origin, and global caps. Stale-connection retry
;# runs at most once onto a fresh connection and only when the leased connection
;# was reused, failed with a stale transport error before any request or
;# response wire byte was observed, and the request body is explicitly
;# replayable (`HttpBodyNoBody`, `HttpBodyTrivialZero`, immutable byte body, or
;# `#7342` `HttpBodyReplay` via `body-factory-create`).
;#
;# Responses with status `407` or a `Proxy-Authenticate` header fail closed as
;# `ProxyUnsupported` without pooling. A TLS stream that ends without
;# close_notify or with an alert leaves its body incomplete and is closed;
;# idle TLS connections send close_notify when evicted or when the pool closes.
;# `https` origins in a pool without TLS fail closed as `UnsupportedTransport`,
;# and tampered `#7183` redirect plans or malformed `#7339` origin-auth
;# targets fail closed as `UnapprovedTarget`.
(import stdlib.arena)
(import stdlib.atomic)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.net)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_origin_auth as oauth)
(import stdlib.net.http_redirect as redirect)
(import stdlib.net.http_trailer as trailer)
(import stdlib.net.http_trailer_policy as trailer_policy)
(import stdlib.net.http_types as http)
(import stdlib.net.resolver)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)
(import stdlib.net.url)
(import stdlib.string)

;: Process-wide monotonic pool identity counter ensuring strict two-client isolation.
(define pool-id-counter : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

;: Allocate a unique positive pool identifier.
(define (next-pool-id) : i64
  (+ (atomic.atomic-i64-fetch-add! (& pool-id-counter) 0 1) 1))

;: Copy a resolver address-family policy value.
(define (copy-family-policy [family : (& policy.FamilyPolicy)]) : policy.FamilyPolicy
  (match family
    [(OnlyV4) (policy.OnlyV4)]
    [(OnlyV6) (policy.OnlyV6)]
    [(V4ThenV6) (policy.V4ThenV6)]
    [(V6ThenV4) (policy.V6ThenV4)]))

;: Compare two resolver address-family policies for equality.
(define (family-policy-eq?
  [left : (& policy.FamilyPolicy)]
  [right : (& policy.FamilyPolicy)]) : bool
  (match left
    [(OnlyV4)
      (match right
        [(OnlyV4) true]
        [_ false])]
    [(OnlyV6)
      (match right
        [(OnlyV6) true]
        [_ false])]
    [(V4ThenV6)
      (match right
        [(V4ThenV6) true]
        [_ false])]
    [(V6ThenV4)
      (match right
        [(V6ThenV4) true]
        [_ false])]))

;: Copy a transport policy value.
(define (copy-transport-policy
  [transport-policy : (& connector.HttpTransportPolicy)]) : connector.HttpTransportPolicy
  (match transport-policy
    [(HttpPlainTcp) (connector.HttpPlainTcp)]))

;: Copy an overall deadline value.
(define (copy-overall-deadline [overall : (& connector.HttpOverallDeadline)]) : connector.HttpOverallDeadline
  (match overall
    [(HttpNoOverallDeadline) (connector.HttpNoOverallDeadline)]
    [(HttpOverallDurationMs ms) (connector.HttpOverallDurationMs ms)]
    [(HttpOverallAbsoluteMs ms) (connector.HttpOverallAbsoluteMs ms)]))

;: Copy a phase-deadlines configuration.
(define (copy-phase-deadlines [deadlines : (& connector.HttpPhaseDeadlines)]) : connector.HttpPhaseDeadlines
  (connector.HttpPhaseDeadlines
    deadlines.dns-ms
    deadlines.connect-ms
    deadlines.request-write-ms
    deadlines.response-header-ms
    deadlines.response-body-idle-ms
    deadlines.response-body-overall-ms
    (copy-overall-deadline (& deadlines.overall))))

;: Copy a connector configuration, optionally pinning its overall deadline.
(define (connector-config-with-overall
  [config : (& connector.HttpConnectorConfig)]
  [overall : net.NetDeadline]) : connector.HttpConnectorConfig
  (let
    [anchored : connector.HttpOverallDeadline
      (match overall
        [(NoDeadline) (connector.HttpNoOverallDeadline)]
        [(Deadline ms) (connector.HttpOverallAbsoluteMs ms)])]
    (connector.HttpConnectorConfig
      (copy-transport-policy (& config.policy))
      (copy-family-policy (& config.family))
      (connector.HttpPhaseDeadlines
        config.deadlines.dns-ms
        config.deadlines.connect-ms
        config.deadlines.request-write-ms
        config.deadlines.response-header-ms
        config.deadlines.response-body-idle-ms
        config.deadlines.response-body-overall-ms
        anchored)
      config.address-cap
      config.dns-work
      config.connect-work
      config.io-work)))

;: Copy a connector configuration verbatim.
(define (copy-connector-config [config : (& connector.HttpConnectorConfig)]) : connector.HttpConnectorConfig
  (connector.HttpConnectorConfig
    (copy-transport-policy (& config.policy))
    (copy-family-policy (& config.family))
    (copy-phase-deadlines (& config.deadlines))
    config.address-cap
    config.dns-work
    config.connect-work
    config.io-work))

;: Copy an HTTP head limits configuration.
(define (copy-head-limits [limits : (& http.HttpHeadLimits)]) : http.HttpHeadLimits
  (http.HttpHeadLimits
    limits.max-total-bytes
    limits.max-line-bytes
    limits.max-fields
    limits.max-name-bytes
    limits.max-value-bytes))

;: Copy an HTTP body total limit value.
(define (copy-body-total-limit [limit : (& body.HttpBodyTotalLimit)]) : body.HttpBodyTotalLimit
  (match limit
    [(HttpBodyTotalUnlimited) (body.HttpBodyTotalUnlimited)]
    [(HttpBodyTotalAtMost n) (body.HttpBodyTotalAtMost n)]))

;: Copy an HTTP exchange limits configuration.
(define (copy-exchange-limits [limits : (& exchange.HttpExchangeLimits)]) : exchange.HttpExchangeLimits
  (exchange.HttpExchangeLimits
    limits.io-bytes
    limits.max-informational
    (copy-head-limits (& limits.head))
    (body.HttpBodyDecodeLimits
      limits.body.max-step-bytes
      (copy-body-total-limit (& limits.body.total))
      limits.body.max-scratch-bytes)
    (body.HttpBodyChunkLimits
      limits.chunk.max-size-digits
      limits.chunk.max-size-line-bytes
      limits.chunk.max-chunk-extension-bytes
      limits.chunk.max-total-extension-bytes
      limits.chunk.max-data-chunks)
    (trailer.HttpResponseTrailerLimits
      limits.trailer.max-total-bytes
      limits.trailer.max-line-bytes
      limits.trailer.max-fields
      limits.trailer.max-name-bytes
      limits.trailer.max-value-bytes
      limits.trailer.max-retained-bytes)))

;: Copy a validated HTTP method into the active arena.
(define (copy-method [method : (& http.HttpMethod)]) : http.HttpMethod
  (http.HttpMethod (byte_buf.from-bytes (byte_buf.as-bytes (& method.bytes)))))

;: Copy a request-target into the active arena.
(define (copy-target [target : (& http.HttpRequestTarget)]) : http.HttpRequestTarget
  (http.HttpRequestTarget
    (byte_buf.from-bytes (byte_buf.as-bytes (& target.bytes)))))

;: Copy a request body intent value.
(define (copy-body-intent [intent : (& http.HttpRequestBodyIntent)]) : http.HttpRequestBodyIntent
  (match intent
    [(HttpRequestBodyNone) (http.HttpRequestBodyNone)]
    [(HttpRequestBodyFixed n) (http.HttpRequestBodyFixed n)]
    [(HttpRequestBodyChunked auth)
      (http.HttpRequestBodyChunked
        (http.clone-http-chunked-authorization (& auth)))]))

;: Copy request body encoder limits.
(define (copy-upload-limits [limits : (& encode.HttpRequestBodyLimits)]) : encode.HttpRequestBodyLimits
  (encode.HttpRequestBodyLimits
    limits.max-input-bytes
    limits.max-frame-bytes
    limits.max-chunks
    limits.max-overhead-bytes
    limits.max-trailer-line-bytes
    limits.max-trailer-fields
    limits.max-trailer-field-bytes
    limits.max-trailer-total-bytes))

;: Bounded configuration for an HTTP/1.1 connection pool and exchange driver.
(defstruct HttpPoolConfig
  (max-total-connections i64)
  (max-connections-per-origin i64)
  (max-idle-total i64)
  (max-idle-per-origin i64)
  (max-idle-age-ms i64)
  (max-lifetime-ms i64)
  (max-requests-per-connection i64)
  (connector connector.HttpConnectorConfig)
  (exchange exchange.HttpExchangeLimits))

;: Conservative bounded defaults for HTTP/1.1 connection pooling.
(define (default-pool-config) : HttpPoolConfig
  (HttpPoolConfig
    32
    6
    16
    4
    60000
    300000
    100
    (connector.default-connector-config)
    (exchange.default-exchange-limits)))

;: Validate all pool capacity, lifetime, connector, and exchange bounds up front.
(define (pool-config-valid? [config : (& HttpPoolConfig)]) : bool
  (and
    (> config.max-total-connections 0)
    (> config.max-connections-per-origin 0)
    (<= config.max-connections-per-origin config.max-total-connections)
    (>= config.max-idle-total 0)
    (<= config.max-idle-total config.max-total-connections)
    (>= config.max-idle-per-origin 0)
    (<= config.max-idle-per-origin config.max-connections-per-origin)
    (<= config.max-idle-per-origin config.max-idle-total)
    (>= config.max-idle-age-ms 0)
    (or (= config.max-idle-total 0) (> config.max-idle-age-ms 0))
    (> config.max-lifetime-ms 0)
    (> config.max-requests-per-connection 0)
    (connector.connector-config-valid? (& config.connector))
    (exchange.exchange-limits-valid? (& config.exchange))))

;: Deterministic operational counters tracked by an `HttpPool`.
(defstruct HttpPoolStats
  (active i64)
  (idle i64)
  (connects i64)
  (reuses i64)
  (stale-retries i64)
  (evictions i64)
  (closes i64))

;: Return a detached copy of pool statistics.
(define (copy-pool-stats [stats : (& HttpPoolStats)]) : HttpPoolStats
  (HttpPoolStats
    stats.active
    stats.idle
    stats.connects
    stats.reuses
    stats.stale-retries
    stats.evictions
    stats.closes))

;: Active and idle connection counts for one origin partition.
(defstruct HttpPoolOriginCounts
  (active i64)
  (idle i64))

;: Secret-free typed failure surface for pooled checkout and exchange operations.
;: Every variant carries only canonical origin (`scheme://host:port`) and
;: bounded error categories; paths, queries, headers, and credentials never appear.
(defenum HttpPoolError
  (PoolTransportError connector.HttpTransportError)
  (PoolExhausted String)
  (ProxyUnsupported String)
  (PoolExchangeRejected exchange.HttpExchangeRejection String)
  (PoolProtocolError connector.HttpTransportError exchange.HttpExchangeError)
  (PoolBodyFactoryError source.HttpBodyFactoryError String)
  (PoolBodyLimitExceeded String i64))

;: Return the canonical origin key recorded on a pool error (or `""` for config errors).
(define (pool-error-origin [err : (& HttpPoolError)]) : String
  (match err
    [(PoolTransportError transport) (string.copy transport.origin)]
    [(PoolExhausted origin) (string.copy origin)]
    [(ProxyUnsupported origin) (string.copy origin)]
    [(PoolExchangeRejected _ origin) (string.copy origin)]
    [(PoolProtocolError transport _) (string.copy transport.origin)]
    [(PoolBodyFactoryError _ origin) (string.copy origin)]
    [(PoolBodyLimitExceeded origin _) (string.copy origin)]))

;: Owned slot holding either an empty sentinel or one idle `HttpExchangeConnection`.
(defenum PoolSlot
  (:cleanup drop-pool-slot)
  (PoolSlotEmpty)
  (PoolSlotIdle exchange.HttpExchangeConnection (:owned)))

;: Close an evicted idle slot; a TLS connection sends close_notify first.
(define (close-pool-slot [slot : PoolSlot]) : unit
  (match slot
    [(PoolSlotIdle connection) (exchange.exchange-close-notify connection)]
    [(PoolSlotEmpty) unit]))

;: Value-only metadata stored alongside each `PoolSlot`.
(defstruct PoolSlotMeta
  (origin-index i64)
  (origin-gen i64)
  (created-ms i64)
  (idle-since-ms i64)
  (requests-served i64)
  (seq i64)
  (peer net.SocketAddr))

;: Copy a `PoolSlotMeta` value.
(define (copy-slot-meta [meta : (& PoolSlotMeta)]) : PoolSlotMeta
  (PoolSlotMeta
    meta.origin-index
    meta.origin-gen
    meta.created-ms
    meta.idle-since-ms
    meta.requests-served
    meta.seq
    (connector.copy-socket-addr (& meta.peer))))

;: Owned idle-slot table cleaned up deterministically when the pool is closed.
(defstruct PoolSlotTable
  (slots (__tl_dyn-array PoolSlot))
  (live (__tl_dyn-array bool))
  (meta (__tl_dyn-array PoolSlotMeta)))

;: Create an empty idle-slot table in the active arena.
(define (empty-slot-table) : PoolSlotTable
  (PoolSlotTable
    (__tl_make-array)
    (__tl_make-array bool 0)
    (__tl_make-array PoolSlotMeta 0)))

;: Deterministically close every live idle `HttpExchangeConnection` in `table`.
(define (cleanup-slot-table [table : PoolSlotTable]) : unit
  (let
    [n : i64 (array-length table.live)]
    (for [i (iterator.range 0 n)]
      (let
        [taken : (Tuple bool PoolSlot)
          (__tl_array-take! table.slots table.live i)]
        (when (tuple-ref taken 0) (close-pool-slot (tuple-ref taken 1)))))))

;: Per-partition bookkeeping entry keyed by `HttpTransportIdentity` and address-family policy.
(defstruct PoolOriginEntry
  (in-use? bool)
  (generation i64)
  (identity connector.HttpTransportIdentity)
  (family policy.FamilyPolicy)
  (active i64)
  (idle i64))

;: Move-only bounded HTTP/1.1 connection pool with deterministic `:cleanup`.
;: All internal keys and arrays allocate in the pool's creating arena.
(defstruct HttpPool
  (:cleanup close-pool)
  (id i64 (:opaque))
  (home arena.Arena (:opaque))
  (config HttpPoolConfig (:opaque))
  (tls connector.HttpTlsSession (:opaque))
  (origins (__tl_dyn-array PoolOriginEntry) (:opaque))
  (table PoolSlotTable (:opaque) (:cleanup cleanup-slot-table))
  (next-seq i64 (:opaque))
  (next-origin-gen i64 (:opaque))
  (stats HttpPoolStats (:opaque)))

;: Result of constructing a validated `HttpPool`.
(defenum HttpPoolNewResult
  (:must-use)
  (:cleanup drop-pool-new-result)
  (HttpPoolOk HttpPool (:owned))
  (HttpPoolErr connector.HttpTransportError))

;: Validate `config` and construct an empty `HttpPool` anchored to the
;: active arena. `https` origins fail closed with `UnsupportedTransport`.
(define (pool-new [config : HttpPoolConfig]) : HttpPoolNewResult
  (pool-new-with-tls config (connector.HttpTlsOff)))

;: Validate `config` and `mode` and construct an empty `HttpPool`. Under
;: `HttpTlsVerified`, `https` origins use verified TLS with that profile and
;: are pooled apart from every other origin and TLS configuration.
(define (pool-new-with-tls
  [config : HttpPoolConfig]
  [mode : connector.HttpTlsMode]) : HttpPoolNewResult
  (unless
    (and (pool-config-valid? (& config)) (connector.tls-mode-valid? (& mode)))
    (return
      (HttpPoolErr
        (connector.HttpTransportError
          (connector.HttpPhaseConfig)
          (connector.InvalidConfig)
          ""
          (connector.HttpRetryNotSafe)
          (connector.HttpDispositionNotOpened)))))
  (let
    [origins : (__tl_dyn-array PoolOriginEntry)
      (__tl_make-array PoolOriginEntry 0)]
    [table : PoolSlotTable (empty-slot-table)]
    [home : arena.Arena (arena.current)]
    (HttpPoolOk
      (HttpPool
        (next-pool-id)
        home
        config
        (connector.tls-session mode)
        origins
        table
        1
        1
        (HttpPoolStats 0 0 0 0 0 0 0)))))

;: Snapshot the deterministic operational counters of `pool`.
(define (pool-stats [pool : (& HttpPool)]) : HttpPoolStats
  (copy-pool-stats (& pool.stats)))

;: Borrow the validated configuration of `pool`.
(define (pool-config [pool : (& p HttpPool)]) : (& p HttpPoolConfig)
  (& pool.config))

;: Find the partition index matching `(identity, family)`, or `-1` if absent.
(define (find-origin-index
  [pool : (& HttpPool)]
  [identity : (& connector.HttpTransportIdentity)]
  [family : (& policy.FamilyPolicy)]) : i64
  (let
    [n : i64 (array-length pool.origins)]
    (for [i (iterator.range 0 n)]
      (when
        (and
          (array-ref pool.origins i).in-use?
          (connector.transport-identity-eq?
            (& (array-ref pool.origins i).identity)
            identity)
          (family-policy-eq? (& (array-ref pool.origins i).family) family))
        (return i)))
    -1))

;: Return active and idle counts for `origin` under `pool`'s default connector policy.
(define (pool-origin-counts [pool : (& HttpPool)] [origin : (& url.HttpOrigin)]) : HttpPoolOriginCounts
  (let
    [identity : connector.HttpTransportIdentity
      (connector.transport-identity
        origin
        (connector.tls-session-mode (& pool.tls)))]
    (pool-origin-counts-for-identity
      pool
      (& identity)
      (& pool.config.connector.family))))

;: Return active and idle counts for an explicit `(identity, family)` partition.
(define (pool-origin-counts-for-identity
  [pool : (& HttpPool)]
  [identity : (& connector.HttpTransportIdentity)]
  [family : (& policy.FamilyPolicy)]) : HttpPoolOriginCounts
  (let
    [idx : i64 (find-origin-index pool identity family)]
    (if (< idx 0)
      (HttpPoolOriginCounts 0 0)
      (HttpPoolOriginCounts
        (array-ref pool.origins idx).active
        (array-ref pool.origins idx).idle))))

;: Find or allocate a partition entry for `(identity, family)` in `pool.home`.
(define (ensure-origin-index!
  [pool : (&mut HttpPool)]
  [identity : (& connector.HttpTransportIdentity)]
  [family : (& policy.FamilyPolicy)]) : i64
  (let
    [existing : i64 (find-origin-index pool identity family)]
    (when (>= existing 0) (return existing))
    (let
      [n : i64 (array-length pool.origins)]
      [free-idx : i64 -1]
      (for [i (iterator.range 0 n)]
        (when
          (and
            (or
              (not (array-ref pool.origins i).in-use?)
              (and
                (= (array-ref pool.origins i).active 0)
                (= (array-ref pool.origins i).idle 0)))
            (< free-idx 0))
          (set! free-idx i)))
      (let
        [gen : i64 pool.next-origin-gen]
        (set! pool.next-origin-gen (+ gen 1))
        (in-arena
          pool.home
          (let
            [cloned-id : connector.HttpTransportIdentity
              (connector.clone-transport-identity identity)]
            [entry : PoolOriginEntry
              (PoolOriginEntry
                true
                gen
                cloned-id
                (copy-family-policy family)
                0
                0)]
            (if (>= free-idx 0)
              (begin
                (set! (array-ref pool.origins free-idx) entry)
                free-idx)
              (begin
                (__tl_array-push! pool.origins entry)
                n))))))))

;: Compact dead slot tombstones out of `pool.table` in `pool.home` when sparse.
(define (maybe-compact-slots! [pool : (&mut HttpPool)]) : unit
  (let
    [n : i64 (array-length pool.table.live)]
    [idle : i64 pool.stats.idle]
    [threshold : i64 (math.i64-max 16 (* 2 pool.config.max-idle-total))]
    (when
      (or (and (= idle 0) (> n 0)) (and (> n threshold) (> (- n idle) idle)))
      (in-arena
        pool.home
        (let
          [old : PoolSlotTable (replace! pool.table (empty-slot-table))]
          [old-n : i64 (array-length old.live)]
          (for [i (iterator.range 0 old-n)]
            (let
              [taken : (Tuple bool PoolSlot)
                (__tl_array-take! old.slots old.live i)]
              (when
                (tuple-ref taken 0)
                (let
                  [m : PoolSlotMeta (copy-slot-meta (& (array-ref old.meta i)))]
                  (__tl_array-push! pool.table.slots (tuple-ref taken 1))
                  (__tl_array-push! pool.table.live true)
                  (__tl_array-push! pool.table.meta m))))))))))

;: Whether an idle slot has exceeded idle-age, lifetime, request cap, or clock monotonicity.
(define (slot-expired?
  [config : (& HttpPoolConfig)]
  [meta : (& PoolSlotMeta)]
  [now-ms : i64]) : bool
  (or
    (< now-ms meta.idle-since-ms)
    (>= (- now-ms meta.idle-since-ms) config.max-idle-age-ms)
    (< now-ms meta.created-ms)
    (>= (- now-ms meta.created-ms) config.max-lifetime-ms)
    (>= meta.requests-served config.max-requests-per-connection)))

;: Decrement the idle counter on the origin owning `meta`, releasing unused entries.
(define (decrement-origin-idle!
  [pool : (&mut HttpPool)]
  [origin-index : i64]
  [origin-gen : i64]) : unit
  (when
    (and (>= origin-index 0) (< origin-index (array-length pool.origins)))
    (when
      (and
        (array-ref pool.origins origin-index).in-use?
        (= (array-ref pool.origins origin-index).generation origin-gen)
        (> (array-ref pool.origins origin-index).idle 0))
      (set!
        (array-ref pool.origins origin-index).idle
        (- (array-ref pool.origins origin-index).idle 1))
      (when
        (and
          (= (array-ref pool.origins origin-index).active 0)
          (= (array-ref pool.origins origin-index).idle 0))
        (set! (array-ref pool.origins origin-index).in-use? false)))))

;: Decrement the active counter on the origin owning a lease, releasing unused entries.
(define (decrement-origin-active!
  [pool : (&mut HttpPool)]
  [origin-index : i64]
  [origin-gen : i64]) : unit
  (when
    (> pool.stats.active 0)
    (set! pool.stats.active (- pool.stats.active 1)))
  (when
    (and (>= origin-index 0) (< origin-index (array-length pool.origins)))
    (when
      (and
        (array-ref pool.origins origin-index).in-use?
        (= (array-ref pool.origins origin-index).generation origin-gen)
        (> (array-ref pool.origins origin-index).active 0))
      (set!
        (array-ref pool.origins origin-index).active
        (- (array-ref pool.origins origin-index).active 1))
      (when
        (and
          (= (array-ref pool.origins origin-index).active 0)
          (= (array-ref pool.origins origin-index).idle 0))
        (set! (array-ref pool.origins origin-index).in-use? false)))))

;: Evict and close one live idle slot at `index`, updating pool and origin stats.
(define (evict-slot-at! [pool : (&mut HttpPool)] [index : i64]) : bool
  (let
    [taken : (Tuple bool PoolSlot)
      (__tl_array-take! pool.table.slots pool.table.live index)]
    (if (tuple-ref taken 0)
      (let
        [origin-index : i64 (array-ref pool.table.meta index).origin-index]
        [origin-gen : i64 (array-ref pool.table.meta index).origin-gen]
        (close-pool-slot (tuple-ref taken 1))
        (decrement-origin-idle! pool origin-index origin-gen)
        (set! pool.stats.idle (- pool.stats.idle 1))
        (set! pool.stats.evictions (+ pool.stats.evictions 1))
        (set! pool.stats.closes (+ pool.stats.closes 1))
        true)
      false)))

;: Prune all expired idle slots at `now-ms`. Returns the number of evicted connections.
(define (pool-prune! [pool : (&mut HttpPool)] [now-ms : i64]) : i64
  (let
    [n : i64 (array-length pool.table.live)]
    [evicted : i64 0]
    (for [i (iterator.range 0 n)]
      (when
        (array-ref pool.table.live i)
        (when
          (slot-expired?
            (& pool.config)
            (& (array-ref pool.table.meta i))
            now-ms)
          (when (evict-slot-at! pool i) (set! evicted (+ evicted 1))))))
    (when (> evicted 0) (maybe-compact-slots! pool))
    evicted))

;: Deterministically close every idle connection currently stored in `pool`.
;: Returns the number of connections closed.
(define (pool-clear-idle! [pool : (&mut HttpPool)]) : i64
  (let
    [n : i64 (array-length pool.table.live)]
    [closed : i64 0]
    (for [i (iterator.range 0 n)]
      (let
        [taken : (Tuple bool PoolSlot)
          (__tl_array-take! pool.table.slots pool.table.live i)]
        (when
          (tuple-ref taken 0)
          (let
            [origin-index : i64 (array-ref pool.table.meta i).origin-index]
            [origin-gen : i64 (array-ref pool.table.meta i).origin-gen]
            (close-pool-slot (tuple-ref taken 1))
            (decrement-origin-idle! pool origin-index origin-gen)
            (set! pool.stats.idle (- pool.stats.idle 1))
            (set! pool.stats.closes (+ pool.stats.closes 1))
            (set! closed (+ closed 1))))))
    (maybe-compact-slots! pool)
    closed))

;: Close every idle connection in `pool`, consume the pool, and return final stats.
(define (pool-close! [pool : HttpPool]) : HttpPoolStats
  (let
    [_closed : i64 (pool-clear-idle! (&mut pool))]
    [final-stats : HttpPoolStats (pool-stats (& pool))]
    (close-pool pool)
    final-stats))

;: Find the oldest live idle slot globally (`origin-filter < 0`) or for one origin.
;: Ties are broken deterministically by lowest sequence number.
(define (find-oldest-idle-slot
  [pool : (& HttpPool)]
  [origin-filter : i64]
  [origin-gen : i64]) : i64
  (let
    [n : i64 (array-length pool.table.live)]
    [best : i64 -1]
    [best-idle-ms : i64 0]
    [best-seq : i64 0]
    (for [i (iterator.range 0 n)]
      (when
        (array-ref pool.table.live i)
        (let
          [m-origin : i64 (array-ref pool.table.meta i).origin-index]
          [m-gen : i64 (array-ref pool.table.meta i).origin-gen]
          [m-idle-ms : i64 (array-ref pool.table.meta i).idle-since-ms]
          [m-seq : i64 (array-ref pool.table.meta i).seq]
          (when
            (or
              (< origin-filter 0)
              (and (= m-origin origin-filter) (= m-gen origin-gen)))
            (when
              (or
                (< best 0)
                (< m-idle-ms best-idle-ms)
                (and (= m-idle-ms best-idle-ms) (< m-seq best-seq)))
              (set! best i)
              (set! best-idle-ms m-idle-ms)
              (set! best-seq m-seq))))))
    best))

;: Find the freshest (MRU) live idle slot matching `(origin-index, origin-gen)`.
(define (find-newest-idle-slot
  [pool : (& HttpPool)]
  [origin-index : i64]
  [origin-gen : i64]) : i64
  (let
    [n : i64 (array-length pool.table.live)]
    [best : i64 -1]
    [best-idle-ms : i64 0]
    [best-seq : i64 0]
    (for [i (iterator.range 0 n)]
      (when
        (array-ref pool.table.live i)
        (let
          [m-origin : i64 (array-ref pool.table.meta i).origin-index]
          [m-gen : i64 (array-ref pool.table.meta i).origin-gen]
          [m-idle-ms : i64 (array-ref pool.table.meta i).idle-since-ms]
          [m-seq : i64 (array-ref pool.table.meta i).seq]
          (when
            (and (= m-origin origin-index) (= m-gen origin-gen))
            (when
              (or
                (< best 0)
                (> m-idle-ms best-idle-ms)
                (and (= m-idle-ms best-idle-ms) (> m-seq best-seq)))
              (set! best i)
              (set! best-idle-ms m-idle-ms)
              (set! best-seq m-seq))))))
    best))

;: Move-only lease of a checked-out connection from an `HttpPool`.
;: Abandoning a lease without returning it deterministically closes the socket.
(defstruct HttpPoolLease
  (:cleanup close-pool-lease)
  (pool-id i64 (:opaque))
  (origin-index i64 (:opaque))
  (origin-gen i64 (:opaque))
  (origin url.HttpOrigin (:opaque))
  (identity connector.HttpTransportIdentity (:opaque))
  (peer net.SocketAddr (:opaque))
  (created-ms i64 (:opaque))
  (requests-served i64 (:opaque))
  (reused? bool (:opaque))
  (connection exchange.HttpExchangeConnection (:opaque) (:owned)))

;: Whether this lease came from an existing pooled idle connection.
(define (lease-reused? [lease : (& HttpPoolLease)]) : bool
  lease.reused?)

;: Return the concrete peer socket address of this lease.
(define (lease-peer [lease : (& HttpPoolLease)]) : net.SocketAddr
  (connector.copy-socket-addr (& lease.peer)))

;: Borrow the canonical HTTP origin attested by this lease.
(define (lease-origin [lease : (& l HttpPoolLease)]) : (& l url.HttpOrigin)
  (& lease.origin))

;: Borrow the transport identity attested by this lease.
(define (lease-identity [lease : (& l HttpPoolLease)]) : (&
    l
    connector.HttpTransportIdentity)
  (& lease.identity))

;: Return the monotonic millisecond timestamp when this connection was established.
(define (lease-created-ms [lease : (& HttpPoolLease)]) : i64
  lease.created-ms)

;: Return the number of completed exchanges already served on this connection.
(define (lease-requests-served [lease : (& HttpPoolLease)]) : i64
  lease.requests-served)

;: Update the phase I/O limits on the leased connection.
(define (lease-set-limits!
  [lease : (&mut HttpPoolLease)]
  [limits : net.NetLimits]) : unit
  (exchange.exchange-connection-set-limits! (&mut lease.connection) limits))

;: Result of checking out a connection lease from an `HttpPool`.
(defenum HttpPoolCheckoutResult
  (:must-use)
  (:cleanup drop-checkout-result)
  (HttpPoolLeased HttpPoolLease (:owned))
  (HttpPoolCheckoutErr HttpPoolError))

;: Dial target kind dispatched during fresh pool checkout.
(defenum PoolDialTarget
  (:lifetimes o t)
  (PoolDialOrigin (& o url.HttpOrigin))
  (PoolDialUrl (& o url.HttpOrigin) (& t url.HttpUrl))
  (PoolDialRedirect (& o redirect.HttpRedirectExchange))
  (PoolDialAuth (& o url.HttpOrigin) (& t bytes)))

;: Check and serialize a request for a dial target. A URL or redirect target
;: binds its method and URL identity into the exchange, so the response can
;: later be matched to its request; an origin or auth target sends `target`.
(define (dial-prepare
  [dial : (& (PoolDialTarget o t))]
  [method : (& http.HttpMethod)]
  [target : (& http.HttpRequestTarget)]
  [headers : (& http.HttpHeaders)]
  [limits : (& exchange.HttpExchangeLimits)]
  [trailers : (& trailer_policy.HttpTrailerPolicy)]
  [mode : exchange.HttpExchangeRequestMode]) : exchange.HttpExchangePreparation
  (match dial
    [(PoolDialUrl _ destination)
      (exchange.prepare-url-request
        (copy-method method)
        destination
        (http.clone-http-headers headers)
        (copy-exchange-limits limits)
        (trailer_policy.clone-http-trailer-policy trailers)
        mode)]
    [(PoolDialRedirect plan)
      (exchange.prepare-url-request
        (copy-method method)
        (& plan.request.url)
        (http.clone-http-headers headers)
        (copy-exchange-limits limits)
        (trailer_policy.clone-http-trailer-policy trailers)
        mode)]
    [_
      (exchange.prepare-request
        (copy-method method)
        (copy-target target)
        (http.clone-http-headers headers)
        (copy-exchange-limits limits)
        (trailer_policy.clone-http-trailer-policy trailers)
        mode)]))

;: Start a prepared exchange on a leased connection, or return the
;: connection untouched with the preflight rejection.
(define (dial-start
  [connection : exchange.HttpExchangeConnection]
  [prepared : exchange.HttpExchangePreparation]) : exchange.HttpExchangeStart
  (match prepared
    [(HttpPrepared request)
      (exchange.HttpExchangeStarted
        (exchange.begin-prepared connection request))]
    [(HttpPreparationRejected reason)
      (exchange.HttpExchangeRejected reason connection)]))

;: Start a prepared source-driven exchange, or retire the attempt with the
;: preflight rejection.
(define (dial-start-source
  [connection : exchange.HttpExchangeConnection]
  [prepared : exchange.HttpExchangePreparation]
  [attempt : (source.HttpBodySource input)]) : (exchange.HttpExchangeSourceStart
    input)
  (match prepared
    [(HttpPrepared request)
      (exchange.begin-prepared-source connection request attempt)]
    [(HttpPreparationRejected reason)
      (exchange.reject-source connection attempt reason)]))

;: The exchange mode of a pool upload: an empty fixed body or `intent`.
(define (upload-mode
  [intent : (& http.HttpRequestBodyIntent)]
  [limits : (& encode.HttpRequestBodyLimits)]) : exchange.HttpExchangeRequestMode
  (exchange.ExchangeUpload
    (copy-body-intent intent)
    (copy-upload-limits limits)))

;: Validate target approval, scheme policy, and connector config before any I/O.
(define (validate-dial-target
  [target : (& (PoolDialTarget o t))]
  [config : (& connector.HttpConnectorConfig)]
  [mode : (& connector.HttpTlsMode)]) : (Tuple bool HttpPoolError)
  (let
    [ok-placeholder : HttpPoolError (PoolExhausted "")]
    (match target
      [(PoolDialRedirect plan)
        (unless
          (connector.redirect-plan-origin-valid? plan)
          (let
            [origin : url.HttpOrigin (url.http-url-origin (& plan.request.url))]
            (return
              (tuple
                false
                (PoolTransportError
                  (connector.HttpTransportError
                    (connector.HttpPhasePolicy)
                    (connector.UnapprovedTarget)
                    (url.http-origin-key (& origin))
                    (connector.HttpRetryNotSafe)
                    (connector.HttpDispositionNotOpened)))))))]
      [(PoolDialAuth origin req-target)
        (unless
          (connector.origin-form-target-valid? req-target)
          (return
            (tuple
              false
              (PoolTransportError
                (connector.HttpTransportError
                  (connector.HttpPhasePolicy)
                  (connector.UnapprovedTarget)
                  (url.http-origin-key origin)
                  (connector.HttpRetryNotSafe)
                  (connector.HttpDispositionNotOpened))))))]
      [(or (PoolDialOrigin _) (PoolDialUrl _ _)) unit])
    (let
      [origin
        (match target
          [(PoolDialOrigin o) o]
          [(PoolDialUrl o _) o]
          [(PoolDialRedirect plan) (& plan.origin)]
          [(PoolDialAuth o _) o])]
      [origin-key : String (url.http-origin-key origin)]
      (when
        (or
          (not (connector.connector-config-valid? config))
          (not (connector.tls-mode-valid? mode))
          (< origin.port 1)
          (> origin.port 65535))
        (return
          (tuple
            false
            (PoolTransportError
              (connector.HttpTransportError
                (connector.HttpPhaseConfig)
                (connector.InvalidConfig)
                origin-key
                (connector.HttpRetryNotSafe)
                (connector.HttpDispositionNotOpened))))))
      (match (& origin.scheme)
        [(HttpSchemeHttps)
          (match mode
            [(HttpTlsOff)
              (return
                (tuple
                  false
                  (PoolTransportError
                    (connector.HttpTransportError
                      (connector.HttpPhasePolicy)
                      (connector.UnsupportedTransport)
                      origin-key
                      (connector.HttpRetryNotSafe)
                      (connector.HttpDispositionNotOpened)))))]
            [(HttpTlsVerified _) unit])]
        [(HttpSchemeHttp) unit])
      (tuple true ok-placeholder))))

;: Internal checkout supporting idle reuse, idle peek-probe, eviction, and fresh dial.
(define (checkout-internal!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [target : (& (PoolDialTarget o t))]
  [dial-config : connector.HttpConnectorConfig]
  [cap : query.Capabilities]
  [force-fresh? : bool]) : HttpPoolCheckoutResult
  (let
    [check : (Tuple bool HttpPoolError)
      (validate-dial-target
        target
        (& dial-config)
        (connector.tls-session-mode (& pool.tls)))]
    (unless
      (tuple-ref check 0)
      (return (HttpPoolCheckoutErr (tuple-ref check 1)))))
  (let
    [origin
      (match target
        [(PoolDialOrigin o) o]
        [(PoolDialUrl o _) o]
        [(PoolDialRedirect plan) (& plan.origin)]
        [(PoolDialAuth o _) o])]
    [origin-key : String (url.http-origin-key origin)]
    (when
      (cap.canceled)
      (return
        (HttpPoolCheckoutErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseDns)
              (connector.Canceled)
              origin-key
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionNotOpened))))))
    (let
      [now-ms : i64 (cap.transport.now-ms cap.transport.context)]
      (when
        (< now-ms 0)
        (return
          (HttpPoolCheckoutErr
            (PoolTransportError
              (connector.HttpTransportError
                (connector.HttpPhaseDns)
                (connector.ClockUnavailable)
                origin-key
                (connector.HttpRetryBeforeRequestBytes)
                (connector.HttpDispositionNotOpened))))))
      (let
        [overall : net.NetDeadline
          (connector.resolve-overall-deadline (& dial-config.deadlines) now-ms)]
        (when
          (connector.deadline-expired? now-ms overall)
          (return
            (HttpPoolCheckoutErr
              (PoolTransportError
                (connector.HttpTransportError
                  (connector.HttpPhaseDns)
                  (connector.TimedOut)
                  origin-key
                  (connector.HttpRetryBeforeRequestBytes)
                  (connector.HttpDispositionNotOpened)))))))
      (pool-prune! pool now-ms)
      (let
        [identity : connector.HttpTransportIdentity
          (connector.transport-identity
            origin
            (connector.tls-session-mode (& pool.tls)))]
        [origin-idx : i64
          (find-origin-index pool (& identity) (& dial-config.family))]
        (when
          (and (not force-fresh?) (>= origin-idx 0))
          (let
            [origin-gen : i64 (array-ref pool.origins origin-idx).generation]
            [searching? : bool true]
            (while searching?
              (let
                [slot-idx : i64
                  (find-newest-idle-slot pool origin-idx origin-gen)]
                (if (< slot-idx 0)
                  (set! searching? false)
                  (let
                    [taken : (Tuple bool PoolSlot)
                      (__tl_array-take!
                        pool.table.slots
                        pool.table.live
                        slot-idx)]
                    [meta : PoolSlotMeta
                      (copy-slot-meta (& (array-ref pool.table.meta slot-idx)))]
                    (if (tuple-ref taken 0)
                      (let
                        [slot : PoolSlot (tuple-ref taken 1)]
                        (decrement-origin-idle! pool origin-idx origin-gen)
                        (set! pool.stats.idle (- pool.stats.idle 1))
                        (match slot
                          [(PoolSlotEmpty) unit]
                          [(PoolSlotIdle conn)
                            (match (exchange.exchange-connection-probe-idle!
                              conn)
                              [(HttpExchangeIdleReady ready-conn)
                                (set!
                                  (array-ref pool.origins origin-idx).in-use?
                                  true)
                                (set!
                                  (array-ref pool.origins origin-idx).active
                                  (+
                                    (array-ref pool.origins origin-idx).active
                                    1))
                                (set! pool.stats.active (+ pool.stats.active 1))
                                (set! pool.stats.reuses (+ pool.stats.reuses 1))
                                (maybe-compact-slots! pool)
                                (return
                                  (HttpPoolLeased
                                    (HttpPoolLease
                                      pool.id
                                      origin-idx
                                      origin-gen
                                      (connector.copy-origin origin)
                                      (connector.clone-transport-identity
                                        (& identity))
                                      meta.peer
                                      meta.created-ms
                                      meta.requests-served
                                      true
                                      ready-conn)))]
                              [(HttpExchangeIdleClosed)
                                (set!
                                  pool.stats.evictions
                                  (+ pool.stats.evictions 1))
                                (set! pool.stats.closes (+ pool.stats.closes 1))]
                              [(HttpExchangeIdleUnexpectedData)
                                (set!
                                  pool.stats.evictions
                                  (+ pool.stats.evictions 1))
                                (set! pool.stats.closes (+ pool.stats.closes 1))])]))
                      (set! searching? false))))))
            (maybe-compact-slots! pool)))
        ;; Enforce per-origin and global active caps before dialing fresh.
        (let
          [current-idx : i64
            (find-origin-index pool (& identity) (& dial-config.family))]
          (when
            (and
              (>= current-idx 0)
              (>=
                (array-ref pool.origins current-idx).active
                pool.config.max-connections-per-origin))
            (return (HttpPoolCheckoutErr (PoolExhausted origin-key)))))
        (when
          (>= pool.stats.active pool.config.max-total-connections)
          (return (HttpPoolCheckoutErr (PoolExhausted origin-key))))
        ;; Evict globally oldest idle slot(s) if total (active + idle) hits global cap.
        (while (and
          (>=
            (+ pool.stats.active pool.stats.idle)
            pool.config.max-total-connections)
          (> pool.stats.idle 0))
          (let
            [victim : i64 (find-oldest-idle-slot pool -1 0)]
            (when (< victim 0) (break))
            (let
              [_evicted : bool (evict-slot-at! pool victim)]
              unit)))
        (maybe-compact-slots! pool)
        ;; Dial fresh via stdlib.net.http_connector.
        (let
          ;; `validate-dial-target` already checked redirect approval and the
          ;; auth target.
          [dial-origin : (& o url.HttpOrigin)
            (match target
              [(PoolDialOrigin o) o]
              [(PoolDialUrl o _) o]
              [(PoolDialRedirect plan) (& plan.origin)]
              [(PoolDialAuth o _) o])]
          [dial-result : connector.HttpConnectResult
            (connector.connect-origin-tls!
              state
              dial-origin
              dial-config
              (&mut pool.tls)
              cap)]
          (match dial-result
            [(HttpConnectErr err)
              (HttpPoolCheckoutErr (PoolTransportError err))]
            [(HttpConnectOk stream)
              (let
                [ts : connector.HttpConnectTimestamps
                  (connector.connected-stream-timestamps (& stream))]
                [peer : net.SocketAddr
                  (connector.connected-stream-peer (& stream))]
                [conn-origin : url.HttpOrigin
                  (connector.copy-origin
                    (connector.connected-stream-origin (& stream)))]
                [conn-id : connector.HttpTransportIdentity
                  (connector.clone-transport-identity
                    (connector.connected-stream-identity (& stream)))]
                [conn : exchange.HttpExchangeConnection
                  (connector.connected-stream-into-connection stream)]
                [idx : i64
                  (ensure-origin-index! pool (& conn-id) (& dial-config.family))]
                [gen : i64 (array-ref pool.origins idx).generation]
                (set!
                  (array-ref pool.origins idx).active
                  (+ (array-ref pool.origins idx).active 1))
                (set! pool.stats.active (+ pool.stats.active 1))
                (set! pool.stats.connects (+ pool.stats.connects 1))
                (HttpPoolLeased
                  (HttpPoolLease
                    pool.id
                    idx
                    gen
                    conn-origin
                    conn-id
                    peer
                    ts.connected-ms
                    0
                    false
                    conn)))]))))))

;: Check out an idle or freshly connected HTTP connection for `origin`.
(define (pool-checkout-origin!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [origin : (& o url.HttpOrigin)]
  [cap : query.Capabilities]) : HttpPoolCheckoutResult
  (let
    [target : (PoolDialTarget o o) (PoolDialOrigin origin)]
    (checkout-internal!
      pool
      state
      (& target)
      (copy-connector-config (& pool.config.connector))
      cap
      false)))

;: Check out a connection for `origin` under an explicit connector policy/config.
(define (pool-checkout-origin-with-config!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [origin : (& o url.HttpOrigin)]
  [dial-config : connector.HttpConnectorConfig]
  [cap : query.Capabilities]) : HttpPoolCheckoutResult
  (let
    [target : (PoolDialTarget o o) (PoolDialOrigin origin)]
    (checkout-internal! pool state (& target) dial-config cap false)))

;: Check out an idle or freshly connected HTTP connection for `destination`'s origin.
(define (pool-checkout-url!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [destination : (& url.HttpUrl)]
  [cap : query.Capabilities]) : HttpPoolCheckoutResult
  (let
    [origin : url.HttpOrigin (url.http-url-origin destination)]
    (pool-checkout-origin! pool state (& origin) cap)))

;: Verify an approved `#7183` redirect plan and check out a connection for its origin.
(define (pool-checkout-redirect-plan!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [plan : (& p redirect.HttpRedirectExchange)]
  [cap : query.Capabilities]) : HttpPoolCheckoutResult
  (let
    [target : (PoolDialTarget p p) (PoolDialRedirect plan)]
    (checkout-internal!
      pool
      state
      (& target)
      (copy-connector-config (& pool.config.connector))
      cap
      false)))

;: Verify a `#7339` origin-auth `(origin, target)` pair and check out a connection.
(define (pool-checkout-auth-target!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [origin : (& o url.HttpOrigin)]
  [target : (& t bytes)]
  [cap : query.Capabilities]) : HttpPoolCheckoutResult
  (let
    [dial : (PoolDialTarget o t) (PoolDialAuth origin target)]
    (checkout-internal!
      pool
      state
      (& dial)
      (copy-connector-config (& pool.config.connector))
      cap
      false)))

;: Internal helper returning a reusable connection to `pool`, or closing it
;: when over caps or from another pool. The connection is healthy, so a TLS
;: stream gets a close_notify; failed exchanges are aborted elsewhere.
(define (return-connection-internal!
  [pool : (&mut HttpPool)]
  [pool-id : i64]
  [origin-index : i64]
  [origin-gen : i64]
  [created-ms : i64]
  [requests-served : i64]
  [peer : net.SocketAddr]
  [conn : exchange.HttpExchangeConnection]
  [now-ms : i64]
  [completed-request? : bool]) : bool
  (when
    (!= pool-id pool.id)
    (exchange.exchange-close-notify conn)
    (return false))
  (decrement-origin-active! pool origin-index origin-gen)
  (let
    [next-requests : i64
      (if completed-request?
        (+ requests-served 1)
        requests-served)]
    (when
      (or
        (< now-ms 0)
        (< now-ms created-ms)
        (= pool.config.max-idle-total 0)
        (= pool.config.max-idle-per-origin 0)
        (<= pool.config.max-idle-age-ms 0)
        (>= next-requests pool.config.max-requests-per-connection)
        (>= (- now-ms created-ms) pool.config.max-lifetime-ms)
        (< origin-index 0)
        (>= origin-index (array-length pool.origins)))
      (exchange.exchange-close-notify conn)
      (set! pool.stats.closes (+ pool.stats.closes 1))
      (return false))
    (when
      (!= (array-ref pool.origins origin-index).generation origin-gen)
      (exchange.exchange-close-notify conn)
      (set! pool.stats.closes (+ pool.stats.closes 1))
      (return false))
    (pool-prune! pool now-ms)
    (when
      (!= (array-ref pool.origins origin-index).generation origin-gen)
      (exchange.exchange-close-notify conn)
      (set! pool.stats.closes (+ pool.stats.closes 1))
      (return false))
    ;; Enforce per-origin idle cap by evicting the oldest idle slot of this origin.
    (while (>=
      (array-ref pool.origins origin-index).idle
      pool.config.max-idle-per-origin)
      (let
        [victim : i64 (find-oldest-idle-slot pool origin-index origin-gen)]
        (when (< victim 0) (break))
        (let
          [_evicted : bool (evict-slot-at! pool victim)]
          unit)))
    ;; Enforce global idle cap and global total cap by evicting globally oldest idle slots.
    (while (and
      (or
        (>= pool.stats.idle pool.config.max-idle-total)
        (>=
          (+ pool.stats.active pool.stats.idle)
          pool.config.max-total-connections))
      (> pool.stats.idle 0))
      (let
        [victim : i64 (find-oldest-idle-slot pool -1 0)]
        (when (< victim 0) (break))
        (let
          [_evicted : bool (evict-slot-at! pool victim)]
          unit)))
    (when
      (or
        (>= pool.stats.idle pool.config.max-idle-total)
        (>=
          (+ pool.stats.active pool.stats.idle)
          pool.config.max-total-connections))
      (exchange.exchange-close-notify conn)
      (set! pool.stats.closes (+ pool.stats.closes 1))
      (return false))
    (let
      [seq : i64 pool.next-seq]
      (set! pool.next-seq (+ seq 1))
      (in-arena
        pool.home
        (__tl_array-push! pool.table.slots (PoolSlotIdle conn))
        (__tl_array-push! pool.table.live true)
        (__tl_array-push!
          pool.table.meta
          (PoolSlotMeta
            origin-index
            origin-gen
            created-ms
            now-ms
            next-requests
            seq
            (connector.copy-socket-addr (& peer)))))
      (set! (array-ref pool.origins origin-index).in-use? true)
      (set!
        (array-ref pool.origins origin-index).idle
        (+ (array-ref pool.origins origin-index).idle 1))
      (set! pool.stats.idle (+ pool.stats.idle 1))
      true)))

;: Return an unused or reusable `HttpPoolLease` to `pool` at `now-ms`.
;: Returns `true` if kept idle, `false` if closed due to caps, expiry, or pool mismatch.
(define (pool-return!
  [pool : (&mut HttpPool)]
  [lease : HttpPoolLease]
  [now-ms : i64]) : bool
  (return-connection-internal!
    pool
    lease.pool-id
    lease.origin-index
    lease.origin-gen
    lease.created-ms
    lease.requests-served
    lease.peer
    lease.connection
    now-ms
    false))

;: Discard a leased connection, aborting its socket (a TLS stream gets no
;: close_notify, since the lease state is unknown) and releasing its active slot.
(define (pool-discard! [pool : (&mut HttpPool)] [lease : HttpPoolLease]) : unit
  (let
    [same-pool? : bool (= lease.pool-id pool.id)]
    [origin-index : i64 lease.origin-index]
    [origin-gen : i64 lease.origin-gen]
    (exchange.exchange-close lease.connection)
    (when
      same-pool?
      (decrement-origin-active! pool origin-index origin-gen)
      (set! pool.stats.closes (+ pool.stats.closes 1)))))

;: Release an active slot whose underlying socket was already closed by `http_exchange`.
(define (record-closed-active!
  [pool : (&mut HttpPool)]
  [pool-id : i64]
  [origin-index : i64]
  [origin-gen : i64]) : unit
  (when
    (= pool-id pool.id)
    (decrement-origin-active! pool origin-index origin-gen)
    (set! pool.stats.closes (+ pool.stats.closes 1))))

;: Classify an exchange failure into a secret-free `PoolTransportError` or `PoolProtocolError`.
(define (classify-exchange-error
  [origin : (& url.HttpOrigin)]
  [err : exchange.HttpExchangeError]) : HttpPoolError
  (let
    [transport : connector.HttpTransportError
      (connector.transport-error-from-exchange origin (& err))]
    [pure-transport? : bool
      (match (& err.cause)
        [(HttpExchangeTransport _) true]
        [(HttpExchangeBodyError body-err)
          (match (& body-err.kind)
            [(HttpBodyIncomplete signal)
              (match signal
                [(or (HttpBodyTimeout) (HttpBodyCancelled)) true]
                [_ false])]
            [_ false])]
        [(HttpExchangeSourceError source-err)
          (match source-err
            [(HttpBodyCanceled) true]
            [_ false])]
        [_ false])]
    (if pure-transport?
      (PoolTransportError transport)
      (PoolProtocolError transport err))))

;: True only when an exchange failed on a stale transport error before ANY
;: request or response wire byte was observed.
(define (stale-retryable-error? [err : (& exchange.HttpExchangeError)]) : bool
  (and
    (match (& err.retry-evidence)
      [(HttpExchangeNoBytesObserved) true]
      [_ false])
    (= err.counts.request-head-accepted 0)
    (= err.counts.request-body-accepted 0)
    (= err.counts.response-head-consumed 0)
    (= err.counts.response-body-consumed 0)
    (match (& err.cause)
      [(HttpExchangeTransport signal)
        (match signal
          [(or (HttpBodyOrderlyEof) (HttpBodyReset) (HttpBodyIoFailure)
               (HttpBodyTlsCloseNotify) (HttpBodyTlsIncompleteClose))
            true]
          [_ false])]
      [_ false])))

;: Whether a `#7342` `HttpBodyCapability` explicitly permits stale-connection replay.
(define (capability-replayable?
  [capability : (& (source.HttpBodyCapability input))]) : bool
  (match capability
    [(HttpBodyNoBody) true]
    [(HttpBodyTrivialZero) true]
    [(HttpBodyReplay _) true]
    [(HttpBodyOneShot _) false]))

;: Check that a `#7342` `HttpBodyDescriptor` is valid and matches `intent` framing.
(define (descriptor-matches-intent?
  [descriptor : (& (source.HttpBodyDescriptor input))]
  [intent : (& http.HttpRequestBodyIntent)]) : bool
  (and
    (source.body-descriptor-valid? descriptor)
    (match (& descriptor.framing)
      [(HttpBodyNone)
        (match intent
          [(HttpRequestBodyNone) true]
          [_ false])]
      [(HttpBodyExact length)
        (match intent
          [(HttpRequestBodyFixed expected) (= length expected)]
          [_ false])]
      [(HttpBodyChunked _ _)
        (match intent
          [(HttpRequestBodyChunked _) true]
          [_ false])])))

;: Check that a `#7342` `HttpBodyCapability` matches `intent` framing.
(define (capability-matches-intent?
  [capability : (& (source.HttpBodyCapability cap-life))]
  [intent : (& http.HttpRequestBodyIntent)]) : bool
  (match capability
    [(HttpBodyNoBody)
      (match intent
        [(HttpRequestBodyNone) true]
        [_ false])]
    [(HttpBodyTrivialZero)
      (match intent
        [(HttpRequestBodyFixed 0) true]
        [_ false])]
    [(HttpBodyOneShot desc) (descriptor-matches-intent? (& desc) intent)]
    [(HttpBodyReplay replay)
      (let
        [desc (source.body-replay-descriptor replay)]
        (descriptor-matches-intent? (& desc) intent))]))

;: Validate that a `#7342` source descriptor, provenance, intent, and capability agree before I/O.
(define (source-matches-capability-and-intent?
  [descriptor : (& (source.HttpBodyDescriptor input))]
  [attempt-origin : source.HttpBodyAttemptOrigin]
  [intent : (& http.HttpRequestBodyIntent)]
  [capability : (& (source.HttpBodyCapability cap-life))]) : bool
  (and
    (descriptor-matches-intent? descriptor intent)
    (match capability
      [(HttpBodyNoBody)
        (and
          (match (& descriptor.framing)
            [(HttpBodyNone) true]
            [_ false])
          (match intent
            [(HttpRequestBodyNone) true]
            [_ false]))]
      [(HttpBodyTrivialZero)
        (and
          (match (& descriptor.framing)
            [(HttpBodyExact 0) true]
            [_ false])
          (match intent
            [(HttpRequestBodyFixed 0) true]
            [_ false]))]
      [(HttpBodyOneShot cap-desc)
        (source.body-descriptors-eq? descriptor (& cap-desc))]
      [(HttpBodyReplay replay)
        (let
          [policy-desc (source.body-replay-descriptor replay)]
          (and
            (source.body-descriptors-eq? descriptor (& policy-desc))
            (match attempt-origin
              [(HttpBodyFactoryAttempt token)
                (source.body-replay-token-eq?
                  token
                  (source.body-replay-token replay))]
              [_ false])))])))

;: Move-only handle to a live pooled HTTP response stream with deterministic `:cleanup`.
;: Abandoning the response closes the underlying connection without returning it to the pool.
(defstruct HttpPooledResponse
  (:cleanup close-pooled-response)
  (pool-id i64 (:opaque))
  (origin-index i64 (:opaque))
  (origin-gen i64 (:opaque))
  (origin url.HttpOrigin (:opaque))
  (identity connector.HttpTransportIdentity (:opaque))
  (peer net.SocketAddr (:opaque))
  (created-ms i64 (:opaque))
  (requests-served i64 (:opaque))
  (reused? bool (:opaque))
  (retried? bool (:opaque))
  (deadlines connector.HttpPhaseDeadlines (:opaque))
  (overall-deadline net.NetDeadline (:opaque))
  (body-overall-ms i64 (:opaque))
  (io-work i64 (:opaque))
  (body exchange.HttpExchangeBody (:opaque) (:owned)))

;: Borrow the checked final response head.
(define (pooled-response-head [response : (& r HttpPooledResponse)]) : (&
    r
    http.HttpResponseHead)
  (exchange.exchange-response-head (& response.body)))

;: Whether this response was obtained over a reused pooled connection.
(define (pooled-response-reused? [response : (& HttpPooledResponse)]) : bool
  response.reused?)

;: Whether this response succeeded after a transparent stale-connection retry.
(define (pooled-response-retried? [response : (& HttpPooledResponse)]) : bool
  response.retried?)

;: Borrow the canonical origin attested by this response.
(define (pooled-response-origin [response : (& r HttpPooledResponse)]) : (&
    r
    url.HttpOrigin)
  (& response.origin))

;: Return the concrete peer socket address that served this response.
(define (pooled-response-peer [response : (& HttpPooledResponse)]) : net.SocketAddr
  (connector.copy-socket-addr (& response.peer)))

;: Inspect body framing progress without advancing the exchange or calling the transport.
(define (pooled-response-snapshot [response : (& HttpPooledResponse)]) : exchange.HttpExchangeBodySnapshot
  (exchange.exchange-body-snapshot (& response.body)))

;: Borrow the unread exchange body so a planner can check its request binding.
(define (pooled-response-body [response : (& r HttpPooledResponse)]) : (&
    r
    exchange.HttpExchangeBody)
  (& response.body))

;: Result of reading the next decoded body chunk from an `HttpPooledResponse`.
(defenum HttpPoolBodyRead
  (:must-use)
  (:cleanup drop-pool-body-read)
  (PoolBodyData i64 HttpPooledResponse (:owned))
  (PoolBodyComplete
    http.HttpResponseHead
    body.HttpBodyCompletion
    exchange.HttpExchangeCounts
    bool)
  (PoolBodyFailed HttpPoolError))

;: Completed response head, buffered body bytes, completion metadata, and reuse flags.
(defstruct HttpPooledCollected
  (head http.HttpResponseHead)
  (body byte_buf.ByteBuf)
  (completion body.HttpBodyCompletion)
  (counts exchange.HttpExchangeCounts)
  (reused? bool)
  (retried? bool)
  (returned-to-pool? bool))

;: Result of collecting a bounded pooled response body into memory.
(defenum HttpPoolCollectResult
  (:must-use)
  (PoolCollected HttpPooledCollected)
  (PoolCollectErr HttpPoolError))

;: Result of executing a bodyless, byte-body, redirect, or auth-target pooled request.
(defenum HttpPoolRequestResult
  (:must-use)
  (:cleanup drop-pool-request-result)
  (PoolResponseOk HttpPooledResponse (:owned))
  (PoolResponseErr HttpPoolError))

;: Result of executing a `#7342` `HttpBodySource` request through an `HttpPool`.
(defenum HttpPoolSourceResult
  (:must-use)
  (:cleanup drop-pool-source-result)
  (PoolSourceResponseOk
    HttpPooledResponse
    (:owned)
    exchange.HttpExchangeSourceReport)
  (PoolSourceResponseErr HttpPoolError exchange.HttpExchangeSourceReport))

;: Result of executing a `#7342` `HttpBodyFactory` request through an `HttpPool`.
;: The serialized factory owner is always returned to the caller.
(defenum HttpPoolFactoryResult
  (:must-use)
  (:lifetimes input)
  (:cleanup drop-pool-factory-result)
  (PoolFactoryResponseOk
    HttpPooledResponse
    (:owned)
    (source.HttpBodyFactory input)
    (:owned)
    exchange.HttpExchangeSourceReport)
  (PoolFactoryResponseErr
    HttpPoolError
    (source.HttpBodyFactory input)
    (:owned)
    exchange.HttpExchangeSourceReport))

;: Abandon an open pooled response, closing its socket and releasing its active slot.
;: An abandoned response's connection never re-enters the pool.
(define (pool-response-abandon!
  [pool : (&mut HttpPool)]
  [response : HttpPooledResponse]) : unit
  (let
    [pool-id : i64 response.pool-id]
    [origin-index : i64 response.origin-index]
    [origin-gen : i64 response.origin-gen]
    (exchange.exchange-abandon-body response.body)
    (record-closed-active! pool pool-id origin-index origin-gen)))

;: Read the next decoded chunk of an `HttpPooledResponse` under response-body
;: idle, response-body overall, and request overall deadlines plus live cancellation.
;: Clean completion returns a reusable connection to `pool` when under pool caps.
(define (pool-response-read!
  [pool : (&mut HttpPool)]
  [response : HttpPooledResponse]
  [output : (&mut bytes)]
  [cap : query.Capabilities]) : HttpPoolBodyRead
  (let
    [pool-id : i64 response.pool-id]
    [origin-index : i64 response.origin-index]
    [origin-gen : i64 response.origin-gen]
    [origin : url.HttpOrigin response.origin]
    [identity : connector.HttpTransportIdentity response.identity]
    [peer : net.SocketAddr response.peer]
    [created-ms : i64 response.created-ms]
    [requests-served : i64 response.requests-served]
    [reused? : bool response.reused?]
    [retried? : bool response.retried?]
    [deadlines : connector.HttpPhaseDeadlines response.deadlines]
    [overall : net.NetDeadline response.overall-deadline]
    [body-overall-ms : i64 response.body-overall-ms]
    [io-work : i64 response.io-work]
    [origin-key : String (url.http-origin-key (& origin))]
    [start-ms : i64 (cap.transport.now-ms cap.transport.context)]
    (when
      (< start-ms 0)
      (exchange.exchange-abandon-body response.body)
      (record-closed-active! pool pool-id origin-index origin-gen)
      (return
        (PoolBodyFailed
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseResponseBody)
              (connector.ClockUnavailable)
              origin-key
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionClosed))))))
    (let
      [body-cap : net.NetDeadline
        (connector.earlier-deadline (net.Deadline body-overall-ms) overall)]
      [idle-deadline : i64
        (connector.phase-deadline-at
          start-ms
          deadlines.response-body-idle-ms
          body-cap)]
      [init-snap : exchange.HttpExchangeBodySnapshot
        (exchange.exchange-body-snapshot (& response.body))]
      [prev-consumed : i64 init-snap.counts.response-body-consumed]
      [step-slot : exchange.HttpExchangeBodyStep
        (exchange.HttpExchangeBodyPending
          (exchange.HttpExchangeAdvance)
          response.body)]
      [stalls : i64 0]
      (while true
        (match step-slot
          [(HttpExchangeBodyData count next-body)
            (return
              (PoolBodyData
                count
                (HttpPooledResponse
                  pool-id
                  origin-index
                  origin-gen
                  origin
                  identity
                  peer
                  created-ms
                  requests-served
                  reused?
                  retried?
                  deadlines
                  overall
                  body-overall-ms
                  io-work
                  next-body)))]
          [(HttpExchangeBodyComplete head completion counts disposition)
            (let
              [done-ms : i64 (cap.transport.now-ms cap.transport.context)]
              [pooled? : bool
                (match disposition
                  [(HttpExchangeReusable conn)
                    (return-connection-internal!
                      pool
                      pool-id
                      origin-index
                      origin-gen
                      created-ms
                      requests-served
                      peer
                      conn
                      done-ms
                      true)]
                  [(HttpExchangeClosed)
                    (record-closed-active! pool pool-id origin-index origin-gen)
                    false])]
              (return (PoolBodyComplete head completion counts pooled?)))]
          [(HttpExchangeBodyFailed err)
            (record-closed-active! pool pool-id origin-index origin-gen)
            (return (PoolBodyFailed (classify-exchange-error (& origin) err)))]
          [(HttpExchangeBodyPending interest next-body)
            (match (& interest)
              [(HttpExchangeOutput)
                (return
                  (PoolBodyData
                    0
                    (HttpPooledResponse
                      pool-id
                      origin-index
                      origin-gen
                      origin
                      identity
                      peer
                      created-ms
                      requests-served
                      reused?
                      retried?
                      deadlines
                      overall
                      body-overall-ms
                      io-work
                      next-body)))]
              [_ unit])
            (let
              [now-ms : i64 (cap.transport.now-ms cap.transport.context)]
              (when
                (< now-ms 0)
                (exchange.exchange-abandon-body next-body)
                (record-closed-active! pool pool-id origin-index origin-gen)
                (return
                  (PoolBodyFailed
                    (PoolTransportError
                      (connector.HttpTransportError
                        (connector.HttpPhaseResponseBody)
                        (connector.ClockUnavailable)
                        origin-key
                        (connector.HttpRetryNotSafe)
                        (connector.HttpDispositionClosed))))))
              (let
                [snap : exchange.HttpExchangeBodySnapshot
                  (exchange.exchange-body-snapshot (& next-body))]
                [consumed : i64 snap.counts.response-body-consumed]
                (if (> consumed prev-consumed)
                  (begin
                    (set! prev-consumed consumed)
                    (set! stalls 0)
                    (set!
                      idle-deadline
                      (connector.phase-deadline-at
                        now-ms
                        deadlines.response-body-idle-ms
                        body-cap)))
                  (when
                    (match (& interest)
                      [(HttpExchangeReadable) true]
                      [_ false])
                    (set! stalls (+ stalls 1))
                    (when
                      (> stalls io-work)
                      (exchange.exchange-abandon-body next-body)
                      (record-closed-active!
                        pool
                        pool-id
                        origin-index
                        origin-gen)
                      (return
                        (PoolBodyFailed
                          (PoolTransportError
                            (connector.HttpTransportError
                              (connector.HttpPhaseResponseBody)
                              (connector.WorkExhausted)
                              origin-key
                              (connector.HttpRetryNotSafe)
                              (connector.HttpDispositionClosed))))))))
                (let
                  [control : exchange.HttpExchangeControl
                    (cond
                      [(cap.canceled) (exchange.HttpExchangeCancel)]
                      [(>= now-ms idle-deadline) (exchange.HttpExchangeTimeout)]
                      [else (exchange.HttpExchangeContinue)])]
                  (exchange.exchange-body-set-limits!
                    (&mut next-body)
                    (net.NetLimits
                      (net.Deadline idle-deadline)
                      cap.canceled
                      io-work))
                  (set!
                    step-slot
                    (exchange.exchange-body-step next-body control output)))))]))
      (exchange.exchange-drop-body-step step-slot))
    (PoolBodyFailed
      (PoolTransportError
        (connector.HttpTransportError
          (connector.HttpPhaseResponseBody)
          (connector.IoFailed)
          origin-key
          (connector.HttpRetryNotSafe)
          (connector.HttpDispositionClosed))))))

;: Collect all body bytes of an `HttpPooledResponse` up to `max-bytes`.
;: Rejects bodies exceeding `max-bytes` by closing the stream and returning `PoolBodyLimitExceeded`.
(define (pool-response-collect!
  [pool : (&mut HttpPool)]
  [response : HttpPooledResponse]
  [max-bytes : i64]
  [cap : query.Capabilities]) : HttpPoolCollectResult
  (let
    [origin-key : String (url.http-origin-key (& response.origin))]
    [reused? : bool response.reused?]
    [retried? : bool response.retried?]
    (when
      (< max-bytes 0)
      (pool-response-abandon! pool response)
      (return
        (PoolCollectErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseConfig)
              (connector.InvalidConfig)
              origin-key
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionClosed))))))
    (let
      [acc : byte_buf.ByteBuf (byte_buf.new)]
      [chunk-cap : i64
        (if (>= max-bytes 16384)
          16384
          (+ max-bytes 1))]
      [scratch : byte_buf.ByteBuf
        (byte_buf.from-array (__tl_make-array u8 chunk-cap))]
      [step : HttpPoolBodyRead (PoolBodyData 0 response)]
      (while true
        (match step
          [(PoolBodyFailed err) (return (PoolCollectErr err))]
          [(PoolBodyComplete head completion counts pooled?)
            (return
              (PoolCollected
                (HttpPooledCollected
                  head
                  acc
                  completion
                  counts
                  reused?
                  retried?
                  pooled?)))]
          [(PoolBodyData count next-resp)
            (when
              (> count 0)
              (when
                (> count (- max-bytes acc.len))
                (pool-response-abandon! pool next-resp)
                (return
                  (PoolCollectErr (PoolBodyLimitExceeded origin-key max-bytes))))
              (for [i (iterator.range 0 count)]
                (set! acc (byte_buf.push acc (byte_buf.ref (& scratch) i)))))
            (let
              [remaining : i64 (- max-bytes acc.len)]
              [read-cap : i64
                (if (>= remaining chunk-cap)
                  chunk-cap
                  (+ remaining 1))]
              (set!
                step
                (pool-response-read!
                  pool
                  next-resp
                  (byte_buf.bytes-mut-slice-view
                    (byte_buf.as-mut-bytes (&mut scratch))
                    0
                    read-cap)
                  cap)))]))
      (drop-pool-body-read step))
    (PoolCollectErr (PoolBodyLimitExceeded origin-key max-bytes))))

;: Wrap a response body in `HttpPooledResponse`, rejecting 407/Proxy-Authenticate fail-closed.
(define (finalize-response-head!
  [pool : (&mut HttpPool)]
  [pool-id : i64]
  [origin-index : i64]
  [origin-gen : i64]
  [origin : url.HttpOrigin]
  [identity : connector.HttpTransportIdentity]
  [peer : net.SocketAddr]
  [created-ms : i64]
  [requests-served : i64]
  [reused? : bool]
  [retried? : bool]
  [deadlines : connector.HttpPhaseDeadlines]
  [overall : net.NetDeadline]
  [io-work : i64]
  [response-body : exchange.HttpExchangeBody]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (let
    [origin-key : String (url.http-origin-key (& origin))]
    (when
      (wire.proxy-response? (exchange.exchange-response-head (& response-body)))
      (exchange.exchange-abandon-body response-body)
      (record-closed-active! pool pool-id origin-index origin-gen)
      (return (PoolResponseErr (ProxyUnsupported origin-key))))
    (let
      [body-started-ms : i64 (cap.transport.now-ms cap.transport.context)]
      (when
        (< body-started-ms 0)
        (exchange.exchange-abandon-body response-body)
        (record-closed-active! pool pool-id origin-index origin-gen)
        (return
          (PoolResponseErr
            (PoolTransportError
              (connector.HttpTransportError
                (connector.HttpPhaseResponseBody)
                (connector.ClockUnavailable)
                origin-key
                (connector.HttpRetryNotSafe)
                (connector.HttpDispositionClosed))))))
      (let
        [body-overall-ms : i64
          (connector.response-body-overall-deadline
            (& deadlines)
            body-started-ms
            overall)]
        (exchange.exchange-body-set-limits!
          (&mut response-body)
          (connector.response-body-step-limits
            (& deadlines)
            body-started-ms
            body-overall-ms
            overall
            cap.canceled
            io-work))
        (PoolResponseOk
          (HttpPooledResponse
            pool-id
            origin-index
            origin-gen
            origin
            identity
            peer
            created-ms
            requests-served
            reused?
            retried?
            deadlines
            overall
            body-overall-ms
            io-work
            response-body))))))

;: Outcome of driving a single head/upload attempt on one leased connection.
(defenum DriveHeadOutcome
  (:must-use)
  (:cleanup drop-drive-head-outcome)
  (DriveHeadResponse exchange.HttpExchangeBody (:owned))
  (DriveHeadExchangeErr exchange.HttpExchangeError)
  (DriveHeadTransportErr connector.HttpTransportError))

;: Sum wire progress counters to detect forward progress between exchange steps.
(define (progress-signature [counts : (& exchange.HttpExchangeCounts)]) : i64
  (+
    (+ counts.request-head-accepted counts.request-body-accepted)
    (+ counts.response-head-consumed counts.request-payload-consumed)))

;: Drive a bodyless or byte-body `HttpExchangePending` across RequestWrite and ResponseHeader
;: phases, retuning `NetLimits` at the exact phase boundary and checking live cancellation.
(define (drive-pending-head!
  [pending : exchange.HttpExchangePending]
  [origin : (& url.HttpOrigin)]
  [deadlines : (& connector.HttpPhaseDeadlines)]
  [overall : net.NetDeadline]
  [io-work : i64]
  [has-body? : bool]
  [body-bytes : (& bytes)]
  [max-input-bytes : i64]
  [cap : query.Capabilities]) : DriveHeadOutcome
  (let
    [origin-key : String (url.http-origin-key origin)]
    [total-len : i64 (byte_buf.bytes-length body-bytes)]
    [empty-trailers : http.HttpHeaders (http.headers-empty)]
    [write-started-ms : i64 (cap.transport.now-ms cap.transport.context)]
    (when
      (< write-started-ms 0)
      (exchange.exchange-abandon-head pending)
      (return
        (DriveHeadTransportErr
          (connector.HttpTransportError
            (connector.HttpPhaseRequestWrite)
            (connector.ClockUnavailable)
            origin-key
            (connector.HttpRetryBeforeRequestBytes)
            (connector.HttpDispositionClosed)))))
    (let
      [write-deadline : i64
        (connector.phase-deadline-at
          write-started-ms
          deadlines.request-write-ms
          overall)]
      [in-response-header? : bool false]
      [header-deadline : i64 write-deadline]
      [stalls : i64 0]
      [last-sig : i64 -1]
      [step : exchange.HttpExchangeHeadStep
        (exchange.HttpExchangeHeadPending
          (exchange.HttpExchangeAdvance)
          pending)]
      (while true
        (match step
          [(HttpExchangeResponse response-body)
            (return (DriveHeadResponse response-body))]
          [(HttpExchangeHeadFailed err) (return (DriveHeadExchangeErr err))]
          [(HttpExchangeInformational _ next)
            (set! stalls 0)
            (set!
              step
              (exchange.HttpExchangeHeadPending
                (exchange.HttpExchangeAdvance)
                next))]
          [(HttpExchangeHeadPending interest next)
            (let
              [now-ms : i64 (cap.transport.now-ms cap.transport.context)]
              [awaiting? : bool
                (exchange.exchange-pending-awaiting-response? (& next))]
              (when
                (and (not in-response-header?) awaiting?)
                (set! in-response-header? true)
                (set! stalls 0)
                (when
                  (< now-ms 0)
                  (exchange.exchange-abandon-head next)
                  (return
                    (DriveHeadTransportErr
                      (connector.HttpTransportError
                        (connector.HttpPhaseResponseHeader)
                        (connector.ClockUnavailable)
                        origin-key
                        (connector.HttpRetryUnknown)
                        (connector.HttpDispositionClosed)))))
                (set!
                  header-deadline
                  (connector.phase-deadline-at
                    now-ms
                    deadlines.response-header-ms
                    overall)))
              (let
                [active-phase : connector.HttpTransportPhase
                  (if in-response-header?
                    (connector.HttpPhaseResponseHeader)
                    (connector.HttpPhaseRequestWrite))]
                [active-deadline : i64
                  (if in-response-header?
                    header-deadline
                    write-deadline)]
                [counts : exchange.HttpExchangeCounts
                  (exchange.exchange-head-counts (& next))]
                [sig : i64 (progress-signature (& counts))]
                (when
                  (< now-ms 0)
                  (exchange.exchange-abandon-head next)
                  (return
                    (DriveHeadTransportErr
                      (connector.HttpTransportError
                        active-phase
                        (connector.ClockUnavailable)
                        origin-key
                        (if (= sig 0)
                          (connector.HttpRetryBeforeRequestBytes)
                          (connector.HttpRetryUnknown))
                        (connector.HttpDispositionClosed)))))
                (if (!= sig last-sig)
                  (begin
                    (set! last-sig sig)
                    (set! stalls 0))
                  (when
                    (match (& interest)
                      [(or (HttpExchangeReadable) (HttpExchangeWritable)
                           (HttpExchangeDuplex))
                        true]
                      [_ false])
                    (set! stalls (+ stalls 1))
                    (when
                      (> stalls io-work)
                      (exchange.exchange-abandon-head next)
                      (return
                        (DriveHeadTransportErr
                          (connector.HttpTransportError
                            active-phase
                            (connector.WorkExhausted)
                            origin-key
                            (if (= sig 0)
                              (connector.HttpRetryBeforeRequestBytes)
                              (connector.HttpRetryUnknown))
                            (connector.HttpDispositionClosed)))))))
                (let
                  [control : exchange.HttpExchangeControl
                    (cond
                      [(cap.canceled) (exchange.HttpExchangeCancel)]
                      [(or
                          (>= now-ms active-deadline)
                          (connector.deadline-expired? now-ms overall))
                        (exchange.HttpExchangeTimeout)]
                      [else (exchange.HttpExchangeContinue)])]
                  (exchange.exchange-pending-set-limits!
                    (&mut next)
                    (net.NetLimits
                      (net.Deadline active-deadline)
                      cap.canceled
                      io-work))
                  (set!
                    step
                    (if (not has-body?)
                      (exchange.exchange-head-step next control)
                      (let
                        [offset : i64 counts.request-payload-consumed]
                        [finish-accepted? : bool
                          (exchange.exchange-upload-finish-accepted? (& next))]
                        (cond
                          [finish-accepted?
                            (exchange.exchange-upload-step
                              next
                              control
                              (exchange.HttpExchangeUploadPoll))]
                          [(< offset total-len)
                            (let
                              [slice-len : i64
                                (math.i64-min
                                  (- total-len offset)
                                  max-input-bytes)]
                              (exchange.exchange-upload-step
                                next
                                control
                                (exchange.HttpExchangeUploadPush
                                  (byte_buf.bytes-slice-view
                                    body-bytes
                                    offset
                                    slice-len))))]
                          [else
                            (exchange.exchange-upload-step
                              next
                              control
                              (exchange.HttpExchangeUploadFinish
                                (& empty-trailers)))])))))))]))
      (exchange.exchange-drop-head-step step))
    (DriveHeadTransportErr
      (connector.HttpTransportError
        (connector.HttpPhaseRequestWrite)
        (connector.IoFailed)
        origin-key
        (connector.HttpRetryUnknown)
        (connector.HttpDispositionClosed)))))

;: Outcome of driving a single `#7342` source-driven head/upload attempt.
(defenum DriveSourceOutcome
  (:must-use)
  (:cleanup drop-drive-source-outcome)
  (DriveSourceResponse
    exchange.HttpExchangeBody
    (:owned)
    exchange.HttpExchangeSourceReport)
  (DriveSourceExchangeErr
    exchange.HttpExchangeError
    exchange.HttpExchangeSourceReport)
  (DriveSourceTransportErr
    connector.HttpTransportError
    exchange.HttpExchangeSourceReport))

;: Empty source report used when a request fails before creating or starting a source.
(define (empty-source-report) : exchange.HttpExchangeSourceReport
  (exchange.HttpExchangeSourceReport
    (source.HttpBodySourceCounts 0 0 0 0)
    (source.HttpBodyAlreadyClosed)))

;: Drive an `HttpExchangeSourcePending` across RequestWrite and ResponseHeader phases,
;: retuning phase `NetLimits` and forwarding live cancellation at every step.
(define (drive-source-head!
  [pending : (exchange.HttpExchangeSourcePending input)]
  [origin : (& url.HttpOrigin)]
  [deadlines : (& connector.HttpPhaseDeadlines)]
  [overall : net.NetDeadline]
  [io-work : i64]
  [cap : query.Capabilities]) : DriveSourceOutcome
  (let
    [origin-key : String (url.http-origin-key origin)]
    [write-started-ms : i64 (cap.transport.now-ms cap.transport.context)]
    (when
      (< write-started-ms 0)
      (let
        [counts : source.HttpBodySourceCounts
          (exchange.exchange-source-counts (& pending))]
        (exchange.exchange-abandon-source pending)
        (return
          (DriveSourceTransportErr
            (connector.HttpTransportError
              (connector.HttpPhaseRequestWrite)
              (connector.ClockUnavailable)
              origin-key
              (connector.HttpRetryBeforeRequestBytes)
              (connector.HttpDispositionClosed))
            (exchange.HttpExchangeSourceReport counts (source.HttpBodyClosed))))))
    (let
      [write-deadline : i64
        (connector.phase-deadline-at
          write-started-ms
          deadlines.request-write-ms
          overall)]
      [in-response-header? : bool false]
      [header-deadline : i64 write-deadline]
      [stalls : i64 0]
      [last-sig : i64 -1]
      [step : (exchange.HttpExchangeSourceStep input)
        (exchange.HttpExchangeSourcePendingStep
          (exchange.HttpExchangeAdvance)
          pending)]
      (while true
        (match step
          [(HttpExchangeSourceResponse response-body report)
            (return (DriveSourceResponse response-body report))]
          [(HttpExchangeSourceFailed err report)
            (return (DriveSourceExchangeErr err report))]
          [(HttpExchangeSourceInformational _ next)
            (set! stalls 0)
            (set!
              step
              (exchange.HttpExchangeSourcePendingStep
                (exchange.HttpExchangeAdvance)
                next))]
          [(HttpExchangeSourcePendingStep interest next)
            (let
              [now-ms : i64 (cap.transport.now-ms cap.transport.context)]
              [awaiting? : bool
                (exchange.exchange-source-awaiting-response? (& next))]
              (when
                (and (not in-response-header?) awaiting?)
                (set! in-response-header? true)
                (set! stalls 0)
                (when
                  (< now-ms 0)
                  (let
                    [scounts : source.HttpBodySourceCounts
                      (exchange.exchange-source-counts (& next))]
                    (exchange.exchange-abandon-source next)
                    (return
                      (DriveSourceTransportErr
                        (connector.HttpTransportError
                          (connector.HttpPhaseResponseHeader)
                          (connector.ClockUnavailable)
                          origin-key
                          (connector.HttpRetryUnknown)
                          (connector.HttpDispositionClosed))
                        (exchange.HttpExchangeSourceReport
                          scounts
                          (source.HttpBodyClosed))))))
                (set!
                  header-deadline
                  (connector.phase-deadline-at
                    now-ms
                    deadlines.response-header-ms
                    overall)))
              (let
                [active-phase : connector.HttpTransportPhase
                  (if in-response-header?
                    (connector.HttpPhaseResponseHeader)
                    (connector.HttpPhaseRequestWrite))]
                [active-deadline : i64
                  (if in-response-header?
                    header-deadline
                    write-deadline)]
                [wcounts : exchange.HttpExchangeCounts
                  (exchange.exchange-source-wire-counts (& next))]
                [scounts : source.HttpBodySourceCounts
                  (exchange.exchange-source-counts (& next))]
                [sig : i64
                  (+
                    (progress-signature (& wcounts))
                    (+ scounts.produced (+ scounts.fills scounts.finalizes)))]
                (when
                  (< now-ms 0)
                  (exchange.exchange-abandon-source next)
                  (return
                    (DriveSourceTransportErr
                      (connector.HttpTransportError
                        active-phase
                        (connector.ClockUnavailable)
                        origin-key
                        (if (= (progress-signature (& wcounts)) 0)
                          (connector.HttpRetryBeforeRequestBytes)
                          (connector.HttpRetryUnknown))
                        (connector.HttpDispositionClosed))
                      (exchange.HttpExchangeSourceReport
                        scounts
                        (source.HttpBodyClosed)))))
                (if (!= sig last-sig)
                  (begin
                    (set! last-sig sig)
                    (set! stalls 0))
                  (when
                    (match (& interest)
                      [(or (HttpExchangeReadable) (HttpExchangeWritable)
                           (HttpExchangeDuplex))
                        true]
                      [_ false])
                    (set! stalls (+ stalls 1))
                    (when
                      (> stalls io-work)
                      (exchange.exchange-abandon-source next)
                      (return
                        (DriveSourceTransportErr
                          (connector.HttpTransportError
                            active-phase
                            (connector.WorkExhausted)
                            origin-key
                            (if (= (progress-signature (& wcounts)) 0)
                              (connector.HttpRetryBeforeRequestBytes)
                              (connector.HttpRetryUnknown))
                            (connector.HttpDispositionClosed))
                          (exchange.HttpExchangeSourceReport
                            scounts
                            (source.HttpBodyClosed)))))))
                (let
                  [canceled? : bool (cap.canceled)]
                  [control : exchange.HttpExchangeControl
                    (cond
                      [canceled? (exchange.HttpExchangeCancel)]
                      [(or
                          (>= now-ms active-deadline)
                          (connector.deadline-expired? now-ms overall))
                        (exchange.HttpExchangeTimeout)]
                      [else (exchange.HttpExchangeContinue)])]
                  (exchange.exchange-source-set-limits!
                    (&mut next)
                    (net.NetLimits
                      (net.Deadline active-deadline)
                      cap.canceled
                      io-work))
                  (set!
                    step
                    (exchange.exchange-source-step-with-cancellation
                      next
                      control
                      (source.body-cancellation canceled?))))))]))
      (exchange.exchange-drop-source-step step))
    (DriveSourceTransportErr
      (connector.HttpTransportError
        (connector.HttpPhaseRequestWrite)
        (connector.IoFailed)
        origin-key
        (connector.HttpRetryUnknown)
        (connector.HttpDispositionClosed))
      (empty-source-report))))

;: Internal driver executing a bodyless or replayable byte-body request with at
;: most one transparent stale-connection retry onto a fresh connection.
(define (execute-simple-request!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [dial-target : (& (PoolDialTarget o t))]
  [dial-config : connector.HttpConnectorConfig]
  [method : (& http.HttpMethod)]
  [req-target : (& http.HttpRequestTarget)]
  [headers : (& http.HttpHeaders)]
  [has-body? : bool]
  [body-bytes : (& bytes)]
  [intent : (& http.HttpRequestBodyIntent)]
  [upload-limits : (& encode.HttpRequestBodyLimits)]
  [trailer-policy : (& trailer_policy.HttpTrailerPolicy)]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (let
    [check : (Tuple bool HttpPoolError)
      (validate-dial-target
        dial-target
        (& dial-config)
        (connector.tls-session-mode (& pool.tls)))]
    (unless (tuple-ref check 0) (return (PoolResponseErr (tuple-ref check 1)))))
  (let
    [origin
      (match dial-target
        [(PoolDialOrigin o) o]
        [(PoolDialUrl o _) o]
        [(PoolDialRedirect plan) (& plan.origin)]
        [(PoolDialAuth o _) o])]
    [origin-key : String (url.http-origin-key origin)]
    [started-ms : i64 (cap.transport.now-ms cap.transport.context)]
    (when
      (cap.canceled)
      (return
        (PoolResponseErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseDns)
              (connector.Canceled)
              origin-key
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionNotOpened))))))
    (when
      (< started-ms 0)
      (return
        (PoolResponseErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseDns)
              (connector.ClockUnavailable)
              origin-key
              (connector.HttpRetryBeforeRequestBytes)
              (connector.HttpDispositionNotOpened))))))
    (let
      [overall : net.NetDeadline
        (connector.resolve-overall-deadline
          (& dial-config.deadlines)
          started-ms)]
      (when
        (connector.deadline-expired? started-ms overall)
        (return
          (PoolResponseErr
            (PoolTransportError
              (connector.HttpTransportError
                (connector.HttpPhaseDns)
                (connector.TimedOut)
                origin-key
                (connector.HttpRetryBeforeRequestBytes)
                (connector.HttpDispositionNotOpened))))))
      (let
        [attempt : i64 0]
        [anchored-config : connector.HttpConnectorConfig
          (connector-config-with-overall (& dial-config) overall)]
        (while (< attempt 2)
          (let
            [force-fresh? : bool (> attempt 0)]
            [checkout : HttpPoolCheckoutResult
              (checkout-internal!
                pool
                state
                dial-target
                (copy-connector-config (& anchored-config))
                cap
                force-fresh?)]
            (match checkout
              [(HttpPoolCheckoutErr err) (return (PoolResponseErr err))]
              [(HttpPoolLeased lease)
                (let
                  [pool-id : i64 lease.pool-id]
                  [origin-index : i64 lease.origin-index]
                  [origin-gen : i64 lease.origin-gen]
                  [lease-origin : url.HttpOrigin lease.origin]
                  [lease-identity : connector.HttpTransportIdentity
                    lease.identity]
                  [lease-peer : net.SocketAddr lease.peer]
                  [lease-created-ms : i64 lease.created-ms]
                  [lease-requests : i64 lease.requests-served]
                  [lease-reused? : bool lease.reused?]
                  [start-result : exchange.HttpExchangeStart
                    (dial-start
                      lease.connection
                      (dial-prepare
                        dial-target
                        method
                        req-target
                        headers
                        (& pool.config.exchange)
                        trailer-policy
                        (if has-body?
                          (upload-mode intent upload-limits)
                          (exchange.ExchangeBodyless))))]
                  (match start-result
                    [(HttpExchangeRejected reason returned-conn)
                      (let
                        [now-ms : i64
                          (cap.transport.now-ms cap.transport.context)]
                        [_kept? : bool
                          (return-connection-internal!
                            pool
                            pool-id
                            origin-index
                            origin-gen
                            lease-created-ms
                            lease-requests
                            lease-peer
                            returned-conn
                            now-ms
                            false)]
                        (return
                          (PoolResponseErr
                            (PoolExchangeRejected reason origin-key))))]
                    [(HttpExchangeStarted pending)
                      (let
                        [outcome : DriveHeadOutcome
                          (drive-pending-head!
                            pending
                            (& lease-origin)
                            (& anchored-config.deadlines)
                            overall
                            anchored-config.io-work
                            has-body?
                            body-bytes
                            upload-limits.max-input-bytes
                            cap)]
                        (match outcome
                          [(DriveHeadResponse response-body)
                            (return
                              (finalize-response-head!
                                pool
                                pool-id
                                origin-index
                                origin-gen
                                lease-origin
                                lease-identity
                                lease-peer
                                lease-created-ms
                                lease-requests
                                lease-reused?
                                (> attempt 0)
                                (copy-phase-deadlines
                                  (& anchored-config.deadlines))
                                overall
                                anchored-config.io-work
                                response-body
                                cap))]
                          [(DriveHeadTransportErr err)
                            (record-closed-active!
                              pool
                              pool-id
                              origin-index
                              origin-gen)
                            (return (PoolResponseErr (PoolTransportError err)))]
                          [(DriveHeadExchangeErr err)
                            (record-closed-active!
                              pool
                              pool-id
                              origin-index
                              origin-gen)
                            (let
                              [retry-now : i64
                                (cap.transport.now-ms cap.transport.context)]
                              (if (and
                                (= attempt 0)
                                lease-reused?
                                (stale-retryable-error? (& err))
                                (not (cap.canceled))
                                (>= retry-now 0)
                                (not
                                  (connector.deadline-expired?
                                    retry-now
                                    overall)))
                                (begin
                                  (set!
                                    pool.stats.stale-retries
                                    (+ pool.stats.stale-retries 1))
                                  (set! attempt 1))
                                (return
                                  (PoolResponseErr
                                    (classify-exchange-error
                                      (& lease-origin)
                                      err)))))]))]))])))
        (PoolResponseErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseRequestWrite)
              (connector.IoFailed)
              origin-key
              (connector.HttpRetryUnknown)
              (connector.HttpDispositionClosed))))))))

;: Execute a bodyless HTTP/1.1 request to `destination` through `pool`.
;: Replayable (`NoBody`): performs at most one transparent stale-connection retry
;: onto a fresh connection if a reused socket fails before any wire byte is observed.
;: `headers` must carry a `Host` equal to the URL authority, else
;: `HttpExchangeInvalidAuthority`.
(define (pool-request!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [method : http.HttpMethod]
  [destination : (& d url.HttpUrl)]
  [headers : http.HttpHeaders]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (let
    [origin : url.HttpOrigin (url.http-url-origin destination)]
    [target : http.HttpRequestTarget
      (http.HttpRequestTarget
        (byte_buf.from-string (url.http-url-request-target destination)))]
    [empty-buf : byte_buf.ByteBuf (byte_buf.new)]
    [no-body : http.HttpRequestBodyIntent (http.HttpRequestBodyNone)]
    [upload-limits : encode.HttpRequestBodyLimits
      (encode.default-request-body-limits)]
    [dial : (PoolDialTarget origin d) (PoolDialUrl (& origin) destination)]
    (execute-simple-request!
      pool
      state
      (& dial)
      (copy-connector-config (& pool.config.connector))
      (& method)
      (& target)
      (& headers)
      false
      (byte_buf.as-bytes (& empty-buf))
      (& no-body)
      (& upload-limits)
      (& trailer-policy)
      cap)))

;: Execute a bodyless HTTP/1.1 request under an explicit connector configuration.
;: `headers` must carry a `Host` equal to the URL authority, else
;: `HttpExchangeInvalidAuthority`.
(define (pool-request-with-config!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [method : http.HttpMethod]
  [destination : (& d url.HttpUrl)]
  [headers : http.HttpHeaders]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [dial-config : connector.HttpConnectorConfig]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (let
    [origin : url.HttpOrigin (url.http-url-origin destination)]
    [target : http.HttpRequestTarget
      (http.HttpRequestTarget
        (byte_buf.from-string (url.http-url-request-target destination)))]
    [empty-buf : byte_buf.ByteBuf (byte_buf.new)]
    [no-body : http.HttpRequestBodyIntent (http.HttpRequestBodyNone)]
    [upload-limits : encode.HttpRequestBodyLimits
      (encode.default-request-body-limits)]
    [dial : (PoolDialTarget origin d) (PoolDialUrl (& origin) destination)]
    (execute-simple-request!
      pool
      state
      (& dial)
      dial-config
      (& method)
      (& target)
      (& headers)
      false
      (byte_buf.as-bytes (& empty-buf))
      (& no-body)
      (& upload-limits)
      (& trailer-policy)
      cap)))

;: Execute an HTTP/1.1 request with a replayable immutable byte body using either
;: fixed `Content-Length` (`chunked? = false`) or HTTP/1.1 `Transfer-Encoding: chunked`.
;: `headers` must carry a `Host` equal to the URL authority, else
;: `HttpExchangeInvalidAuthority`.
(define (pool-request-bytes!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [method : http.HttpMethod]
  [destination : (& d url.HttpUrl)]
  [headers : http.HttpHeaders]
  [body-bytes : (& bytes)]
  [chunked? : bool]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (let
    [origin : url.HttpOrigin (url.http-url-origin destination)]
    [target : http.HttpRequestTarget
      (http.HttpRequestTarget
        (byte_buf.from-string (url.http-url-request-target destination)))]
    [intent : http.HttpRequestBodyIntent
      (if chunked?
        (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
        (http.HttpRequestBodyFixed (byte_buf.bytes-length body-bytes)))]
    [dial : (PoolDialTarget origin d) (PoolDialUrl (& origin) destination)]
    (execute-simple-request!
      pool
      state
      (& dial)
      (copy-connector-config (& pool.config.connector))
      (& method)
      (& target)
      (& headers)
      true
      body-bytes
      (& intent)
      (& upload-limits)
      (& trailer-policy)
      cap)))

;: Replayable `POST` helper with immutable byte body (fixed or chunked).
(define (pool-post-bytes!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [destination : (& url.HttpUrl)]
  [headers : http.HttpHeaders]
  [body-bytes : (& bytes)]
  [chunked? : bool]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (pool-request-bytes!
    pool
    state
    (http.HttpMethod (byte_buf.from-string "POST"))
    destination
    headers
    body-bytes
    chunked?
    upload-limits
    trailer-policy
    cap))

;: Replayable `PUT` helper with immutable byte body (fixed or chunked).
(define (pool-put-bytes!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [destination : (& url.HttpUrl)]
  [headers : http.HttpHeaders]
  [body-bytes : (& bytes)]
  [chunked? : bool]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (pool-request-bytes!
    pool
    state
    (http.HttpMethod (byte_buf.from-string "PUT"))
    destination
    headers
    body-bytes
    chunked?
    upload-limits
    trailer-policy
    cap))

;: Execute an approved `#7183` `HttpRedirectExchange` plan (body-drop or zero-length).
;: Tampered or unapproved plans fail closed with `UnapprovedTarget` before any I/O.
(define (pool-request-redirect!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [plan : (& p redirect.HttpRedirectExchange)]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [cap : query.Capabilities]) : HttpPoolRequestResult
  (unless
    (connector.redirect-plan-origin-valid? plan)
    (let
      [origin : url.HttpOrigin (url.http-url-origin (& plan.request.url))]
      (return
        (PoolResponseErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhasePolicy)
              (connector.UnapprovedTarget)
              (url.http-origin-key (& origin))
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionNotOpened)))))))
  (let
    [origin-key : String (url.http-origin-key (& plan.origin))]
    [empty-buf : byte_buf.ByteBuf (byte_buf.new)]
    [upload-limits : encode.HttpRequestBodyLimits
      (encode.default-request-body-limits)]
    [dial : (PoolDialTarget p p) (PoolDialRedirect plan)]
    (match (& plan.body-action)
      [(or (HttpRedirectBodyNone) (HttpRedirectBodyDrop))
        (let
          [no-body : http.HttpRequestBodyIntent (http.HttpRequestBodyNone)]
          (execute-simple-request!
            pool
            state
            (& dial)
            (copy-connector-config (& pool.config.connector))
            (& plan.request.method)
            (& plan.target)
            (redirect.redirect-request-headers (& plan.request))
            false
            (byte_buf.as-bytes (& empty-buf))
            (& no-body)
            (& upload-limits)
            (& trailer-policy)
            cap))]
      [(HttpRedirectBodyEmptyFixed)
        (let
          [zero-body : http.HttpRequestBodyIntent (http.HttpRequestBodyFixed 0)]
          (execute-simple-request!
            pool
            state
            (& dial)
            (copy-connector-config (& pool.config.connector))
            (& plan.request.method)
            (& plan.target)
            (redirect.redirect-request-headers (& plan.request))
            true
            (byte_buf.as-bytes (& empty-buf))
            (& zero-body)
            (& upload-limits)
            (& trailer-policy)
            cap))]
      [(HttpRedirectBodyReplay _)
        (PoolResponseErr
          (PoolExchangeRejected (exchange.HttpExchangeInvalidSource) origin-key))])))

;: The overall deadline of a request that starts now, or the secret-free
;: reason it cannot start: cancellation, an unavailable clock or expiry.
(defenum RequestStart
  (:must-use)
  (RequestStartAt net.NetDeadline)
  (RequestStartFailed HttpPoolError))

;: Check cancellation and the clock, then anchor the overall deadline.
(define (request-start
  [deadlines : (& connector.HttpPhaseDeadlines)]
  [origin-key : String]
  [cap : query.Capabilities]) : RequestStart
  (when
    (cap.canceled)
    (return
      (RequestStartFailed
        (PoolTransportError
          (connector.HttpTransportError
            (connector.HttpPhaseDns)
            (connector.Canceled)
            origin-key
            (connector.HttpRetryNotSafe)
            (connector.HttpDispositionNotOpened))))))
  (let
    [started-ms : i64 (cap.transport.now-ms cap.transport.context)]
    (when
      (< started-ms 0)
      (return
        (RequestStartFailed
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseDns)
              (connector.ClockUnavailable)
              origin-key
              (connector.HttpRetryBeforeRequestBytes)
              (connector.HttpDispositionNotOpened))))))
    (let
      [overall : net.NetDeadline
        (connector.resolve-overall-deadline deadlines started-ms)]
      (if (connector.deadline-expired? started-ms overall)
        (RequestStartFailed
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseDns)
              (connector.TimedOut)
              origin-key
              (connector.HttpRetryBeforeRequestBytes)
              (connector.HttpDispositionNotOpened))))
        (RequestStartAt overall)))))

;: Hand the unread body of a 401 to origin authentication, which parses its
;: challenges and abandons it, closing the connection. The pool counts the
;: connection closed here, once.
(define (pool-response-into-challenge!
  [pool : (&mut HttpPool)]
  [response : HttpPooledResponse]) : exchange.HttpExchangeBody
  (record-closed-active!
    pool
    response.pool-id
    response.origin-index
    response.origin-gen)
  response.body)

;: The request body of an origin-auth retry: none, or the replay factory
;: that makes a fresh producer for it. The factory is handed back.
(defenum PoolAuthBody
  (:lifetimes input)
  (:cleanup drop-pool-auth-body)
  (PoolAuthNoBody)
  (PoolAuthReplay (source.HttpBodyFactory input) (:owned)))

;: A response to an authenticated retry, a pool, transport or producer
;: failure, or the redacted reason the authenticated send stopped. Each
;: carries the retry's body owner back.
(defenum HttpPoolAuthResult
  (:lifetimes input)
  (:cleanup drop-pool-auth-result)
  (:must-use)
  (PoolAuthResponse HttpPooledResponse (:owned) (PoolAuthBody input) (:owned))
  (PoolAuthFailed HttpPoolError (PoolAuthBody input) (:owned))
  (PoolAuthStopped wire.AuthFailure (PoolAuthBody input) (:owned)))

;: Wipe an unsent frame and report a failure before any credential byte left.
(define (auth-frame-failed
  [frame : wire.AuthFrame]
  [failure : HttpPoolError]
  [body : (PoolAuthBody input)]) : (HttpPoolAuthResult input)
  (wire.wipe-frame frame)
  (PoolAuthFailed failure body))

;: How one authenticated exchange ended.
(defenum AuthSend
  (:must-use)
  (:cleanup drop-auth-send)
  (AuthSendResponse exchange.HttpExchangeBody (:owned))
  (AuthSendFailed HttpPoolError)
  (AuthSendStopped wire.AuthFailure))

;: The end of an authenticated exchange and the body owner it hands back.
(defstruct AuthSent
  (:lifetimes input)
  (:cleanup drop-auth-sent)
  (outcome AuthSend (:owned))
  (body (PoolAuthBody input) (:owned)))

;: Write the frame on the attested transport, preceded for a body by a
;: fresh producer from the replay factory that the upload then drives.
(define (send-auth-body!
  [session : (&mut oauth.AuthSession)]
  [frame : wire.AuthFrame]
  [transport : wire.AuthTransport]
  [body : (PoolAuthBody input)]
  [control : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [origin : (& url.HttpOrigin)]) : (AuthSent input)
  (match body
    [(PoolAuthNoBody)
      (AuthSent
        (match (oauth.send-on-transport session frame transport control)
          [(RoundResponse response-body) (AuthSendResponse response-body)]
          [(RoundFailed reason) (AuthSendStopped reason)])
        (PoolAuthNoBody))]
    [(PoolAuthReplay factory)
      (let
        [token (source.body-factory-token (& factory))]
        (match (source.body-factory-create
          factory
          token
          (source.body-cancellation false))
          [(HttpBodyCreateFailed retained failure)
            (wire.wipe-frame frame)
            (wire.close-transport transport)
            (AuthSent
              (AuthSendFailed
                (PoolBodyFactoryError failure (url.http-origin-key origin)))
              (PoolAuthReplay retained))]
          [(HttpBodyCreated retained attempt)
            (AuthSent
              (match (oauth.send-source-on-transport
                session
                frame
                transport
                attempt
                control)
                [(SourceResponse response-body _)
                  (AuthSendResponse response-body)]
                [(SourceRejected reason _)
                  (AuthSendFailed
                    (PoolExchangeRejected reason (url.http-origin-key origin)))]
                [(SourceUploadFailed error _)
                  (AuthSendFailed (classify-exchange-error origin error))]
                [(SourceOpenFailed reason _) (AuthSendStopped reason)]
                [(SourceInterrupted reason _) (AuthSendStopped reason)]
                [(SourceFailed reason) (AuthSendStopped reason)])
              (PoolAuthReplay retained))]))]))

;: Send one `#7339` origin-auth retry built for `origin` and the origin-form
;: `target`. A credential is never replayed, so the frame goes on a freshly
;: dialed connection and no stale retry applies. The connection's destination
;: is attested from its transport identity, the frame is written through its
;: own TCP or TLS stream under the session's step budget and the request-write
;: plus response-head deadline, and the response is pooled like any other.
;: A body is uploaded from a fresh producer of its replay factory. A malformed
;: target fails with `UnapprovedTarget` before any I/O.
(define (pool-request-auth-frame!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [session : (&mut oauth.AuthSession)]
  [origin : (& o url.HttpOrigin)]
  [target : (& t bytes)]
  [frame : wire.AuthFrame]
  [body : (PoolAuthBody input)]
  [cap : query.Capabilities]) : (HttpPoolAuthResult input)
  (let
    [origin-key : String (url.http-origin-key origin)]
    (unless
      (connector.origin-form-target-valid? target)
      (return
        (auth-frame-failed
          frame
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhasePolicy)
              (connector.UnapprovedTarget)
              origin-key
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionNotOpened)))
          body)))
    (let
      [dial-config : connector.HttpConnectorConfig
        (copy-connector-config (& pool.config.connector))]
      [overall : net.NetDeadline
        (match (request-start
          (& dial-config.deadlines)
          (string.copy origin-key)
          cap)
          [(RequestStartAt deadline) deadline]
          [(RequestStartFailed failure)
            (return (auth-frame-failed frame failure body))])]
      [anchored-config : connector.HttpConnectorConfig
        (connector-config-with-overall (& dial-config) overall)]
      [dial : (PoolDialTarget o t) (PoolDialAuth origin target)]
      (match (checkout-internal!
        pool
        state
        (& dial)
        (copy-connector-config (& anchored-config))
        cap
        true)
        [(HttpPoolCheckoutErr failure) (auth-frame-failed frame failure body)]
        [(HttpPoolLeased lease)
          (let
            [pool-id : i64 lease.pool-id]
            [origin-index : i64 lease.origin-index]
            [origin-gen : i64 lease.origin-gen]
            [destination : String
              (connector.transport-destination-key (& lease.identity) target)]
            [now-ms : i64 (cap.transport.now-ms cap.transport.context)]
            [deadline : i64
              (connector.phase-deadline-at
                now-ms
                (+
                  anchored-config.deadlines.request-write-ms
                  anchored-config.deadlines.response-header-ms)
                overall)]
            [canceled cap.canceled]
            [clock cap.transport.now-ms]
            [context : i64 cap.transport.context]
            [control
              (lambda ([_interest : exchange.HttpExchangeInterest]) : exchange.HttpExchangeControl
                (let
                  [now : i64 (clock context)]
                  (cond
                    [(canceled) (exchange.HttpExchangeCancel)]
                    [(or (< now 0) (>= now deadline))
                      (exchange.HttpExchangeTimeout)]
                    [else (exchange.HttpExchangeContinue)])))]
            (lease-set-limits!
              (&mut lease)
              (net.NetLimits
                (net.Deadline deadline)
                cap.canceled
                anchored-config.io-work))
            (let
              [sent
                (send-auth-body!
                  session
                  frame
                  (wire.bind-connection destination lease.connection)
                  body
                  control
                  (& lease.origin))]
              [outcome sent.outcome]
              [back sent.body]
              (match outcome
                [(AuthSendStopped reason)
                  (record-closed-active! pool pool-id origin-index origin-gen)
                  (PoolAuthStopped reason back)]
                [(AuthSendFailed failure)
                  (record-closed-active! pool pool-id origin-index origin-gen)
                  (PoolAuthFailed failure back)]
                [(AuthSendResponse response-body)
                  (match (finalize-response-head!
                    pool
                    pool-id
                    origin-index
                    origin-gen
                    lease.origin
                    lease.identity
                    lease.peer
                    lease.created-ms
                    lease.requests-served
                    false
                    false
                    (copy-phase-deadlines (& anchored-config.deadlines))
                    overall
                    anchored-config.io-work
                    response-body
                    cap)
                    [(PoolResponseOk response) (PoolAuthResponse response back)]
                    [(PoolResponseErr failure) (PoolAuthFailed failure back)])])))]))))

;: Retire an unadmitted source attempt and wrap its counters/close status.
(define (retire-source-attempt [attempt : (source.HttpBodySource input)]) : exchange.HttpExchangeSourceReport
  (let
    [close-res : source.HttpBodyClose
      (source.poison-body-source! (&mut attempt))]
    [counts : source.HttpBodySourceCounts (source.source-counts (& attempt))]
    (source.cleanup-body-source attempt)
    (exchange.HttpExchangeSourceReport counts close-res)))

;: Execute a `#7342` `HttpBodySource` request through `pool`.
;: `HttpBodyOneShot` NEVER retries; only `HttpBodyNoBody` / `HttpBodyTrivialZero`
;: can retry once onto a fresh connection if a reused socket fails before any byte.
;: `headers` must carry a `Host` equal to the URL authority, else
;: `HttpExchangeInvalidAuthority`.
(define (pool-request-source!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [method : http.HttpMethod]
  [destination : (& d url.HttpUrl)]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [attempt : (source.HttpBodySource input)]
  [capability : (& (source.HttpBodyCapability cap-life))]
  [cap : query.Capabilities]) : HttpPoolSourceResult
  (let
    [origin : url.HttpOrigin (url.http-url-origin destination)]
    [origin-key : String (url.http-origin-key (& origin))]
    [dial-config : connector.HttpConnectorConfig
      (copy-connector-config (& pool.config.connector))]
    [dial-init : (PoolDialTarget origin d) (PoolDialUrl (& origin) destination)]
    [check : (Tuple bool HttpPoolError)
      (validate-dial-target
        (& dial-init)
        (& dial-config)
        (connector.tls-session-mode (& pool.tls)))]
    (unless
      (tuple-ref check 0)
      (return
        (PoolSourceResponseErr
          (tuple-ref check 1)
          (retire-source-attempt attempt))))
    (unless
      (let
        [attempt-desc (source.source-descriptor (& attempt))]
        [attempt-origin : source.HttpBodyAttemptOrigin
          (source.body-source-origin (& attempt))]
        (source-matches-capability-and-intent?
          (& attempt-desc)
          attempt-origin
          (& intent)
          capability))
      (return
        (PoolSourceResponseErr
          (PoolExchangeRejected (exchange.HttpExchangeInvalidSource) origin-key)
          (retire-source-attempt attempt))))
    (when
      (cap.canceled)
      (return
        (PoolSourceResponseErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseDns)
              (connector.Canceled)
              origin-key
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionNotOpened)))
          (retire-source-attempt attempt))))
    (let
      [started-ms : i64 (cap.transport.now-ms cap.transport.context)]
      (when
        (< started-ms 0)
        (return
          (PoolSourceResponseErr
            (PoolTransportError
              (connector.HttpTransportError
                (connector.HttpPhaseDns)
                (connector.ClockUnavailable)
                origin-key
                (connector.HttpRetryBeforeRequestBytes)
                (connector.HttpDispositionNotOpened)))
            (retire-source-attempt attempt))))
      (let
        [overall : net.NetDeadline
          (connector.resolve-overall-deadline
            (& dial-config.deadlines)
            started-ms)]
        (when
          (connector.deadline-expired? started-ms overall)
          (return
            (PoolSourceResponseErr
              (PoolTransportError
                (connector.HttpTransportError
                  (connector.HttpPhaseDns)
                  (connector.TimedOut)
                  origin-key
                  (connector.HttpRetryBeforeRequestBytes)
                  (connector.HttpDispositionNotOpened)))
              (retire-source-attempt attempt))))
        (let
          [anchored-config : connector.HttpConnectorConfig
            (connector-config-with-overall (& dial-config) overall)]
          [req-target : http.HttpRequestTarget
            (http.HttpRequestTarget
              (byte_buf.from-string (url.http-url-request-target destination)))]
          [trivial-replayable? : bool
            (match capability
              [(HttpBodyNoBody)
                (match (& intent)
                  [(HttpRequestBodyNone) true]
                  [_ false])]
              [(HttpBodyTrivialZero)
                (match (& intent)
                  [(HttpRequestBodyFixed 0) true]
                  [_ false])]
              [_ false])]
          [dial : (PoolDialTarget origin d)
            (PoolDialUrl (& origin) destination)]
          [checkout : HttpPoolCheckoutResult
            (checkout-internal!
              pool
              state
              (& dial)
              (copy-connector-config (& anchored-config))
              cap
              false)]
          (match checkout
            [(HttpPoolCheckoutErr err)
              (PoolSourceResponseErr err (retire-source-attempt attempt))]
            [(HttpPoolLeased lease)
              (let
                [pool-id : i64 lease.pool-id]
                [origin-index : i64 lease.origin-index]
                [origin-gen : i64 lease.origin-gen]
                [lease-origin : url.HttpOrigin lease.origin]
                [lease-identity : connector.HttpTransportIdentity
                  lease.identity]
                [lease-peer : net.SocketAddr lease.peer]
                [lease-created-ms : i64 lease.created-ms]
                [lease-requests : i64 lease.requests-served]
                [lease-reused? : bool lease.reused?]
                [start-res : (exchange.HttpExchangeSourceStart input)
                  (dial-start-source
                    lease.connection
                    (dial-prepare
                      (& dial)
                      (& method)
                      (& req-target)
                      (& headers)
                      (& pool.config.exchange)
                      (& trailer-policy)
                      (upload-mode (& intent) (& upload-limits)))
                    attempt)]
                (match start-res
                  [(HttpExchangeSourceRejected reason report returned-conn)
                    (let
                      [now-ms : i64
                        (cap.transport.now-ms cap.transport.context)]
                      [_kept? : bool
                        (return-connection-internal!
                          pool
                          pool-id
                          origin-index
                          origin-gen
                          lease-created-ms
                          lease-requests
                          lease-peer
                          returned-conn
                          now-ms
                          false)]
                      (PoolSourceResponseErr
                        (PoolExchangeRejected reason origin-key)
                        report))]
                  [(HttpExchangeSourceStarted pending)
                    (let
                      [outcome : DriveSourceOutcome
                        (drive-source-head!
                          pending
                          (& lease-origin)
                          (& anchored-config.deadlines)
                          overall
                          anchored-config.io-work
                          cap)]
                      (match outcome
                        [(DriveSourceResponse response-body report)
                          (match (finalize-response-head!
                            pool
                            pool-id
                            origin-index
                            origin-gen
                            lease-origin
                            lease-identity
                            lease-peer
                            lease-created-ms
                            lease-requests
                            lease-reused?
                            false
                            (copy-phase-deadlines (& anchored-config.deadlines))
                            overall
                            anchored-config.io-work
                            response-body
                            cap)
                            [(PoolResponseOk resp)
                              (PoolSourceResponseOk resp report)]
                            [(PoolResponseErr err)
                              (PoolSourceResponseErr err report)])]
                        [(DriveSourceTransportErr err report)
                          (record-closed-active!
                            pool
                            pool-id
                            origin-index
                            origin-gen)
                          (PoolSourceResponseErr
                            (PoolTransportError err)
                            report)]
                        [(DriveSourceExchangeErr err report)
                          (record-closed-active!
                            pool
                            pool-id
                            origin-index
                            origin-gen)
                          (let
                            [retry-now : i64
                              (cap.transport.now-ms cap.transport.context)]
                            (if (and
                              lease-reused?
                              trivial-replayable?
                              (stale-retryable-error? (& err))
                              (not (cap.canceled))
                              (>= retry-now 0)
                              (not
                                (connector.deadline-expired? retry-now overall)))
                              ;; Trivial zero-length / no-body replay on a fresh connection.
                              (begin
                                (set!
                                  pool.stats.stale-retries
                                  (+ pool.stats.stale-retries 1))
                                (let
                                  [retry-checkout : HttpPoolCheckoutResult
                                    (checkout-internal!
                                      pool
                                      state
                                      (& dial)
                                      (copy-connector-config
                                        (& anchored-config))
                                      cap
                                      true)]
                                  (match retry-checkout
                                    [(HttpPoolCheckoutErr cerr)
                                      (PoolSourceResponseErr cerr report)]
                                    [(HttpPoolLeased rlease)
                                      (let
                                        [r-pool-id : i64 rlease.pool-id]
                                        [r-origin-index : i64
                                          rlease.origin-index]
                                        [r-origin-gen : i64 rlease.origin-gen]
                                        [r-origin : url.HttpOrigin
                                          rlease.origin]
                                        [r-identity : connector.HttpTransportIdentity
                                          rlease.identity]
                                        [r-peer : net.SocketAddr rlease.peer]
                                        [r-created-ms : i64 rlease.created-ms]
                                        [r-requests : i64
                                          rlease.requests-served]
                                        [empty-buf : byte_buf.ByteBuf
                                          (byte_buf.new)]
                                        [has-fixed-zero? : bool
                                          (match (& intent)
                                            [(HttpRequestBodyFixed 0) true]
                                            [_ false])]
                                        [rstart : exchange.HttpExchangeStart
                                          (dial-start
                                            rlease.connection
                                            (dial-prepare
                                              (& dial)
                                              (& method)
                                              (& req-target)
                                              (& headers)
                                              (& pool.config.exchange)
                                              (& trailer-policy)
                                              (if has-fixed-zero?
                                                (upload-mode
                                                  (& intent)
                                                  (& upload-limits))
                                                (exchange.ExchangeBodyless))))]
                                        (match rstart
                                          [(HttpExchangeRejected rreason rconn)
                                            (let
                                              [rnow : i64
                                                (cap.transport.now-ms
                                                  cap.transport.context)]
                                              [_kept : bool
                                                (return-connection-internal!
                                                  pool
                                                  r-pool-id
                                                  r-origin-index
                                                  r-origin-gen
                                                  r-created-ms
                                                  r-requests
                                                  r-peer
                                                  rconn
                                                  rnow
                                                  false)]
                                              (PoolSourceResponseErr
                                                (PoolExchangeRejected
                                                  rreason
                                                  origin-key)
                                                report))]
                                          [(HttpExchangeStarted rpending)
                                            (match (drive-pending-head!
                                              rpending
                                              (& r-origin)
                                              (& anchored-config.deadlines)
                                              overall
                                              anchored-config.io-work
                                              has-fixed-zero?
                                              (byte_buf.as-bytes (& empty-buf))
                                              upload-limits.max-input-bytes
                                              cap)
                                              [(DriveHeadResponse rbody)
                                                (match (finalize-response-head!
                                                  pool
                                                  r-pool-id
                                                  r-origin-index
                                                  r-origin-gen
                                                  r-origin
                                                  r-identity
                                                  r-peer
                                                  r-created-ms
                                                  r-requests
                                                  false
                                                  true
                                                  (copy-phase-deadlines
                                                    (&
                                                      anchored-config.deadlines))
                                                  overall
                                                  anchored-config.io-work
                                                  rbody
                                                  cap)
                                                  [(PoolResponseOk rresp)
                                                    (PoolSourceResponseOk
                                                      rresp
                                                      report)]
                                                  [(PoolResponseErr rerr)
                                                    (PoolSourceResponseErr
                                                      rerr
                                                      report)])]
                                              [(DriveHeadTransportErr rterr)
                                                (record-closed-active!
                                                  pool
                                                  r-pool-id
                                                  r-origin-index
                                                  r-origin-gen)
                                                (PoolSourceResponseErr
                                                  (PoolTransportError rterr)
                                                  report)]
                                              [(DriveHeadExchangeErr reerr)
                                                (record-closed-active!
                                                  pool
                                                  r-pool-id
                                                  r-origin-index
                                                  r-origin-gen)
                                                (PoolSourceResponseErr
                                                  (classify-exchange-error
                                                    (& r-origin)
                                                    reerr)
                                                  report)])]))])))
                              (PoolSourceResponseErr
                                (classify-exchange-error (& lease-origin) err)
                                report)))]))]))]))))))

;: Internal helper executing a `#7342` `HttpBodyFactory` request against a dial target.
(define (execute-factory-request!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [dial-target : (& (PoolDialTarget o t))]
  [dial-config : connector.HttpConnectorConfig]
  [method : (& http.HttpMethod)]
  [req-target : (& http.HttpRequestTarget)]
  [headers : (& http.HttpHeaders)]
  [intent : (& http.HttpRequestBodyIntent)]
  [upload-limits : (& encode.HttpRequestBodyLimits)]
  [trailer-policy : (& trailer_policy.HttpTrailerPolicy)]
  [factory : (source.HttpBodyFactory input)]
  [capability : (& (source.HttpBodyCapability cap-life))]
  [cap : query.Capabilities]) : (HttpPoolFactoryResult input)
  (let
    [check : (Tuple bool HttpPoolError)
      (validate-dial-target
        dial-target
        (& dial-config)
        (connector.tls-session-mode (& pool.tls)))]
    (unless
      (tuple-ref check 0)
      (return
        (PoolFactoryResponseErr
          (tuple-ref check 1)
          factory
          (empty-source-report)))))
  (let
    [origin
      (match dial-target
        [(PoolDialOrigin o) o]
        [(PoolDialUrl o _) o]
        [(PoolDialRedirect plan) (& plan.origin)]
        [(PoolDialAuth o _) o])]
    [origin-key : String (url.http-origin-key origin)]
    (unless
      (source.body-factory-matches-capability? (& factory) capability)
      (return
        (PoolFactoryResponseErr
          (PoolBodyFactoryError (source.HttpBodyFactoryWrongToken) origin-key)
          factory
          (empty-source-report))))
    (unless
      (capability-matches-intent? capability intent)
      (return
        (PoolFactoryResponseErr
          (PoolExchangeRejected (exchange.HttpExchangeInvalidSource) origin-key)
          factory
          (empty-source-report))))
    (when
      (cap.canceled)
      (return
        (PoolFactoryResponseErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhaseDns)
              (connector.Canceled)
              origin-key
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionNotOpened)))
          factory
          (empty-source-report))))
    (let
      [started-ms : i64 (cap.transport.now-ms cap.transport.context)]
      (when
        (< started-ms 0)
        (return
          (PoolFactoryResponseErr
            (PoolTransportError
              (connector.HttpTransportError
                (connector.HttpPhaseDns)
                (connector.ClockUnavailable)
                origin-key
                (connector.HttpRetryBeforeRequestBytes)
                (connector.HttpDispositionNotOpened)))
            factory
            (empty-source-report))))
      (let
        [overall : net.NetDeadline
          (connector.resolve-overall-deadline
            (& dial-config.deadlines)
            started-ms)]
        (when
          (connector.deadline-expired? started-ms overall)
          (return
            (PoolFactoryResponseErr
              (PoolTransportError
                (connector.HttpTransportError
                  (connector.HttpPhaseDns)
                  (connector.TimedOut)
                  origin-key
                  (connector.HttpRetryBeforeRequestBytes)
                  (connector.HttpDispositionNotOpened)))
              factory
              (empty-source-report))))
        (let
          [anchored-config : connector.HttpConnectorConfig
            (connector-config-with-overall (& dial-config) overall)]
          [replayable? : bool (capability-replayable? capability)]
          [attempt-index : i64 0]
          [live-factory : (source.HttpBodyFactory input) factory]
          (while (< attempt-index 2)
            (let
              [force-fresh? : bool (> attempt-index 0)]
              [token : source.HttpBodyReplayToken
                (source.body-factory-token (& live-factory))]
              [created : (source.HttpBodyFactoryStep input)
                (source.body-factory-create
                  live-factory
                  token
                  (source.body-cancellation (cap.canceled)))]
              (match created
                [(HttpBodyCreateFailed next-factory ferr)
                  (return
                    (PoolFactoryResponseErr
                      (PoolBodyFactoryError ferr origin-key)
                      next-factory
                      (empty-source-report)))]
                [(HttpBodyCreated next-factory body-attempt)
                  (set! live-factory next-factory)
                  (let
                    [checkout : HttpPoolCheckoutResult
                      (checkout-internal!
                        pool
                        state
                        dial-target
                        (copy-connector-config (& anchored-config))
                        cap
                        force-fresh?)]
                    (match checkout
                      [(HttpPoolCheckoutErr cerr)
                        (return
                          (PoolFactoryResponseErr
                            cerr
                            live-factory
                            (retire-source-attempt body-attempt)))]
                      [(HttpPoolLeased lease)
                        (let
                          [pool-id : i64 lease.pool-id]
                          [origin-index : i64 lease.origin-index]
                          [origin-gen : i64 lease.origin-gen]
                          [lease-origin : url.HttpOrigin lease.origin]
                          [lease-identity : connector.HttpTransportIdentity
                            lease.identity]
                          [lease-peer : net.SocketAddr lease.peer]
                          [lease-created-ms : i64 lease.created-ms]
                          [lease-requests : i64 lease.requests-served]
                          [lease-reused? : bool lease.reused?]
                          [start-res : (exchange.HttpExchangeSourceStart input)
                            (dial-start-source
                              lease.connection
                              (dial-prepare
                                dial-target
                                method
                                req-target
                                headers
                                (& pool.config.exchange)
                                trailer-policy
                                (upload-mode intent upload-limits))
                              body-attempt)]
                          (match start-res
                            [(HttpExchangeSourceRejected reason report rconn)
                              (let
                                [now-ms : i64
                                  (cap.transport.now-ms cap.transport.context)]
                                [_kept? : bool
                                  (return-connection-internal!
                                    pool
                                    pool-id
                                    origin-index
                                    origin-gen
                                    lease-created-ms
                                    lease-requests
                                    lease-peer
                                    rconn
                                    now-ms
                                    false)]
                                (return
                                  (PoolFactoryResponseErr
                                    (PoolExchangeRejected reason origin-key)
                                    live-factory
                                    report)))]
                            [(HttpExchangeSourceStarted pending)
                              (let
                                [outcome : DriveSourceOutcome
                                  (drive-source-head!
                                    pending
                                    (& lease-origin)
                                    (& anchored-config.deadlines)
                                    overall
                                    anchored-config.io-work
                                    cap)]
                                (match outcome
                                  [(DriveSourceResponse response-body report)
                                    (match (finalize-response-head!
                                      pool
                                      pool-id
                                      origin-index
                                      origin-gen
                                      lease-origin
                                      lease-identity
                                      lease-peer
                                      lease-created-ms
                                      lease-requests
                                      lease-reused?
                                      (> attempt-index 0)
                                      (copy-phase-deadlines
                                        (& anchored-config.deadlines))
                                      overall
                                      anchored-config.io-work
                                      response-body
                                      cap)
                                      [(PoolResponseOk resp)
                                        (return
                                          (PoolFactoryResponseOk
                                            resp
                                            live-factory
                                            report))]
                                      [(PoolResponseErr perr)
                                        (return
                                          (PoolFactoryResponseErr
                                            perr
                                            live-factory
                                            report))])]
                                  [(DriveSourceTransportErr terr report)
                                    (record-closed-active!
                                      pool
                                      pool-id
                                      origin-index
                                      origin-gen)
                                    (return
                                      (PoolFactoryResponseErr
                                        (PoolTransportError terr)
                                        live-factory
                                        report))]
                                  [(DriveSourceExchangeErr eerr report)
                                    (record-closed-active!
                                      pool
                                      pool-id
                                      origin-index
                                      origin-gen)
                                    (let
                                      [retry-now : i64
                                        (cap.transport.now-ms
                                          cap.transport.context)]
                                      (if (and
                                        (= attempt-index 0)
                                        lease-reused?
                                        replayable?
                                        (stale-retryable-error? (& eerr))
                                        (not (cap.canceled))
                                        (>= retry-now 0)
                                        (not
                                          (connector.deadline-expired?
                                            retry-now
                                            overall)))
                                        (begin
                                          (set!
                                            pool.stats.stale-retries
                                            (+ pool.stats.stale-retries 1))
                                          (set! attempt-index 1))
                                        (return
                                          (PoolFactoryResponseErr
                                            (classify-exchange-error
                                              (& lease-origin)
                                              eerr)
                                            live-factory
                                            report))))]))]))]))])))
          (PoolFactoryResponseErr
            (PoolTransportError
              (connector.HttpTransportError
                (connector.HttpPhaseRequestWrite)
                (connector.IoFailed)
                origin-key
                (connector.HttpRetryUnknown)
                (connector.HttpDispositionClosed)))
            live-factory
            (empty-source-report)))))))

;: Execute a `#7342` `HttpBodyFactory` + `HttpBodyCapability` request through `pool`.
;: Performs at most one transparent stale-connection retry via `body-factory-create`
;: when a reused connection fails before any request or response byte is observed.
;: `headers` must carry a `Host` equal to the URL authority, else
;: `HttpExchangeInvalidAuthority`.
(define (pool-request-factory!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [method : http.HttpMethod]
  [destination : (& d url.HttpUrl)]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [factory : (source.HttpBodyFactory input)]
  [capability : (& (source.HttpBodyCapability cap-life))]
  [cap : query.Capabilities]) : (HttpPoolFactoryResult input)
  (let
    [origin : url.HttpOrigin (url.http-url-origin destination)]
    [req-target : http.HttpRequestTarget
      (http.HttpRequestTarget
        (byte_buf.from-string (url.http-url-request-target destination)))]
    [dial : (PoolDialTarget origin d) (PoolDialUrl (& origin) destination)]
    (execute-factory-request!
      pool
      state
      (& dial)
      (copy-connector-config (& pool.config.connector))
      (& method)
      (& req-target)
      (& headers)
      (& intent)
      (& upload-limits)
      (& trailer-policy)
      factory
      capability
      cap)))

;: Execute an approved `#7183` redirect plan with a `#7342` replayable `HttpBodyFactory`.
(define (pool-request-redirect-factory!
  [pool : (&mut HttpPool)]
  [state : (&mut resolver.Resolver)]
  [plan : (& p redirect.HttpRedirectExchange)]
  [upload-limits : encode.HttpRequestBodyLimits]
  [trailer-policy : trailer_policy.HttpTrailerPolicy]
  [factory : (source.HttpBodyFactory input)]
  [capability : (& (source.HttpBodyCapability cap-life))]
  [cap : query.Capabilities]) : (HttpPoolFactoryResult input)
  (unless
    (connector.redirect-plan-origin-valid? plan)
    (let
      [origin : url.HttpOrigin (url.http-url-origin (& plan.request.url))]
      (return
        (PoolFactoryResponseErr
          (PoolTransportError
            (connector.HttpTransportError
              (connector.HttpPhasePolicy)
              (connector.UnapprovedTarget)
              (url.http-origin-key (& origin))
              (connector.HttpRetryNotSafe)
              (connector.HttpDispositionNotOpened)))
          factory
          (empty-source-report)))))
  (let
    [origin-key : String (url.http-origin-key (& plan.origin))]
    (match (& plan.body-action)
      [(HttpRedirectBodyReplay token)
        (unless
          (source.body-replay-token-eq?
            token
            (source.body-factory-token (& factory)))
          (return
            (PoolFactoryResponseErr
              (PoolBodyFactoryError
                (source.HttpBodyFactoryWrongToken)
                origin-key)
              factory
              (empty-source-report))))]
      [_ unit])
    (let
      [intent : http.HttpRequestBodyIntent
        (redirect.body-intent (& plan.request.body-plan))]
      [dial : (PoolDialTarget p p) (PoolDialRedirect plan)]
      (execute-factory-request!
        pool
        state
        (& dial)
        (copy-connector-config (& pool.config.connector))
        (& plan.request.method)
        (& plan.target)
        (redirect.redirect-request-headers (& plan.request))
        (& intent)
        (& upload-limits)
        (& trailer-policy)
        factory
        capability
        cap))))