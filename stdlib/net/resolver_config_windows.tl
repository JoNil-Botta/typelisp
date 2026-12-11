;# Windows system resolver snapshot factory. Explicit callers use
;# resolver_config.from-explicit, which has no host dependencies.
(import stdlib.net.resolver_config.adapters_windows as adapters)
(import stdlib.net.resolver_config as config)
(cfg windows (import stdlib.net.resolver_hosts_windows as hosts))
(cfg windows (import stdlib.net.resolver_iphelper_windows as helper))

;: The adapter words a successful query filled and the capacity it used, or
;: the query's failure.
(defenum AdapterWords
  (AdapterWordsOk (__tl_dyn-array u64) i64)
  (AdapterWordsErr config.ConfigError))

;: Issue at most three synchronous calls. Only an overflow return authorizes
;: using SizePointer as a required size; success uses the attempted capacity.
(define (query-adapters
  [query : (-> (&mut (__tl_dyn-array u64)) (&mut u32) u32)]) : AdapterWords
  (let
    [capacity : i64 15000]
    [attempt : i64 0]
    (while (< attempt 3)
      (let
        [words : (__tl_dyn-array u64)
          (__tl_make-array u64 (/ (+ capacity 7) 8))]
        [size : u32 (cast capacity : u32)]
        [status : u32 (query (&mut words) (&mut size))]
        (set! attempt (+ attempt 1))
        (cond
          [(= status 0) (return (AdapterWordsOk words capacity))]
          [(and
              (= status 111)
              (< attempt 3)
              (> (cast size : i64) capacity)
              (<= size 1048576))
            (set! capacity (cast size : i64))]
          [else
            (return
              (AdapterWordsErr
                (config.ConfigError
                  (ConfigAdapters)
                  0
                  0
                  (cond
                    [(= status 111) (ConfigAdapterLimit)]
                    [(= status 8) (ConfigAdapterOutOfMemory)]
                    [(= status 87) (ConfigAdapterInvalidParameter)]
                    [(= status 232) (ConfigAdapterNoData)]
                    [(= status 1228) (ConfigAdapterUnassociated)]
                    [else (ConfigUnavailable)])
                  (cast status : i64))))])))
    (AdapterWordsErr
      (config.ConfigError (ConfigAdapters) 0 0 (ConfigAdapterLimit) 111))))

;: Decode the words of a successful query against the hosts snapshot.
(define (decode-adapters
  [words : AdapterWords]
  [host-data : config.HostsSnapshot]) : config.ResolverConfigResult
  (match words
    [(AdapterWordsErr error) (ResolverConfigErr error)]
    [(AdapterWordsOk raw capacity)
      (let
        [base : u64
          (unsafe
            (ptr->int (ptr-cast (__tl_array-data raw) : (Ptr u8))))]
        (adapters.decode raw base capacity host-data))]))

;: Query the adapters with `query` and decode them against `host-data`.
(define (load-adapters
  [host-data : config.HostsSnapshot]
  [query : (-> (&mut (__tl_dyn-array u64)) (&mut u32) u32)]) : config.ResolverConfigResult
  (decode-adapters (query-adapters query) host-data))

;: Compose complete independently acquired components before publication.
(define (load-with
  [read-hosts : (-> config.HostsSnapshotResult)]
  [read-adapters : (-> config.HostsSnapshot config.ResolverConfigResult)]) : config.ResolverConfigResult
  (match (read-hosts)
    [(HostsSnapshotErr error) (ResolverConfigErr error)]
    [(HostsSnapshotOk data) (read-adapters data)]))

(cfg
  windows
  (define (system-adapter-words) : AdapterWords
    (match (helper.ensure-system)
      [(Unavailable code)
        (AdapterWordsErr
          (config.ConfigError
            (ConfigAdapters)
            0
            0
            (ConfigUnavailable)
            (cast code : i64)))]
      [(Loaded cap)
        (query-adapters
          (lambda ([words : (&mut (__tl_dyn-array u64))] [size : (&mut u32)]) : u32
            (helper.query cap words size)))])))

;: The adapter query calls a dynamically loaded C function, so it runs before
;: the candidate arena exists and its words stay in the caller's arena: about
;: 15 KB per load, at most three attempts of up to 1 MiB each, and loads are
;: rare (open and reload-system!). The snapshot owns its contents after the
;: candidate arena is destroyed; a hosts failure still wins.
(cfg
  windows
  (define (load-system) : config.ResolverConfigResult
    (let
      [words : AdapterWords (system-adapter-words)]
      (with-scratch
        (match (hosts.load-system)
          [(HostsSnapshotErr error) (ResolverConfigErr error)]
          [(HostsSnapshotOk data) (decode-adapters words data)])))))