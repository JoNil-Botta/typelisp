;# Target-neutral address resolver over normalized configuration and injected DNS I/O.
(import stdlib.iterator)
(import stdlib.net.dns.wire)
(import stdlib.net.dns_name as names)
(import stdlib.net.ip)
(import stdlib.net.resolver_cache as cache)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)

;: Stable failure categories with bounded name, configuration, or socket detail.
(defenum ResolveError
  (InvalidName names.DnsNameError)
  (ConfigUnavailable config.ConfigError)
  (ConfigMalformed config.ConfigError)
  (InvalidRequest)
  (NoServers)
  (NotFound)
  (NoData)
  (Timeout)
  (Canceled)
  (Network query.SocketFailure)
  (Refused)
  (ServerFailure)
  (MalformedResponse)
  (LimitExceeded)
  (EntropyUnavailable)
  (ClockUnavailable)
  (TransportUnavailable query.SocketFailure))

;: A detached, sorted address set or one terminal failure.
(defenum ResolveResult
  (:must-use)
  (Resolved policy.Addresses)
  (ResolveFailed ResolveError))

;: Per-call family order, absolute monotonic deadline in milliseconds, and
;: total fresh UDP/TCP exchange allowance. A zero allowance permits local and
;: cached answers. Retries, downgrades, fallback, and CNAME exchanges all count.
(defstruct Request
  (family policy.FamilyPolicy)
  (deadline i64)
  (max-exchanges i64))

;: The snapshot generation and its cache are published together.
(defstruct ResolverState
  (:opaque)
  (snapshot config.ResolverConfig)
  (generation i64)
  (answers (__tl_dyn-array cache.Cache)))

;: One resolver with exclusive mutation and a single arena-owned cache slot.
(defstruct Resolver
  (state ResolverState (:opaque)))

;: Construction from a prepared snapshot or a bounded preparation failure.
(defenum OpenResult
  (:must-use)
  (Opened Resolver)
  (OpenFailed ResolveError))

;: Publication outcome for a replacement snapshot.
(defenum ReloadResult
  (:must-use)
  (Reloaded)
  (ReloadFailed ResolveError))

;: Preserve the normalized source, offset and host status from the snapshot provider.
(define (config-failure [error : config.ConfigError]) : ResolveError
  (match error.kind
    [(or (ConfigUnavailable) (ConfigAdapterNoData) (ConfigAdapterUnassociated)
         (ConfigAdapterOutOfMemory) (ConfigAdapterInvalidParameter))
      (ConfigUnavailable error)]
    [(ConfigAdapterLimit)
      (if (= error.host-code 0)
        (ConfigMalformed error)
        (ConfigUnavailable error))]
    [_ (ConfigMalformed error)]))

;: Open at an explicit nonnegative generation. The prepared snapshot is moved
;: into the resolver and the cache is zeroed in its final arena storage.
(define (open [prepared : config.ResolverConfigResult] [generation : i64]) : OpenResult
  (when (< generation 0) (return (OpenFailed (InvalidRequest))))
  (match prepared
    [(ResolverConfigErr error) (OpenFailed (config-failure error))]
    [(ResolverConfigOk snapshot)
      (Opened (Resolver (ResolverState snapshot generation (cache.allocate))))]))

;: Read the currently published generation.
(define (generation [resolver : (& Resolver)]) : i64
  resolver.state.generation)

;: All fallible checks precede mutation under the exclusive resolver borrow.
;: Reset the published fields in place, including the cache clock.
(define (reload!
  [resolver : (&mut Resolver)]
  [prepared : config.ResolverConfigResult]) : ReloadResult
  (match prepared
    [(ResolverConfigErr error) (ReloadFailed (config-failure error))]
    [(ResolverConfigOk snapshot)
      (when
        (= resolver.state.generation 9223372036854775807)
        (return (ReloadFailed (LimitExceeded))))
      (set! resolver.state.snapshot snapshot)
      (cache.reset! (&mut (array-ref resolver.state.answers 0)))
      (set! resolver.state.generation (+ resolver.state.generation 1))
      (Reloaded)]))

;: The original question owns the first edge, and each target owns the next.
;: The exact ordered targets therefore encode both the edges and terminal.
(defstruct Chain
  (targets (Array wire.DnsName 8))
  (len i64))

;: An address answer or one of the two conclusive DNS negatives.
(defenum AnswerKind
  (HasAddresses)
  (Exists)
  (Absent))

;: Normalized answer used for both live and cached responses.
(defstruct Answer
  (kind AnswerKind)
  (chain Chain)
  (addresses policy.Addresses)
  (expiry i64))

;: A cache insert under the original positive key or the negative terminal.
;: QTYPE zero is the independent NXDOMAIN key.
(defstruct Staged
  (key wire.DnsQuestion)
  (answer Answer))

;: The whole-call log has at most six candidates times two QTYPEs.
(defstruct Staging
  (records (Array Staged 12))
  (len i64))

;: Whether a question has an answer to combine or must stop the public call.
(defenum QuestionResult
  (:must-use)
  (HaveAnswer Answer bool)
  (QuestionMiss)
  (QuestionFailed ResolveError))

;: Map the question engine's terminal categories onto the public surface.
(define (query-failure [error : query.QueryError]) : ResolveError
  (match error.kind
    [(or (Timeout) (DeadlineExpired)) (Timeout)]
    [(Canceled) (Canceled)]
    [(Network) (Network error.socket-failure)]
    [(Refused) (Refused)]
    [(ServerFailure) (ServerFailure)]
    [(MalformedResponse) (MalformedResponse)]
    [(or (LimitExceeded) (ExchangeBudgetExceeded)) (LimitExceeded)]
    [(EntropyFailure) (EntropyUnavailable)]
    [(ClockUnavailable) (ClockUnavailable)]
    [(Unavailable) (TransportUnavailable error.socket-failure)]
    [(InvalidInput) (InvalidRequest)]))

;: A direct negative carries the identity of the name looked up.
(define (direct-negative [kind : AnswerKind] [expiry : i64]) : Answer
  (Answer
    kind
    (Chain (make-array wire.DnsName 8) 0)
    (policy.empty-addresses)
    expiry))

;: Compact the engine's contiguous owner/target edges for staging and comparison.
(define (chain-of [identity : (& query.AnswerIdentity)]) : Chain
  (let
    [chain : Chain (Chain (make-array wire.DnsName 8) identity.edge-count)]
    (for [index (iterator.range 0 identity.edge-count)]
      (set!
        (array-ref chain.targets index)
        (array-ref identity.edges index).target))
    chain))

;: The terminal after following the exact chain from the original question.
(define (terminal [chain : (& Chain)] [original : (& wire.DnsName)]) : wire.DnsName
  (if (= chain.len 0)
    (deref original)
    (deref (& (array-ref chain.targets (- chain.len 1))))))

;: All outcomes for one candidate have the same starting owner.
(define (same-chain? [prior : (& Chain)] [next : (& Chain)]) : bool
  (unless (= prior.len next.len) (return false))
  (for [index (iterator.range 0 prior.len)]
    (unless
      (wire.name-eq?
        (& (array-ref prior.targets index))
        (& (array-ref next.targets index)))
      (return false)))
  true)

;: Look up a live staged record before consulting the pre-existing cache.
(define (staged-answer
  [staging : (& staging Staging)]
  [question : (& wire.DnsQuestion)]
  [now : i64]) : QuestionResult
  (for [index (iterator.range 0 staging.len)]
    (let
      [record : (& staging Staged) (& (array-ref staging.records index))]
      (when
        (and
          (> record.answer.expiry now)
          (or (= record.key.qtype 0) (= record.key.qtype question.qtype))
          (wire.name-eq? (& record.key.name) (& question.name)))
        (return (HaveAnswer (deref (& record.answer)) false)))))
  (QuestionMiss))

;: An accepted NXDOMAIN must preserve live positives at the queried name and
;: at the denied terminal, including cached or staged aliases of the terminal.
(define (has-positive?
  [staging : (& staging Staging)]
  [answers : (& cache.Cache)]
  [name : (& wire.DnsName)]
  [now : i64]) : bool
  (for [index (iterator.range 0 staging.len)]
    (let
      [record : (& staging Staged) (& (array-ref staging.records index))]
      (when
        (and
          (= record.answer.kind (HasAddresses))
          (> record.answer.expiry now)
          (or
            (wire.name-eq? (& record.key.name) name)
            (let
              [last : wire.DnsName
                (terminal (& record.answer.chain) (& record.key.name))]
              (wire.name-eq? (& last) name))))
        (return true))))
  (cache.has-positive? answers name now))

;: Append in observation order, replacing repeated exact keys. An NXDOMAIN
;: also supersedes staged NODATA at the denied name for either QTYPE.
(define (stage!
  [staging : (&mut Staging)]
  [question : (& wire.DnsQuestion)]
  [answer : (& Answer)]
  [now : i64]) : bool
  (let
    [key : wire.DnsQuestion (deref question)]
    [entry : Answer (deref answer)]
    [next : i64 0]
    (unless
      (= answer.kind (HasAddresses))
      (set! key.name (terminal (& answer.chain) (& question.name)))
      (set! entry (direct-negative entry.kind entry.expiry))
      (when (= answer.kind (Absent)) (set! key.qtype 0)))
    (for [index (iterator.range 0 staging.len)]
      (let
        [record : Staged (array-ref staging.records index)]
        (unless
          (and
            (or
              (and (> entry.expiry now) (= record.key.qtype key.qtype))
              (and (= key.qtype 0) (= record.answer.kind (Exists))))
            (wire.name-eq? (& record.key.name) (& key.name)))
          (set! (array-ref staging.records next) record)
          (+= next 1))))
    (set! staging.len next)
    (when (<= entry.expiry now) (return true))
    (when (= next (length staging.records)) (return false))
    (set! (array-ref staging.records next) (Staged key entry))
    (+= staging.len 1)
    true))

;: Commit after the final stop check, without callbacks or fallible allocation.
;: All commit timestamps were already checked by the clock and cache lookup.
(define (commit!
  [staging : (& staging Staging)]
  [answers : (&mut cache.Cache)]
  [now : i64]) : unit
  (for [index (iterator.range 0 staging.len)]
    (let
      [record : (& staging Staged) (& (array-ref staging.records index))]
      [answer : (& staging Answer) (& record.answer)]
      (when
        (> answer.expiry now)
        (let
          [_inserted : cache.InsertResult
            (match answer.kind
              [(HasAddresses)
                (cache.retain-positive!
                  answers
                  (& record.key)
                  now
                  (slice-view answer.chain.targets 0 answer.chain.len)
                  (slice-view answer.addresses.slots 0 answer.addresses.len)
                  answer.expiry)]
              [_
                (let
                  [question : wire.DnsQuestion (deref (& record.key))]
                  (when (= question.qtype 0) (set! question.qtype 1))
                  (cache.retain-negative!
                    answers
                    (& question)
                    now
                    (& question.name)
                    (if (= answer.kind (Absent))
                      (NameError)
                      (NoAddressData))
                    answer.expiry))])]
          unit)))))

;: A terminal denial uses the SOA expiry captured on receipt.
(define (negative-answer
  [kind : AnswerKind]
  [answer : (& query.NegativeAnswer)]) : Answer
  (Answer
    kind
    (chain-of (& answer.identity))
    (policy.empty-addresses)
    answer.expiry))

;: Use exact staged and retained keys first. Check no-server only on a DNS miss.
(define (ask!
  [state : (&mut ResolverState)]
  [staging : (& staging Staging)]
  [question : wire.DnsQuestion]
  [budget : (&mut query.QueryBudget)]) : QuestionResult
  (let
    [now : i64
      (match (query.clock-check budget budget.deadline)
        [(Stopped error) (return (QuestionFailed (query-failure error)))]
        [(Ready value) value])]
    (match (staged-answer staging (& question) now)
      [(QuestionMiss) unit]
      [(HaveAnswer answer fresh?) (return (HaveAnswer answer fresh?))]
      [(QuestionFailed error) (return (QuestionFailed error))])
    (match (cache.lookup! (&mut (array-ref state.answers 0)) (& question) now)
      [(CacheMiss) unit]
      [(LookupTimeError) (return (QuestionFailed (ClockUnavailable)))]
      [(NegativeHit kind)
        (return
          (HaveAnswer
            (direct-negative
              (if (= kind (NameError))
                (Absent)
                (Exists))
              now)
            false))]
      [(PositiveHit answer)
        (return
          (HaveAnswer
            (Answer
              (HasAddresses)
              (Chain answer.targets answer.target-count)
              answer.addresses
              now)
            false))])
    (when
      (= (config.server-count (& state.snapshot)) 0)
      (return (QuestionFailed (NoServers))))
    (match (query.resolve-question question (& state.snapshot) budget)
      [(QueryFailed error) (QuestionFailed (query-failure error))]
      [(Positive answer)
        (HaveAnswer
          (Answer
            (HasAddresses)
            (chain-of (& answer.identity))
            answer.addresses
            answer.expiry)
          true)]
      [(NoData answer) (HaveAnswer (negative-answer (Exists) (& answer)) true)]
      [(NxDomain answer)
        (HaveAnswer (negative-answer (Absent) (& answer)) true)])))

;: Detach candidate names before the policy planner's temporary strings expire.
(defstruct WirePlan
  (names (Array wire.DnsName 6))
  (len i64)
  (family policy.FamilyPolicy))

;: A detached local decision or the wire questions still to issue.
(defenum PreparedPlan
  (Finished ResolveResult)
  (Questions WirePlan))

;: Run policy and copy its bounded DNS candidates into inline wire names.
(define (detach-plan [plan : policy.Plan]) : PreparedPlan
  (match plan
    [(Local addresses) (Finished (Resolved addresses))]
    [(NotFound) (Finished (ResolveFailed (NotFound)))]
    [(NoData) (Finished (ResolveFailed (NoData)))]
    [(InvalidName error) (Finished (ResolveFailed (InvalidName error)))]
    [(PlanAddressLimit) (Finished (ResolveFailed (LimitExceeded)))]
    [(Queries plan)
      (let
        [out : WirePlan
          (WirePlan (make-array wire.DnsName 6) plan.len plan.family)]
        (for [index (iterator.range 0 plan.len)]
          (match (wire.parse-name
            (names.text (& (array-ref plan.candidates index).name)))
            [(DnsNameOk parsed) (set! (array-ref out.names index) parsed)]
            [_ (return (Finished (ResolveFailed (InvalidRequest))))]))
        (Questions out))]))

;: Attempt the planned search under one budget and one provisional log.
(define (resolve-plan!
  [state : (&mut ResolverState)]
  [plan : (& WirePlan)]
  [budget : (&mut query.QueryBudget)]
  [staging : (&mut Staging)]) : ResolveResult
  (let
    [first-type : u16
      (if (or (= plan.family (OnlyV4)) (= plan.family (V4ThenV6)))
        1
        28)]
    [type-count : i64
      (if (or (= plan.family (OnlyV4)) (= plan.family (OnlyV6)))
        1
        2)]
    [exists? : bool false]
    (for [index (iterator.range 0 plan.len)]
      (let
        [name : wire.DnsName (array-ref plan.names index)]
        [prior : Chain (Chain (make-array wire.DnsName 8) 0)]
        [addresses : (Array ip.IpAddr 128) (make-array ip.IpAddr 128)]
        [count : i64 0]
        [absent? : bool false]
        (for [family-index (iterator.range 0 type-count)]
          (let
            [question : wire.DnsQuestion
              (wire.DnsQuestion
                name
                (if (= family-index 0)
                  first-type
                  (if (= first-type 1)
                    28
                    1))
                1)]
            [outcome : (Tuple Answer bool)
              (match (ask! state (& (deref staging)) question budget)
                [(HaveAnswer value fresh?) (tuple value fresh?)]
                [(QuestionFailed error) (return (ResolveFailed error))]
                [(QuestionMiss) (return (ResolveFailed (ServerFailure)))])]
            [answer : Answer (tuple-ref outcome 0)]
            [fresh? : bool (tuple-ref outcome 1)]
            [now : i64 budget.last-now]
            (when
              (and
                (> family-index 0)
                (not (same-chain? (& prior) (& answer.chain))))
              (return (ResolveFailed (ServerFailure))))
            (when
              (= answer.kind (Absent))
              (let
                [denied : wire.DnsName (terminal (& answer.chain) (& name))]
                (when
                  (or
                    (> count 0)
                    (has-positive?
                      (& (deref staging))
                      (& (array-ref state.answers 0))
                      (& name)
                      now)
                    (has-positive?
                      (& (deref staging))
                      (& (array-ref state.answers 0))
                      (& denied)
                      now))
                  (return (ResolveFailed (ServerFailure)))))
              (set! absent? true))
            (when
              (and fresh? (or absent? (> answer.expiry now)))
              (unless
                (stage! staging (& question) (& answer) now)
                (return (ResolveFailed (LimitExceeded)))))
            (when absent? (break))
            (set! prior answer.chain)
            (for [offset (iterator.range 0 answer.addresses.len)]
              (set!
                (array-ref addresses count)
                (deref (policy.address-ref (& answer.addresses) offset)))
              (+= count 1))))
        (unless absent? (set! exists? true))
        (when
          (> count 0)
          (return
            (match (policy.select-addresses
              (deref (& plan.family))
              (slice-view addresses 0 count))
              [(Selected selected) (Resolved selected)]
              [(AddressLimit) (ResolveFailed (LimitExceeded))])))))
    (ResolveFailed
      (if exists?
        (NoData)
        (NotFound)))))

;: Prepare a lookup using temporary parser storage and detach its bounded result.
(define (prepare-plan
  [resolver : (& Resolver)]
  [input : (& str)]
  [family : policy.FamilyPolicy]) : PreparedPlan
  (with-scratch
    (prepare-host-plan resolver (& (policy.parse-host input)) family)))

;: Plan a validated host using the caller's temporary parser storage.
(define (prepare-host-plan
  [resolver : (& Resolver)]
  [host : (& policy.Host)]
  [family : policy.FamilyPolicy]) : PreparedPlan
  (detach-plan
    (policy.plan-parsed-host (& resolver.state.snapshot) host family)))

;: Resolve a literal, local name, hosts entry, or DNS candidate. No I/O is
;: performed for local results. A conclusive DNS result commits fresh cache
;: entries only after the final deadline and cancellation check.
(define (resolve!
  [resolver : (&mut Resolver)]
  [input : (& str)]
  [request : Request]
  [runtime : query.Runtime]) : ResolveResult
  (when
    (or (< request.deadline 0) (< request.max-exchanges 0))
    (return (ResolveFailed (InvalidRequest))))
  (let
    [budget : query.QueryBudget
      (query.new-budget runtime request.deadline request.max-exchanges)]
    (match (query.clock-check (&mut budget) request.deadline)
      [(Stopped error) (return (ResolveFailed (query-failure error)))]
      [(Ready _) unit])
    (finish-plan!
      resolver
      (prepare-plan resolver input request.family)
      (&mut budget))))

;: Resolve a parsed host against this resolver using the caller's existing query budget.
(define (resolve-host!
  [resolver : (&mut Resolver)]
  [host : policy.Host]
  [family : policy.FamilyPolicy]
  [budget : (&mut query.QueryBudget)]) : ResolveResult
  (finish-plan!
    resolver
    (with-scratch (prepare-host-plan resolver (& host) family))
    budget))

;: Check the deadline after planning and again before committing DNS results to the cache.
(define (finish-plan!
  [resolver : (&mut Resolver)]
  [planned : PreparedPlan]
  [budget : (&mut query.QueryBudget)]) : ResolveResult
  (match (query.clock-check budget budget.deadline)
    [(Stopped error) (return (ResolveFailed (query-failure error)))]
    [(Ready _) unit])
  (match planned
    [(Finished result) result]
    [(Questions plan)
      (let
        [staging : Staging (Staging (make-array Staged 12) 0)]
        [result : ResolveResult
          (resolve-plan! (&mut resolver.state) (& plan) budget (&mut staging))]
        (match (& result)
          [(Resolved _) unit]
          [(ResolveFailed (or (NoData) (NotFound))) unit]
          [_ (return result)])
        (match (query.clock-check budget budget.deadline)
          [(Stopped error) (ResolveFailed (query-failure error))]
          [(Ready now)
            (commit!
              (& staging)
              (&mut (array-ref resolver.state.answers 0))
              now)
            result]))]))