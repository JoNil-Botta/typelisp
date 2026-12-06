;; The entry module's wildcard import does not make Shape visible to its
;; factory, which imported the enum's module under an alias (#9521).
(import wildcard_enum_scope_def.*)
(import wildcard_enum_scope_factory as factory)

(define (main) : i64
  (match (factory.make-square)
    [(Square side) side]))