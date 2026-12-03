;; #8116 twin: the cleanup is declared in another module; its lifetime is
;; still chosen from the resource at the `with`.
(import with_cleanup_lifetime_dep as dep)

(define (main) : i64
  (let
    [payload : i64 7]
    (begin
      (with
        ([resource (dep.make-owner (& payload)) dep.cleanup-borrowed-owner])
        unit)
      (if (= (dep.observed) 7)
        42
        1))))