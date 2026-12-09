;; package_policy_core_tests.tl - White-box tests for the package policy: flag
;; combinations accepted and rejected before any I/O, and the worker header
;; spelling round trip.
(import stdlib.io)
(import stdlib.string)
(import stdlib.iterator)
(import package_policy_core as policy)

(define (policy-tests-apply [first : (& str)] [second : (& str)]) : String
  (let
    [value : policy.PackagePolicy (policy.package-policy-default)]
    [error : String (policy.package-policy-option! (&mut value) first)]
    (if (or (not (string.eq (& error) "")) (string.eq second ""))
      error
      (policy.package-policy-option! (&mut value) second))))

(define (policy-tests-policy [first : (& str)] [second : (& str)]) : policy.PackagePolicy
  (let
    [value : policy.PackagePolicy (policy.package-policy-default)]
    [_first : String
      (if (string.eq first "")
        ""
        (policy.package-policy-option! (&mut value) first))]
    [_second : String
      (if (string.eq second "")
        ""
        (policy.package-policy-option! (&mut value) second))]
    value))

(define (policy-tests-name [first : (& str)] [second : (& str)]) : String
  (let
    [value : policy.PackagePolicy (policy.package-policy-default)]
    [_first : String
      (if (string.eq first "")
        ""
        (policy.package-policy-option! (&mut value) first))]
    [_second : String
      (if (string.eq second "")
        ""
        (policy.package-policy-option! (&mut value) second))]
    (policy.package-policy-name (& value))))

(test
  package-policy-accepts-independent-axes
  (unless
    (and
      (string.eq
        (& (policy.package-policy-name (& (policy.package-policy-default))))
        "default:online:mutable")
      (string.eq (& (policy-tests-name "--locked" "")) "locked:online:mutable")
      (string.eq
        (& (policy-tests-name "--offline" "--locked"))
        "locked:offline:mutable")
      (string.eq
        (& (policy-tests-name "--update-lock" "--offline"))
        "update:offline:mutable")
      (string.eq (& (policy-tests-name "--frozen" "")) "locked:offline:frozen"))
    (io.panic "package policy axes smoke failed")))

(test
  package-policy-rejects-duplicate-and-contradictory-flags
  (let
    [pairs : (Array String 16)
      (array
        "--locked"
        "--locked"
        "--locked"
        "--update-lock"
        "--update-lock"
        "--locked"
        "--offline"
        "--offline"
        "--frozen"
        "--frozen"
        "--frozen"
        "--offline"
        "--offline"
        "--frozen"
        "--update-lock"
        "--frozen")]
    (for [index (iterator.range 0 8)]
      (when
        (string.eq
          (&
            (policy-tests-apply
              (& (array-ref pairs (* index 2)))
              (& (array-ref pairs (+ (* index 2) 1)))))
          "")
        (io.panic "package policy accepted a duplicate or contradiction")))
    (unless
      (and
        (string.eq
          (& (policy-tests-apply "--locked" "--frozen"))
          "--frozen cannot be combined with --locked or --update-lock")
        (string.eq
          (& (policy-tests-apply "--frozen" "--update-lock"))
          "--update-lock cannot be combined with --frozen, which is --locked and --offline with an unchanged source cache"))
      (io.panic "package policy rejection message changed"))))

(test
  package-policy-header-round-trips
  (let
    [flags : (Array String 5)
      (array "" "--locked" "--offline" "--frozen" "--update-lock")]
    (for [first (iterator.range 0 5)]
      (for [second (iterator.range 0 5)]
        (let
          [name : String
            (policy-tests-name
              (& (array-ref flags first))
              (& (array-ref flags second)))]
          (match (policy.package-policy-parse (& name))
            [(Ok parsed)
              (unless
                (string.eq (& (policy.package-policy-name (& parsed))) (& name))
                (io.panic "package policy header changed in a round trip"))]
            [(Err message) (io.panic (& message))]))))
    (let
      [invalid : (Array String 5)
        (array
          "locked:offline"
          "default:online:frozen"
          "default:offline:frozen"
          "locked:online:frozen"
          "update:offline:frozen")]
      (for [name (& invalid)]
        (match (policy.package-policy-parse name)
          [(Ok _)
            (io.panic "package policy parsed a header the CLI cannot produce")]
          [(Err _) unit])))))

(test
  package-policy-after-worker-reads-the-written-lock
  (unless
    (and
      (string.eq
        (&
          (policy.package-policy-name
            (&
              (policy.package-policy-after-worker
                (& (policy-tests-policy "--update-lock" "--offline"))))))
        "default:offline:mutable")
      (string.eq
        (&
          (policy.package-policy-name
            (&
              (policy.package-policy-after-worker
                (& (policy-tests-policy "--frozen" ""))))))
        "locked:offline:frozen")
      (string.eq
        (&
          (policy.package-policy-name
            (&
              (policy.package-policy-after-worker
                (& (policy-tests-policy "" ""))))))
        "default:online:mutable"))
    (io.panic "package policy after-worker mapping changed")))