;; compiler_comptime_diagnostics_core.tl - Shared interpreted/native messages,
;; and the route journal `typelisp expand` reads (#7067).
(define (compiler-comptime-fuel-diagnostic-message) : String
  "compile-time evaluation limit exceeded")

;; While `typelisp expand` inspects a source, the interned macro identities
;; (`module/name`) whose transformer ran as native TLCI code; every other
;; invocation ran in source CTFE. Off otherwise: the native dispatch tests the
;; flag and records nothing. The rows are allocated when the journal begins,
;; because the dispatch runs inside macro-expansion storage that does not
;; outlive the expansion.
(define compiler-comptime-route-journal? : bool
  false)
(define compiler-comptime-native-routes : (__tl_dyn-array i64)
  (__tl_make-array i64 0))
(define compiler-comptime-native-route-count : i64
  0)

;; Set when a native identity arrived after the journal was full, so an
;; identity it does not hold ran on an unknown route.
(define compiler-comptime-native-routes-truncated? : bool
  false)

;; The most distinct native macro identities a journal records.
(define compiler-comptime-native-route-limit : i64
  4096)

(define (compiler-comptime-route-journal-begin!)
  (:cold) : unit
  (set!
    compiler-comptime-native-routes
    (__tl_make-array i64 compiler-comptime-native-route-limit))
  (set! compiler-comptime-native-route-count 0)
  (set! compiler-comptime-native-routes-truncated? false)
  (set! compiler-comptime-route-journal? true))

(define (compiler-comptime-route-journal-end!)
  (:cold) : unit
  (set! compiler-comptime-route-journal? false))

;; Whether the macro `identity-id` ran as native TLCI code in the last journal.
(define (compiler-comptime-route-native? [identity-id : i64])
  (:cold) : bool
  (let
    [index : i64 0]
    (while (and
      (< index compiler-comptime-native-route-count)
      (!= (array-ref compiler-comptime-native-routes index) identity-id))
      (set! index (+ index 1)))
    (< index compiler-comptime-native-route-count)))

(define (compiler-comptime-route-note-native! [identity-id : i64])
  (:cold) : unit
  (unless
    (compiler-comptime-route-native? identity-id)
    (if (<
      compiler-comptime-native-route-count
      compiler-comptime-native-route-limit)
      (begin
        (set!
          (array-ref
            compiler-comptime-native-routes
            compiler-comptime-native-route-count)
          identity-id)
        (set!
          compiler-comptime-native-route-count
          (+ compiler-comptime-native-route-count 1)))
      (set! compiler-comptime-native-routes-truncated? true))))