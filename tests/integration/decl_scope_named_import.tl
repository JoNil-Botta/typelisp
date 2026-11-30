(import decl_scope_named_provider as provider)

(provider.nested (caller-value))

(provider.direct)

(provider.unrelated)

(define (caller-value) : i64
  9)

(define (main) : i64
  (if (and
    (= (direct-read) 33)
    (= (nested-read) 33)
    (= (shadow-read 5) 5)
    (= (unrelated-read) 14))
    (caller-read)
    0))