;; The wildcard in the factory resolves type annotations and field types
;; to the declaring enum even when the factory is imported (#9521).
(import wildcard_enum_types_factory as factory)

(define (area [record : factory.Record]) : i64
  (match record.event
    [(Square side) (* side side)]
    [(Dot) 0]))

(define (main) : i64
  (area (factory.make-record 6)))