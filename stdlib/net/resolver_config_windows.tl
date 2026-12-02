;# Windows system resolver snapshot factory. Explicit callers use
;# resolver_config.from-explicit, which has no host dependencies.
(import stdlib.net.resolver_config.adapters_windows as adapters)
(import stdlib.net.resolver_config as config)
(cfg windows (import stdlib.net.resolver_hosts_windows as hosts))
(cfg windows (import stdlib.net.resolver_iphelper_windows as helper))

;: Issue at most three synchronous calls. Only an overflow return authorizes
;: using SizePointer as a required size; success uses the attempted capacity.
(define (load-adapters
  [host-data : config.HostsSnapshot]
  [query : (-> (&mut (__tl_dyn-array u64)) (&mut u32) u32)]) : config.ResolverConfigResult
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
          [(= status 0)
            (let
              [base : u64
                (unsafe
                  (ptr->int (ptr-cast (__tl_array-data words) : (Ptr u8))))]
              (return (adapters.decode words base capacity host-data)))]
          [(and
              (= status 111)
              (< attempt 3)
              (> (cast size : i64) capacity)
              (<= size 1048576))
            (set! capacity (cast size : i64))]
          [else
            (return
              (ResolverConfigErr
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
    (ResolverConfigErr
      (config.ConfigError (ConfigAdapters) 0 0 (ConfigAdapterLimit) 111))))

;: Compose complete independently acquired components before publication.
(define (load-with
  [read-hosts : (-> config.HostsSnapshotResult)]
  [read-adapters : (-> config.HostsSnapshot config.ResolverConfigResult)]) : config.ResolverConfigResult
  (match (read-hosts)
    [(HostsSnapshotErr error) (ResolverConfigErr error)]
    [(HostsSnapshotOk data) (read-adapters data)]))

(cfg
  windows
  (define (system-adapters [host-data : config.HostsSnapshot]) : config.ResolverConfigResult
    (match (helper.ensure-system)
      [(Unavailable code)
        (ResolverConfigErr
          (config.ConfigError
            (ConfigAdapters)
            0
            0
            (ConfigUnavailable)
            (cast code : i64)))]
      [(Loaded cap)
        (load-adapters
          host-data
          (lambda ([words : (&mut (__tl_dyn-array u64))] [size : (&mut u32)]) : u32
            (helper.query cap words size)))])))

(cfg
  windows
  (define (system-candidate) : config.ResolverConfigResult
    (load-with hosts.load-system system-adapters)))

;: The snapshot owns its contents after the candidate arena is destroyed.
(cfg
  windows
  (define (load-system) : config.ResolverConfigResult
    (with-scratch (system-candidate))))