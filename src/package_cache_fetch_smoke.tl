;; The real fetch transaction with a local, Git-free checkout transport.
(import build_cli_core as build)
(import package_cache_core as cache)
(import package_cache_inventory as inventory)
(import package_cache_transaction as tx)
(import package_git_fetch as git_fetch)
(import git_checkout_inventory_core as inv)
(import git_object_core as git)
(import package_policy_core as policy)
(import stdlib.fs_rooted as rooted)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)

(define fixture-remote : String
  "https://github.com/example/cache-fixture.git")
(define fixture-commit : String
  "ec9e3aa5960f02527116ea2a97423bb1d4997cd2")
(define fixture-manifest : String
  "(package (name \"inventory_fixture\") (version \"1\") (kind staticlib))\n")
(define fixture-raw : String
  "tree e833cba2b4c03063ff8c0a363260651868bf4fbf\nauthor Fixture <fixture@example.invalid> 100 +0000\ncommitter Fixture <fixture@example.invalid> 100 +0000\n\nfixture\n")
(define fixture-stop : tx.Checkpoint
  tx.Root)
(define fixture-abrupt-exit-status : i64
  47)
(define fixture-sentinel-name : String
  "abrupt-exit.sentinel")
(define fixture-sentinel-content : String
  "benign abrupt exit sentinel\n")

(define (fixture-cancel [checkpoint : tx.Checkpoint]) : bool
  (let
    [actual : String (tx.cancel-message checkpoint)]
    [wanted : String (tx.cancel-message fixture-stop)]
    (string.eq (& actual) (& wanted))))

(define (require [ok : bool] [message : (& str)]) : unit
  (unless ok (io.panic message)))

(define (expect-io [result : io.ResultIoUnit]) : unit
  (match result
    [(OkIoUnit) unit]
    [(ErrIoUnit error) (io.panic (& (io.error-message error)))]))

(define (fixture-populate
  [_alias : String]
  [dep : (& dependency build.BuildGitDependency)]
  [stage : String]
  [_dir : (& rooted.Directory)]
  [cancel : (-> tx.Checkpoint bool)]) : build.ResultBuildPackageCheckout
  (let
    [source : String (fs.path-join (& stage) "src")]
    [manifest : String
      (if (string.eq (& dep.pin-kind) "validation-error")
        "invalid fixture checkout"
        (string.copy (& fixture-manifest)))]
    (when
      (string.eq (& dep.pin-kind) "abrupt-exit")
      ;; The transaction has claimed `stage` before calling the populator. Exit
      ;; the whole process without unwinding so that the claimed stage and its
      ;; sentinel survive exactly as they would after a crash.
      (expect-io
        (cache.package-cache-write-file
          (& stage)
          (& fixture-sentinel-name)
          (& fixture-sentinel-content)))
      (io.platform-exit fixture-abrupt-exit-status))
    (expect-io (fs.try-mkdir (& source)))
    (try
      (build.build-package-cache-checkpoint
        cancel
        tx.Checkout
        "fixture"
        (& stage)))
    (expect-io
      (cache.package-cache-write-file
        (& source)
        "lib.tl"
        "(define (answer) : i64 42)\n"))
    (when
      (string.eq (& dep.pin-kind) "population-error")
      (return (Err (OperationalFailure "fixture population error"))))
    (expect-io
      (cache.package-cache-write-file (& stage) "typelisp.pkg" (& manifest)))
    (when
      (string.eq (& dep.pin-kind) "metadata-error")
      (expect-io
        (fs.try-mkdir
          (& (fs.path-join (& stage) (& inventory.package-cache-metadata-name))))))
    (when
      (string.eq (& dep.pin-kind) "marker-error")
      (expect-io
        (fs.try-mkdir
          (&
            (fs.path-join
              (& stage)
              (& inventory.package-cache-complete-marker-name))))))
    (Ok
      (git_fetch.Checkout
        (string.copy (& fixture-commit))
        (string.copy (& fixture-raw))
        (fixture-inventory)))))

(define (fixture-binary [hex : (& str)]) : String
  (match (git.git-object-id-from-hex (git.Sha1) hex)
    [(Ok id) id.binary]
    [(Err message) (io.panic (& message))]))

(define (fixture-inventory) : inv.GitCheckoutInventory
  (let
    [entries : (__tl_dyn-array inv.GitInventoryEntry)
      (__tl_make-array inv.GitInventoryEntry 3)]
    (set!
      (array-ref entries 0)
      (inv.GitInventoryEntry
        (inv.Directory)
        "src"
        (fixture-binary "7b8e19383ed3d4844b9414c85a8029d94858f90d")
        0))
    (set!
      (array-ref entries 1)
      (inv.GitInventoryEntry
        (inv.Regular)
        "src/lib.tl"
        (fixture-binary "cdcdc0d0e2b99f0cc778d401fcfa636a02dfa306")
        27))
    (set!
      (array-ref entries 2)
      (inv.GitInventoryEntry
        (inv.Regular)
        "typelisp.pkg"
        (fixture-binary "dc7768497192bea319b0e79bc584e02eb6841f2d")
        68))
    (inv.GitCheckoutInventory
      (git.Sha1)
      (fixture-binary (& fixture-commit))
      (fixture-binary "e833cba2b4c03063ff8c0a363260651868bf4fbf")
      entries)))

(define (fixture-fetch-with
  [root : (& str)]
  [mode : String]
  [cancel : (-> tx.Checkpoint bool)]
  [flag : (& str)]) : build.ResultBuildCachedGitCheckout
  (let
    [sources : cache.PackageSourceInputs (cache.package-source-inputs-empty)]
    [dep : build.BuildGitDependency
      (build.BuildGitDependency
        (string.copy (& fixture-remote))
        mode
        (string.copy (& fixture-commit)))]
    [fetch-policy : policy.PackagePolicy (policy.package-policy-default)]
    [_applied : String
      (if (string.eq flag "")
        ""
        (policy.package-policy-option! (&mut fetch-policy) flag))]
    [fetch : build.BuildPackageCacheFetch
      (build.BuildPackageCacheFetch fetch-policy cancel fixture-populate)]
    (build.build-fetch-github-dependency-cached
      (&mut sources)
      root
      "fixture"
      (& dep)
      (& fixture-commit)
      (& fetch))))

(define (fixture-fetch
  [root : (& str)]
  [mode : String]
  [cancel : (-> tx.Checkpoint bool)]) : build.ResultBuildCachedGitCheckout
  (fixture-fetch-with root mode cancel ""))

(define (fixture-abrupt-exit [root : (& str)]) : i64
  (match (fixture-fetch root "abrupt-exit" tx.never-cancelled)
    [(Err failure) (io.panic (& (build.build-package-render-failure failure)))]
    [(Ok _) (io.panic "cache fetch fixture: abrupt exit did not run")]))

(define (fixture-fetch-once [root : (& str)]) : i64
  (match (fixture-fetch root "rev" tx.never-cancelled)
    [(Err failure) (io.panic (& (build.build-package-render-failure failure)))]
    [(Ok checkout)
      (unless
        (string.eq (& checkout.commit) (& fixture-commit))
        (io.panic "cache fetch fixture: fetch observed the wrong commit"))
      0]))

(define (fixture-subprocess [mode : String] [root : String]) : i64
  (if (string.eq (& mode) "abrupt-exit")
    (fixture-abrupt-exit (& root))
    (if (string.eq (& mode) "fetch")
      (fixture-fetch-once (& root))
      (io.panic "cache fetch fixture: unknown mode\n"))))

(define (expect-empty-stage [path : (& str)]) : unit
  (match (fs.try-read-dir path)
    [(OkIoStringVector names)
      (require
        (= (fs.string-vector-len (& names)) 0)
        "fetch left a stage behind")]
    [(ErrIoStringVector (IoNotFound _)) unit]
    [(ErrIoStringVector error) (io.panic (& (io.error-message error)))]))

(define (expect-fetch-failure
  [base : (& str)]
  [label : (& str)]
  [mode : String]
  [cancel : (-> tx.Checkpoint bool)]
  [expected : (& str)]) : unit
  (let
    [root : String (fs.path-join base label)]
    [cache-root : String (cache.package-cache-default-root (& root))]
    [key : cache.PackageCacheKey
      (cache.PackageCacheKey
        (string.copy (& fixture-remote))
        (string.copy (& fixture-commit)))]
    [entry : String (cache.package-cache-entry-path (& cache-root) (& key))]
    (expect-io (fs.try-mkdir (& root)))
    (match (fixture-fetch (& root) mode cancel)
      [(Err failure)
        (let
          [message : String (build.build-package-render-failure failure)]
          (unless (string.contains (& message) expected) (io.panic (& message))))]
      [(Ok _) (io.panic "interrupted fetch returned success")])
    (expect-empty-stage (& (cache.package-cache-staging-root (& cache-root))))
    (require
      (not (io.file-exists? (string.copy (& entry))))
      "interrupted fetch exposed a cache entry")
    (match (fixture-fetch (& root) "rev" tx.never-cancelled)
      [(Err failure)
        (io.panic (& (build.build-package-render-failure failure)))]
      [(Ok checkout)
        (require
          (string.eq (& checkout.commit) (& fixture-commit))
          "wrong retry commit")])
    (match (cache.package-cache-entry-state (& entry) (& key))
      [(CompleteHit _) unit]
      [_ (io.panic "retry failed to publish a reusable entry")])
    (expect-empty-stage (& (cache.package-cache-staging-root (& cache-root))))))

(define (expect-policy-failure
  [root : (& str)]
  [flag : (& str)]
  [expected : (& str)]) : unit
  (match (fixture-fetch-with root "rev" tx.never-cancelled flag)
    [(Err failure)
      (let
        [message : String (build.build-package-render-failure failure)]
        (unless
          (and
            (string.contains (& message) expected)
            (string.contains (& message) (& fixture-commit))
            (string.contains (& message) "`fixture`")
            (not (string.contains (& message) (& fixture-remote))))
          (io.panic (& message))))]
    [(Ok _) (io.panic "policy fetch fixture: fetch succeeded")]))

;; `--offline` neither fetches a missing entry nor repairs a corrupt one, and
;; names alias, commit, and entry without the remote. `--frozen` creates no
;; cache root or entry, and replays a complete entry with its existing guard
;; and lease without changing the listing.
(define (fixture-policy-suite [base : (& str)]) : unit
  (let
    [root : String (fs.path-join base "policy")]
    [cache-root : String (cache.package-cache-default-root (& root))]
    [key : cache.PackageCacheKey
      (cache.PackageCacheKey
        (string.copy (& fixture-remote))
        (string.copy (& fixture-commit)))]
    [entry : String (cache.package-cache-entry-path (& cache-root) (& key))]
    (expect-io (fs.try-mkdir (& root)))
    (expect-policy-failure (& root) "--frozen" "is missing; --frozen")
    (require
      (not (io.file-exists? (string.copy (& cache-root))))
      "frozen fetch created the cache root")
    (expect-policy-failure (& root) "--offline" "is missing; --offline")
    (require
      (not (io.file-exists? (string.copy (& entry))))
      "offline fetch populated the cache")
    (match (fixture-fetch (& root) "rev" tx.never-cancelled)
      [(Err failure)
        (io.panic (& (build.build-package-render-failure failure)))]
      [(Ok _) unit])
    (let
      [parent : String (fs.dirname (& entry))]
      [before : String (fixture-listing (& parent))]
      (match (fixture-fetch-with (& root) "rev" tx.never-cancelled "--frozen")
        [(Err failure)
          (io.panic (& (build.build-package-render-failure failure)))]
        [(Ok checkout)
          (require
            (string.eq (& checkout.commit) (& fixture-commit))
            "frozen fetch observed the wrong commit")])
      (require
        (string.eq (& before) (& (fixture-listing (& parent))))
        "frozen fetch changed the cache listing"))
    (expect-io (fs.try-remove-file (& (fs.path-join (& entry) "src/lib.tl"))))
    (expect-policy-failure (& root) "--offline" "is corrupt")
    (require
      (io.file-exists? (string.copy (& entry)))
      "offline fetch moved a corrupt entry")))

(define (fixture-listing [path : (& str)]) : String
  (match (fs.try-read-dir path)
    [(OkIoStringVector names)
      (let
        [out : String ""]
        (for [index (iterator.range 0 (fs.string-vector-len (& names)))]
          (set!
            out
            (string.concat3-borrowed
              (& out)
              (& (fs.string-vector-get (& names) index ""))
              "\n")))
        out)]
    [(ErrIoStringVector error) (io.panic (& (io.error-message error)))]))

(define (fixture-suite) : i64
  (let
    [root : String
      (match (fs.try-create-temp-dir "typelisp-cache-fetch")
        [(OkIoString path) path]
        [(ErrIoString error) (io.panic (& (io.error-message error)))])]
    [phases : (Array tx.Checkpoint 13)
      (array
        tx.Root
        tx.DestinationParent
        tx.StagingParent
        tx.Begin
        tx.Populate
        tx.Checkout
        tx.ValidateCheckout
        tx.ValidateInventory
        tx.Metadata
        tx.Marker
        tx.ValidateStage
        tx.LockSlot
        tx.Rename)]
    (for [i (iterator.range 0 (array-length phases))]
      (let
        [phase : tx.Checkpoint (array-ref phases i)]
        [label : String (tx.cancel-message phase)]
        (set! fixture-stop phase)
        (expect-fetch-failure
          (& root)
          (& label)
          "rev"
          fixture-cancel
          (match phase
            [(or (Metadata) (Marker)) "interrupted"]
            [_ "cancelled"]))))
    (expect-fetch-failure
      (& root)
      "population-error"
      "population-error"
      tx.never-cancelled
      "fixture population error")
    (expect-fetch-failure
      (& root)
      "validation-error"
      "validation-error"
      tx.never-cancelled
      "checkout inventory:")
    (expect-fetch-failure
      (& root)
      "metadata-error"
      "metadata-error"
      tx.never-cancelled
      "write cache proof")
    (expect-fetch-failure
      (& root)
      "marker-error"
      "marker-error"
      tx.never-cancelled
      "write cache proof")
    (fixture-policy-suite (& root))
    42))

(define (main) : i64
  (let
    [argc : i64 (io.arg-count)]
    (if (= argc 1)
      (fixture-suite)
      (if (= argc 3)
        (fixture-subprocess (io.arg 1) (io.arg 2))
        (io.panic "cache fetch fixture: expected <mode> <root>\n")))))