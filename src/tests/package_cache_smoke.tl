;; package_cache_smoke.tl - Runnable package cache helper smoke.
(import package_cache_core as cache)
(import package_cache_transaction as tx)
(import stdlib.fs_rooted as rooted)
(import package_cache_inventory as proof)
(import git_checkout_inventory_core as inventory)
(import git_object_core as git)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.fs)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (package-cache-self-test))

(define (package-cache-parse-pin-kind [value : String]) : cache.ResultPackageCachePinKind
  (cond
    [(string.eq value "rev") (Ok (Rev))]
    [(string.eq value "tag") (Ok (Tag))]
    [(string.eq value "branch") (Ok (Branch))]
    [else
      (Err
        (str_cat.str-cat
          "package-cache: unsupported remote pin kind '"
          value
          "'"))]))

(define (package-cache-find-code-from
  [text : (& text str)]
  [needle : i64]
  [start : i64]) : i64
  (let
    [n : i64 (string.string-length text)]
    [i : i64 start]
    [found : i64 -1]
    (while (and (= found -1) (< i n))
      (if (= (cast (string.string-ref text i) : i64) needle)
        (set! found i)
        (+= i 1)))
    found))

(define (package-cache-parse-normalized-remote [dep : (& dep str)]) : cache.ResultPackageCacheRemoteSpec
  (let
    [n : i64 (string.string-length dep)]
    [hash : i64 (package-cache-find-code-from dep 35 0)]
    (if (or (<= hash 0) (>= hash (- n 1)))
      (Err "package-cache: remote dependency must be URL#rev|tag|branch=value")
      (let
        [url : String (string.substring dep 0 hash)]
        [fragment : String (string.substring dep (+ hash 1) (- n (+ hash 1)))]
        [eq : i64 (package-cache-find-code-from fragment 61 0)]
        [fragment-len : i64 (string.string-length fragment)]
        (if (or (<= eq 0) (>= eq (- fragment-len 1)))
          (Err
            "package-cache: remote dependency pin must be rev|tag|branch=value")
          (let
            [kind-text : String (string.substring fragment 0 eq)]
            [pin-value : String
              (string.substring fragment (+ eq 1) (- fragment-len (+ eq 1)))]
            (if (= (string.string-length pin-value) 0)
              (Err "package-cache: remote dependency pin must not be empty")
              (let
                [kind (try (package-cache-parse-pin-kind kind-text))]
                (Ok (cache.PackageCacheRemoteSpec url kind pin-value))))))))))

(define (package-cache-key-from-spec [spec : cache.PackageCacheRemoteSpec]) : cache.ResultPackageCacheKey
  (let
    [kind : cache.PackageCachePinKind spec.pin-kind]
    (match kind
      [(Rev)
        (let
          [commit : String spec.pin-value]
          (if (= (string.string-length commit) 0)
            (Err "package-cache: exact commit must not be empty")
            (Ok (cache.PackageCacheKey spec.url commit))))]
      [_
        (Err
          (str_cat.str-cat
            "package-cache: cache key requires exact rev pin, got "
            (cache.package-cache-pin-kind-name kind)
            ""))])))

(define (package-cache-key-from-normalized-remote [dep : String]) : cache.ResultPackageCacheKey
  (let
    [spec (try (package-cache-parse-normalized-remote dep))]
    (package-cache-key-from-spec spec)))

(define (package-cache-entry-reusable? [state : cache.PackageCacheEntryState]) : bool
  (match state
    [(CompleteHit _) true]
    [_ false]))

(define (package-cache-prepare-entry-dir
  [root : (& root str)]
  [key : (& key cache.PackageCacheKey)]) : io.ResultIoUnit
  (let
    [entry : String (cache.package-cache-entry-path root key)]
    (cache.package-cache-then-mkdir
      (cache.package-cache-prepare-entry-parents root)
      entry)))

(define (package-cache-parse-ok?
  [dep : String]
  [expected-url : String]
  [expected-kind : cache.PackageCachePinKind]
  [expected-pin : String]) : bool
  (match (package-cache-parse-normalized-remote dep)
    [(Err _) false]
    [(Ok spec)
      (and
        (string.eq spec.url expected-url)
        (cache.package-cache-pin-kind-eq? spec.pin-kind expected-kind)
        (string.eq spec.pin-value expected-pin))]))

(define (package-cache-parse-rejects? [dep : String]) : bool
  (match (package-cache-parse-normalized-remote dep)
    [(Err _) true]
    [(Ok _) false]))

(define (package-cache-key-ok? [dep : String] [expected-commit : String]) : bool
  (match (package-cache-key-from-normalized-remote dep)
    [(Err _) false]
    [(Ok key) (string.eq key.commit expected-commit)]))

(define (package-cache-key-rejects? [dep : String]) : bool
  (match (package-cache-key-from-normalized-remote dep)
    [(Err _) true]
    [(Ok _) false]))

(define (package-cache-state-complete? [state : cache.PackageCacheEntryState]) : bool
  (match state
    [(CompleteHit _) true]
    [_ false]))

(define (package-cache-state-miss? [state : cache.PackageCacheEntryState]) : bool
  (match state
    [(Miss _) true]
    [_ false]))

(define (package-cache-state-partial? [state : cache.PackageCacheEntryState]) : bool
  (match state
    [(PartialOrCorrupt _ _) true]
    [_ false]))

(define (package-cache-expect-key [dep : String]) : cache.PackageCacheKey
  (match (package-cache-key-from-normalized-remote dep)
    [(Ok key) key]
    [(Err message) (io.panic message)]))

(define (package-cache-expect-ok [result : io.ResultIoUnit] [message : String]) : unit
  (match result
    [(OkIoUnit) unit]
    [(ErrIoUnit error)
      (io.panic (str_cat.str-cat message (io.error-message error)))]))

(define (package-cache-expect-temp [result : io.ResultIoString]) : String
  (match result
    [(OkIoString value) value]
    [(ErrIoString error)
      (io.panic
        (str_cat.str-cat
          "package-cache: temp dir failed: "
          (io.error-message error)))]))

(define (package-cache-pure-self-test-ok?) : bool
  (let
    [dep-a : String "https://github.com/owner/repo.git#rev=abc123"]
    [dep-b : String "https://github.com/owner/repo.git#rev=def456"]
    [dep-c : String "https://github.com/owner/other.git#rev=abc123"]
    [key-a : cache.PackageCacheKey
      (package-cache-expect-key (string.copy (& dep-a)))]
    [key-b : cache.PackageCacheKey (package-cache-expect-key dep-b)]
    [key-c : cache.PackageCacheKey (package-cache-expect-key dep-c)]
    [dot-key : cache.PackageCacheKey
      (package-cache-expect-key "https://github.com/owner/repo.git#rev=..")]
    [root : String "root"]
    [path-a : String (cache.package-cache-entry-path root (& key-a))]
    [path-a-again : String (cache.package-cache-entry-path root (& key-a))]
    [path-b : String (cache.package-cache-entry-path root (& key-b))]
    [path-c : String (cache.package-cache-entry-path root (& key-c))]
    [path-dot : String (cache.package-cache-entry-path root (& dot-key))]
    [parent-segment : String ".."]
    [stage-root : String (cache.package-cache-staging-root (& root))]
    (and
      (package-cache-parse-ok?
        (string.copy (& dep-a))
        "https://github.com/owner/repo.git"
        (Rev)
        "abc123")
      (package-cache-parse-ok?
        "https://github.com/owner/repo.git#tag=v1.0.0"
        "https://github.com/owner/repo.git"
        (Tag)
        "v1.0.0")
      (package-cache-parse-ok?
        "https://github.com/owner/repo.git#branch=main"
        "https://github.com/owner/repo.git"
        (Branch)
        "main")
      (package-cache-parse-rejects? "https://github.com/owner/repo.git")
      (package-cache-parse-rejects?
        "https://github.com/owner/repo.git#sha=abc123")
      (package-cache-key-ok? dep-a "abc123")
      (package-cache-key-rejects?
        "https://github.com/owner/repo.git#tag=v1.0.0")
      (string.eq path-a path-a-again)
      (not (string.eq path-a path-b))
      (not (string.eq path-a path-c))
      (not (string.contains (& path-dot) (& parent-segment)))
      (not
        (string.eq stage-root (cache.package-cache-entry-path root (& key-a)))))))

(define (package-cache-fixture-binary [hex : (& str)]) : String
  (match (git.git-object-id-from-hex (git.Sha1) hex)
    [(Ok id) id.binary]
    [(Err message) (io.panic (& message))]))

(define (package-cache-fixture-inventory [commit : (& str)]) : inventory.GitCheckoutInventory
  (let
    [entries : (__tl_dyn-array inventory.GitInventoryEntry)
      (__tl_make-array inventory.GitInventoryEntry 3)]
    (set!
      (array-ref entries 0)
      (inventory.GitInventoryEntry
        (inventory.Directory)
        "src"
        (package-cache-fixture-binary
          "c21b2b64943bc265f7466fdf531d105376150bd2")
        0))
    (set!
      (array-ref entries 1)
      (inventory.GitInventoryEntry
        (inventory.Regular)
        "src/leaf"
        (package-cache-fixture-binary
          "b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0")
        5))
    (set!
      (array-ref entries 2)
      (inventory.GitInventoryEntry
        (inventory.Regular)
        "typelisp.pkg"
        (package-cache-fixture-binary
          "dc7768497192bea319b0e79bc584e02eb6841f2d")
        68))
    (inventory.GitCheckoutInventory
      (git.Sha1)
      (package-cache-fixture-binary commit)
      (package-cache-fixture-binary "1588cb5c17f5a41f720bc67daa296d638ec51ac6")
      entries)))

(define (package-cache-write-fixture
  [root : (& str)]
  [key : (& cache.PackageCacheKey)]) : io.ResultIoUnit
  (let
    [manifest : String
      "(package (name \"inventory_fixture\") (version \"1\") (kind staticlib))\n"]
    [raw : String
      "tree 1588cb5c17f5a41f720bc67daa296d638ec51ac6\nauthor Fixture <fixture@example.invalid> 100 +0000\ncommitter Fixture <fixture@example.invalid> 100 +0000\n\nfixture\n"]
    [decoded : inventory.GitCheckoutInventory
      (package-cache-fixture-inventory (& key.commit))]
    [encoded : String
      (match (inventory.git-inventory-encode (& decoded))
        [(Ok value) value]
        [(Err message) (io.panic message)])]
    [_ (try (fs.try-mkdir (& (fs.path-join root "src"))))]
    [_ (try (cache.package-cache-write-file root "src/leaf" "hello"))]
    [_ (try (cache.package-cache-write-file root "typelisp.pkg" (& manifest)))]
    (cache.package-cache-write-complete-marker
      root
      key
      (& raw)
      (& encoded)
      (lambda ([_phase : cache.CompletionWrite]) : bool
        false))))

(define (transaction-admit
  [candidate : (& str)]
  [key : (& cache.PackageCacheKey)]) : tx.Admission
  (match (cache.package-cache-verify-entry candidate key)
    [(Ok proof) (Admitted proof)]
    [(Err failure)
      (let
        [message (proof.verification-message (& failure) (& failure.path))]
        (if failure.unavailable
          (Unavailable message)
          (Invalid message)))]))

(define (transaction-winner-unavailable
  [candidate : (& str)]
  [key : (& cache.PackageCacheKey)]) : tx.Admission
  (let
    [name : String (fs.basename candidate)]
    (if (string.eq (& name) "slot")
      (Unavailable "fixture read failure")
      (transaction-admit candidate key))))

(define (transaction-require [condition : bool] [message : (& str)]) : unit
  (unless condition (io.panic message)))

(define (transaction-stage [parent : (& rooted.Directory)] [path : (& str)]) : tx.Stage
  (match (tx.begin parent path tx.never-cancelled)
    [(Ok attempt) attempt]
    [(Err reason) (io.panic (& reason))]))

(define (transaction-finish
  [stage : (&mut tx.Stage)]
  [parent : (& rooted.Directory)]) : unit
  (let
    [reason : String (tx.finish! stage parent)]
    (unless (string.eq (& reason) "") (io.panic (& reason)))))

(define (transaction-read-file [path : String]) : String
  (let
    [content : byte_buf.ByteBuf (io.read-file path)]
    (byte_buf.bytes-to-string (byte_buf.as-bytes (& content)))))

(define repair-quarantine-started : bool
  false)

(define (cancel-rename-after-quarantine [phase : tx.Checkpoint]) : bool
  (match phase
    [(Quarantine)
      (set! repair-quarantine-started true)
      false]
    [(Rename) repair-quarantine-started]
    [_ false]))

(define (transaction-repair
  [staging : (& rooted.Directory)]
  [staging-path : (& str)]
  [destination : (& rooted.Directory)]
  [destination-path : (& str)]
  [key : (& cache.PackageCacheKey)]) : unit
  (let
    [entry : String (fs.path-join destination-path "repair")]
    [first-backup : String (fs.path-join destination-path "repair.corrupt.1")]
    [backup : String (fs.path-join destination-path "repair.corrupt.2")]
    (package-cache-expect-ok
      (fs.try-mkdir (& entry))
      "create incomplete entry: ")
    (package-cache-expect-ok
      (cache.package-cache-write-file (& entry) "original" "corrupt")
      "write incomplete entry: ")
    (package-cache-expect-ok
      (cache.package-cache-write-file
        destination-path
        "repair.corrupt.1"
        "older backup")
      "write prior backup: ")
    (with
      ([stage (transaction-stage staging staging-path) tx.drop-stage])
      (let
        [stage-path : String (string.copy (tx.stage-path (& stage)))]
        (package-cache-expect-ok
          (package-cache-write-fixture (& stage-path) key)
          "write repair stage: ")
        (match (tx.publish!
          (&mut stage)
          staging
          destination
          destination-path
          "repair"
          key
          (lambda ([phase : tx.Checkpoint]) : bool
            (match phase
              [(Quarantine) true]
              [_ false]))
          transaction-admit)
          [(Err message)
            (transaction-require
              (string.contains (& message) "cancelled before quarantine")
              (& message))]
          [(Ok _) (io.panic "cancelled repair published")])
        (transaction-require
          (io.file-exists? (string.copy (& entry)))
          "quarantine moved the entry after cancellation")
        (transaction-require
          (not (io.file-exists? (string.copy (& backup))))
          "unexpected backup before quarantine")
        (set! repair-quarantine-started false)
        (match (tx.publish!
          (&mut stage)
          staging
          destination
          destination-path
          "repair"
          key
          cancel-rename-after-quarantine
          transaction-admit)
          [(Err message)
            (transaction-require
              (string.contains (& message) "cancelled")
              (& message))]
          [(Ok _) (io.panic "repair published after cancellation")])
        (transaction-finish (&mut stage) staging)
        (transaction-require
          (not (io.file-exists? (string.copy (& entry))))
          "repair left a visible incomplete slot")
        (transaction-require
          (not (io.file-exists? stage-path))
          "repair stage was not cleaned")
        (transaction-require
          (string.eq (transaction-read-file first-backup) "older backup")
          "quarantine overwrote an older backup")
        (transaction-require
          (string.eq
            (transaction-read-file (fs.path-join (& backup) "original"))
            "corrupt")
          "quarantine lost the incomplete entry")))
    (with
      ([retry (transaction-stage staging staging-path) tx.drop-stage])
      (package-cache-expect-ok
        (package-cache-write-fixture (tx.stage-path (& retry)) key)
        "write retry stage: ")
      (match (tx.publish!
        (&mut retry)
        staging
        destination
        destination-path
        "repair"
        key
        tx.never-cancelled
        transaction-admit)
        [(Ok result)
          (match result.outcome
            [(Published) unit]
            [(ReusedWinner) (io.panic "empty slot unexpectedly reused")])]
        [(Err reason) (io.panic (& reason))])
      (transaction-finish (&mut retry) staging))
    (match (transaction-admit (& entry) key)
      [(Admitted _) unit]
      [_ (io.panic "repair retry did not publish an admitted entry")])))

(define (transaction-abandon [staging-path : (& str)] [name : (& str)]) : String
  (let
    [path : String (fs.path-join staging-path name)]
    (package-cache-expect-ok (fs.try-mkdir (& path)) "create stage: ")
    (package-cache-expect-ok
      (cache.package-cache-write-file (& path) "partial" "fixture")
      "write stage: ")
    path))

;; A lease file that nothing locks is what a killed process leaves. Claiming a
;; stage removes exactly those stages: a live one and one without a lease,
;; which an older compiler may still be filling, both stay.
(define (transaction-sweep
  [staging : (& rooted.Directory)]
  [staging-path : (& str)]) : unit
  (let
    [abandoned : String (transaction-abandon staging-path "dep-0-1")]
    [unleased : String (transaction-abandon staging-path "dep-0-2")]
    [lease : String (cache.package-cache-lease-path (& abandoned))]
    (package-cache-expect-ok
      (cache.package-cache-write-file staging-path "dep-0-1.lease" "")
      "write lease: ")
    (with
      ([live (transaction-stage staging staging-path) tx.drop-stage])
      (let
        [live-path : String (string.copy (tx.stage-path (& live)))]
        (transaction-require
          (and
            (not (io.file-exists? (string.copy (& abandoned))))
            (not (io.file-exists? (string.copy (& lease)))))
          "an abandoned stage was not removed")
        (with
          ([next (transaction-stage staging staging-path) tx.drop-stage])
          (transaction-require
            (and
              (io.file-exists? (string.copy (& live-path)))
              (io.file-exists? (string.copy (& unleased))))
            "a stage that may be live was removed")
          (transaction-finish (&mut next) staging))
        (transaction-finish (&mut live) staging)
        (transaction-require
          (and
            (not (io.file-exists? (string.copy (& live-path))))
            (not
              (io.file-exists? (cache.package-cache-lease-path (& live-path)))))
          "a finished stage left its lease behind")))
    (match (rooted.remove-entry-tree! staging "dep-0-2")
      [status
        (transaction-require
          (rooted.ok? status.operation)
          "remove the unleased fixture stage")])))

(define changed-path : String
  "")
(define change-on-repair : bool
  false)

(define (change-stage-at-checkpoint [phase : tx.Checkpoint]) : bool
  (when
    (match phase
      [(LockSlot) (not change-on-repair)]
      [(Quarantine) change-on-repair]
      [_ false])
    (package-cache-expect-ok
      (cache.package-cache-write-file (& changed-path) "src/leaf" "world")
      "change staged file: "))
  false)

(define (transaction-changed-stage
  [staging : (& rooted.Directory)]
  [staging-path : (& str)]
  [destination : (& rooted.Directory)]
  [destination-path : (& str)]
  [key : (& cache.PackageCacheKey)]
  [repair : bool]) : unit
  (let
    [slot : String
      (if repair
        "changed-repair"
        "changed")]
    [entry : String (fs.path-join destination-path (& slot))]
    (when
      repair
      (package-cache-expect-ok
        (fs.try-mkdir (& entry))
        "create incomplete winner: "))
    (with
      ([stage (transaction-stage staging staging-path) tx.drop-stage])
      (let
        [path : String (string.copy (tx.stage-path (& stage)))]
        (set! changed-path (string.copy (& path)))
        (set! change-on-repair repair)
        (package-cache-expect-ok
          (package-cache-write-fixture (& path) key)
          "write stage: ")
        (match (tx.publish!
          (&mut stage)
          staging
          destination
          destination-path
          (& slot)
          key
          change-stage-at-checkpoint
          transaction-admit)
          [(Ok _) (io.panic "published a changed nested file")]
          [(Err message)
            (transaction-require
              (string.contains (& message) "src/leaf")
              (& message))])
        (transaction-finish (&mut stage) staging)
        (transaction-require
          (not (io.file-exists? path))
          "failed stage remained")
        (transaction-require
          (not (io.file-exists? entry))
          "changed stage was visible")))))

(define admission-cancelled : bool
  false)

(define (cancel-during-admission
  [candidate : (& str)]
  [key : (& cache.PackageCacheKey)]) : tx.Admission
  (let
    [admission : tx.Admission (transaction-admit candidate key)]
    (set! admission-cancelled true)
    admission))

(define (transaction-cancel-during-admission
  [staging : (& rooted.Directory)]
  [staging-path : (& str)]
  [destination : (& rooted.Directory)]
  [destination-path : (& str)]
  [key : (& cache.PackageCacheKey)]) : unit
  (with
    ([stage (transaction-stage staging staging-path) tx.drop-stage])
    (let
      [path : String (string.copy (tx.stage-path (& stage)))]
      (package-cache-expect-ok
        (package-cache-write-fixture (& path) key)
        "write stage: ")
      (set! admission-cancelled false)
      (match (tx.publish!
        (&mut stage)
        staging
        destination
        destination-path
        "cancelled"
        key
        (lambda ([_phase : tx.Checkpoint]) : bool
          admission-cancelled)
        cancel-during-admission)
        [(Ok _) (io.panic "published after cancellation during admission")]
        [(Err reason)
          (transaction-require
            (string.contains (& reason) "cancelled")
            (& reason))])
      (transaction-finish (&mut stage) staging)
      (transaction-require
        (not (io.file-exists? path))
        "cancelled stage remained")
      (transaction-require
        (not (io.file-exists? (fs.path-join destination-path "cancelled")))
        "cancelled stage was visible"))))

(define (transaction-exercise
  [root-path : (& str)]
  [root : (& rooted.Directory)]
  [key : (& cache.PackageCacheKey)]) : unit
  (let
    [staging-path : String (fs.path-join root-path "attempts")]
    [destination-path : String (fs.path-join root-path "slots")]
    [entry : String (fs.path-join (& destination-path) "slot")]
    (with
      ([staging (tx.open-parent root "attempts") rooted.drop-directory]
        [destination (tx.open-parent root "slots") rooted.drop-directory])
      (with
        ([first (transaction-stage (& staging) (& staging-path)) tx.drop-stage]
          [second
            (transaction-stage (& staging) (& staging-path))
            tx.drop-stage])
        (let
          [first-path : String (string.copy (tx.stage-path (& first)))]
          [second-path : String (string.copy (tx.stage-path (& second)))]
          (transaction-require
            (not (string.eq (& first-path) (& second-path)))
            "active attempts must acquire different directories")
          (package-cache-expect-ok
            (package-cache-write-fixture (& first-path) key)
            "write first stage: ")
          (package-cache-expect-ok
            (package-cache-write-fixture (& second-path) key)
            "write second stage: ")
          ;; Keep the tracked proof identical and exercise deep untracked build
          ;; output in the stage which will lose the slot.
          (let
            [path : String (fs.path-join (& second-path) "target")]
            [depth : i64 0]
            (package-cache-expect-ok
              (fs.try-mkdir (& path))
              "create build output fixture: ")
            (while (< depth 65)
              (set! path (fs.path-join (& path) "d"))
              (package-cache-expect-ok
                (fs.try-mkdir (& path))
                "create deep stage directory: ")
              (+= depth 1))
            (package-cache-expect-ok
              (cache.package-cache-write-file (& path) "leaf" "payload")
              "write deep leaf: "))
          (match (tx.publish!
            (&mut first)
            (& staging)
            (& destination)
            (& destination-path)
            "slot"
            key
            tx.never-cancelled
            transaction-admit)
            [(Ok publication)
              (match publication.outcome
                [(Published) unit]
                [_ (io.panic "first stage did not publish")])]
            [(Err reason) (io.panic (& reason))])
          (transaction-finish (&mut first) (& staging))
          (match (tx.publish!
            (&mut second)
            (& staging)
            (& destination)
            (& destination-path)
            "slot"
            key
            (lambda ([phase : tx.Checkpoint]) : bool
              (match phase
                [(ValidateWinner) true]
                [_ false]))
            transaction-admit)
            [(Err reason)
              (transaction-require
                (string.contains
                  (& reason)
                  "cancelled before winner validation")
                (& reason))]
            [_ (io.panic "cancelled winner validation reused an entry")])
          (match (tx.publish!
            (&mut second)
            (& staging)
            (& destination)
            (& destination-path)
            "slot"
            key
            (lambda ([phase : tx.Checkpoint]) : bool
              (match phase
                [(ReuseWinner) true]
                [_ false]))
            transaction-admit)
            [(Err reason)
              (transaction-require
                (string.contains (& reason) "cancelled before winner reuse")
                (& reason))]
            [_ (io.panic "cancelled winner reuse succeeded")])
          (match (tx.publish!
            (&mut second)
            (& staging)
            (& destination)
            (& destination-path)
            "slot"
            key
            tx.never-cancelled
            transaction-winner-unavailable)
            [(Err reason)
              (transaction-require
                (string.eq
                  (& reason)
                  "cache publish race: could not validate winner: fixture read failure")
                "winner I/O failure was flattened")]
            [_ (io.panic "unreadable winner was reused or moved")])
          (match (tx.publish!
            (&mut second)
            (& staging)
            (& destination)
            (& destination-path)
            "slot"
            key
            tx.never-cancelled
            transaction-admit)
            [(Ok publication)
              (match publication.outcome
                [(ReusedWinner) unit]
                [_ (io.panic "second stage did not reuse winner")])]
            [(Err reason) (io.panic (& reason))])
          (transaction-finish (&mut second) (& staging))
          (transaction-require
            (and
              (not (io.file-exists? first-path))
              (not (io.file-exists? second-path)))
            "a finished stage remained in the staging namespace")))
      (with
        ([failed (transaction-stage (& staging) (& staging-path)) tx.drop-stage])
        (let
          [path : String (string.copy (tx.stage-path (& failed)))]
          [nested : String (fs.path-join (& path) "nested")]
          (package-cache-expect-ok
            (fs.try-mkdir (& nested))
            "create nested stage directory: ")
          (package-cache-expect-ok
            (cache.package-cache-write-file (& nested) "partial" "fixture")
            "write partial stage: ")
          (match (cache.package-cache-write-file
            (& path)
            "unavailable/proof"
            "fixture")
            [(ErrIoUnit _) unit]
            [_ (io.panic "the injected stage write should fail")])
          (match (tx.publish!
            (&mut failed)
            (& staging)
            (& destination)
            (& destination-path)
            "never-published"
            key
            tx.never-cancelled
            transaction-admit)
            [(Err _) unit]
            [_ (io.panic "incomplete stage was published")])
          (transaction-finish (&mut failed) (& staging))
          (transaction-require
            (not (io.file-exists? path))
            "failed attempt was left behind")
          (transaction-require
            (not
              (io.file-exists?
                (fs.path-join (& destination-path) "never-published")))
            "failed attempt exposed a final path")))
      (transaction-cancel-during-admission
        (& staging)
        (& staging-path)
        (& destination)
        (& destination-path)
        key)
      (transaction-changed-stage
        (& staging)
        (& staging-path)
        (& destination)
        (& destination-path)
        key
        false)
      (transaction-changed-stage
        (& staging)
        (& staging-path)
        (& destination)
        (& destination-path)
        key
        true)
      (transaction-sweep (& staging) (& staging-path))
      (transaction-repair
        (& staging)
        (& staging-path)
        (& destination)
        (& destination-path)
        key)
      (match (transaction-admit (& entry) key)
        [(Admitted _) unit]
        [_ (io.panic "the earlier winner was lost")]))))

(define (package-cache-filesystem-self-test-ok?) : bool
  (let
    [temp-prefix : String "typelisp-package-cache"]
    [root : String
      (package-cache-expect-temp (fs.try-create-temp-dir (& temp-prefix)))]
    [key : cache.PackageCacheKey
      (package-cache-expect-key "https://github.com/owner/repo.git#rev=abc123")]
    [missing : String (cache.package-cache-entry-path root (& key))]
    [complete-key : cache.PackageCacheKey
      (package-cache-expect-key
        "https://github.com/owner/repo.git#rev=b921d026e0289e054b417ce7dcbab47c4985a484")]
    [partial-key : cache.PackageCacheKey
      (package-cache-expect-key "https://github.com/owner/repo.git#rev=feed01")]
    [mismatch-key : cache.PackageCacheKey
      (package-cache-expect-key "https://github.com/owner/repo.git#rev=bad999")]
    [wrong-key : cache.PackageCacheKey
      (package-cache-expect-key "https://github.com/owner/repo.git#rev=other")]
    [complete : String (cache.package-cache-entry-path root (& complete-key))]
    [partial : String (cache.package-cache-entry-path root (& partial-key))]
    [mismatch : String (cache.package-cache-entry-path root (& mismatch-key))]
    [partial-metadata-path : String (cache.package-cache-metadata-path partial)]
    [mismatch-metadata-path : String
      (cache.package-cache-metadata-path mismatch)]
    [mismatch-marker-path : String
      (cache.package-cache-complete-marker-path mismatch)]
    [partial-metadata : String
      (cache.package-cache-metadata-content (& partial-key) "")]
    [wrong-metadata : String
      (cache.package-cache-metadata-content (& wrong-key) "")]
    [marker : String (cache.package-cache-complete-marker-content)]
    (package-cache-expect-ok
      (package-cache-prepare-entry-dir root (& complete-key))
      "prepare complete entry: ")
    (package-cache-expect-ok
      (package-cache-write-fixture (& complete) (& complete-key))
      "write complete marker: ")
    (package-cache-expect-ok
      (package-cache-prepare-entry-dir root (& partial-key))
      "prepare partial entry: ")
    (package-cache-expect-ok
      (io.try-write-file
        (& partial-metadata-path)
        (byte_buf.str-as-bytes (& partial-metadata)))
      "write partial metadata: ")
    (package-cache-expect-ok
      (package-cache-prepare-entry-dir root (& mismatch-key))
      "prepare mismatch entry: ")
    (package-cache-expect-ok
      (io.try-write-file
        (& mismatch-metadata-path)
        (byte_buf.str-as-bytes (& wrong-metadata)))
      "write mismatch metadata: ")
    (package-cache-expect-ok
      (io.try-write-file
        (& mismatch-marker-path)
        (byte_buf.str-as-bytes (& marker)))
      "write mismatch marker: ")
    (with
      ([anchor
          (rooted.open-root (& root) rooted.never-cancelled)
          rooted.drop-directory])
      (transaction-exercise (& root) (& anchor) (& complete-key)))
    (and
      (package-cache-state-miss?
        (cache.package-cache-entry-state missing (& key)))
      (package-cache-state-complete?
        (cache.package-cache-entry-state complete (& complete-key)))
      (package-cache-entry-reusable?
        (cache.package-cache-entry-state complete (& complete-key)))
      (package-cache-state-partial?
        (cache.package-cache-entry-state partial (& partial-key)))
      (not
        (package-cache-entry-reusable?
          (cache.package-cache-entry-state partial (& partial-key))))
      (package-cache-state-partial?
        (cache.package-cache-entry-state mismatch (& mismatch-key))))))

(define (package-cache-self-test) : i64
  (if (and
    (package-cache-pure-self-test-ok?)
    (package-cache-filesystem-self-test-ok?))
    42
    (io.panic "package-cache: self-test mismatch")))

(test
  package-cache-canonical-commits
  (if (and
    (cache.package-cache-canonical-commit?
      "0123456789abcdef0123456789abcdef01234567")
    (cache.package-cache-canonical-commit?
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
    (not (cache.package-cache-canonical-commit? ""))
    (not (cache.package-cache-canonical-commit? "main"))
    (not
      (cache.package-cache-canonical-commit?
        "0123456789abcdef0123456789abcdef0123456"))
    (not
      (cache.package-cache-canonical-commit?
        "0123456789abcdef0123456789abcdef012345678"))
    (not
      (cache.package-cache-canonical-commit?
        "0123456789ABCDEF0123456789abcdef01234567"))
    (not
      (cache.package-cache-canonical-commit?
        "g123456789abcdef0123456789abcdef01234567"))
    (not
      (cache.package-cache-canonical-commit?
        "0123456789abcdef0123456789abcdef01234567\n")))
    unit
    (io.panic "package-cache: canonical commit admission mismatch")))

(test
  package-cache-parse-key-and-paths
  (if (package-cache-pure-self-test-ok?)
    unit
    (io.panic "package-cache: pure inline test mismatch")))