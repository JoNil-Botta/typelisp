;; package_policy_core.tl - The one package policy every package consumer and
;; worker applies: how the lock is used, whether remote operations may run,
;; and whether the package source cache may change.
;;
;; `--locked` checks the complete declared lock and never rewrites it.
;; `--offline` runs no remote operation. `--frozen` is locked plus offline,
;; and also leaves the source cache unchanged. `--update-lock` regenerates the
;; lock. The parser rejects a duplicate or contradictory policy as each flag
;; arrives, before any manifest, lock, cache, or Git I/O.
(import stdlib.clone as clone_gen)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)

(defenum PackageLockMode
  (Default)
  (Locked)
  (Update))

(clone_gen.gen-clone PackageLockMode)

(defenum PackageNetwork
  (Online)
  (Offline))

(clone_gen.gen-clone PackageNetwork)

(defenum PackageSources
  (Mutable)
  (Frozen))

(clone_gen.gen-clone PackageSources)

(defstruct PackagePolicy
  (lock PackageLockMode)
  (network PackageNetwork)
  (sources PackageSources))

(clone_gen.gen-clone PackagePolicy)

(define (package-policy-default) : PackagePolicy
  (PackagePolicy (Default) (Online) (Mutable)))

(define (package-policy-locked? [policy : (& PackagePolicy)]) : bool
  (match policy.lock
    [(Locked) true]
    [_ false]))

(define (package-policy-update? [policy : (& PackagePolicy)]) : bool
  (match policy.lock
    [(Update) true]
    [_ false]))

(define (package-policy-offline? [policy : (& PackagePolicy)]) : bool
  (match policy.network
    [(Offline) true]
    [(Online) false]))

(define (package-policy-frozen? [policy : (& PackagePolicy)]) : bool
  (match policy.sources
    [(Frozen) true]
    [(Mutable) false]))

;: Whether any policy flag was given.
(define (package-policy-given? [policy : (& PackagePolicy)]) : bool
  (or
    (package-policy-lock-given? policy)
    (package-policy-offline? policy)
    (package-policy-frozen? policy)))

;: The package policy flags every package consumer accepts.
(define (package-policy-cli-options) : String
  " --locked --offline --frozen --update-lock ")

(define (package-policy-flag? [name : (& str)]) : bool
  (or
    (string.eq name "--locked")
    (string.eq name "--offline")
    (string.eq name "--frozen")
    (string.eq name "--update-lock")))

(define (package-policy-lock-given? [policy : (& PackagePolicy)]) : bool
  (match policy.lock
    [(Default) false]
    [_ true]))

;: Apply one policy flag. Returns "" or the rejection: a repeated axis, a
;: flag `--frozen` already implies, or `--update-lock` with a locked policy.
(define (package-policy-option!
  [policy : (&mut PackagePolicy)]
  [name : (& str)])
  (:cold) : String
  (cond
    [(and (package-policy-frozen? policy) (string.eq name "--frozen"))
      "--frozen was provided more than once"]
    [(package-policy-frozen? policy)
      (str_cat.str-cat-scoped
        (string.copy name)
        " cannot be combined with --frozen, which is --locked and --offline with an unchanged source cache")]
    [(string.eq name "--frozen")
      (cond
        [(package-policy-lock-given? policy)
          "--frozen cannot be combined with --locked or --update-lock"]
        [(package-policy-offline? policy)
          "--frozen cannot be combined with --offline"]
        [else
          (set! policy.lock (Locked))
          (set! policy.network (Offline))
          (set! policy.sources (Frozen))
          ""])]
    [(string.eq name "--offline")
      (if (package-policy-offline? policy)
        "--offline was provided more than once"
        (begin
          (set! policy.network (Offline))
          ""))]
    [(package-policy-lock-given? policy)
      "package lock policy was provided more than once; use one of --locked or --update-lock"]
    [(string.eq name "--locked")
      (set! policy.lock (Locked))
      ""]
    [(string.eq name "--update-lock")
      (set! policy.lock (Update))
      ""]
    [else
      (str_cat.str-cat-scoped "unknown package policy flag " (string.copy name))]))

(define (package-policy-lock-name [lock : (& PackageLockMode)]) : String
  (match lock
    [(Default) "default"]
    [(Locked) "locked"]
    [(Update) "update"]))

;: The worker header spelling: `<lock>:<online|offline>:<mutable|frozen>`.
(define (package-policy-name [policy : (& PackagePolicy)]) : String
  (str_cat.str-cat-scoped
    (package-policy-lock-name (& policy.lock))
    (if (package-policy-offline? policy)
      ":offline"
      ":online")
    (if (package-policy-frozen? policy)
      ":frozen"
      ":mutable")))

(defenum ResultPackagePolicy
  (Ok PackagePolicy)
  (Err String))

;: The policy for resolving again after the dependency worker maintained the
;: lock: `--update-lock` becomes a read of the lock the worker just wrote, so
;: the second pass cannot pick a newer commit or write the lock twice. Network
;: and source axes are kept.
(define (package-policy-after-worker [policy : (& PackagePolicy)]) : PackagePolicy
  (let
    [out : PackagePolicy (clone-package-policy policy)]
    (when (package-policy-update? policy) (set! out.lock (Default)))
    out))

;: Parse a `package-policy-name` spelling back. Only the combinations the CLI
;: produces are accepted: `frozen` comes only with `locked:offline`.
(define (package-policy-parse [text : (& str)]) : ResultPackagePolicy
  (for [index (iterator.range 0 12)]
    (let
      [policy : PackagePolicy
        (PackagePolicy
          (match (/ index 4)
            [0 (Default)]
            [1 (Locked)]
            [_ (Update)])
          (if (< (% index 4) 2)
            (Online)
            (Offline))
          (if (= (% index 2) 0)
            (Mutable)
            (Frozen)))]
      (when
        (and
          (or
            (not (package-policy-frozen? (& policy)))
            (and
              (package-policy-locked? (& policy))
              (package-policy-offline? (& policy))))
          (string.eq (& (package-policy-name (& policy))) text))
        (return (Ok policy)))))
  (Err (str_cat.str-cat-scoped "invalid package policy: " (string.copy text))))