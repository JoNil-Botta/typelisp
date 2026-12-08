;; package_cache_prune_tests.tl - Dry-run determinism, lease skips, journal
;; recovery at every fault point, purge ownership and restore refusal.
(import package_cache_core as cache)
(import package_cache_prune as prune)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as names)

(define (slot [letter : (& str)]) : String
  (let
    [out : String ""]
    (for [_ (iterator.range 0 64)]
      (set! out (str_cat.str-cat out (string.copy letter))))
    out))

(define (ok! [result : io.ResultIoUnit] [context : (& str)]) : unit
  (match result
    [(OkIoUnit) unit]
    [(ErrIoUnit error)
      (io.panic
        (str_cat.str-cat (string.copy context) ": " (io.error-message error)))]))

;; A cache root whose git directory holds the named slots, each with a file.
(define (fixture [label : (& str)] [slots : (& slots names.Vec)]) : String
  (let
    [_ (ok! (fs.try-mkdir-if-missing "target/exp") "mkdir target/exp")]
    [root : String
      (match (fs.try-create-temp-dir-in "target/exp" label)
        [(OkIoString path) path]
        [(ErrIoString error) (io.panic (io.error-message error))])]
    [git : String (fs.path-join (& root) "git")]
    (ok! (fs.try-mkdir (& git)) "mkdir git")
    (for [name (names.view slots)]
      (let
        [entry : String (fs.path-join (& git) name)]
        (ok! (fs.try-mkdir (& entry)) "mkdir entry")
        (ok!
          (io.try-write-file
            (& (fs.path-join (& entry) "src.tl"))
            (byte_buf.str-as-bytes "(define (x) : i64 1)\n"))
          "write entry")))
    root))

(define (exists? [path : (& str)]) : bool
  (match (io.try-file-exists? path)
    [(OkIoBool present) present]
    [(ErrIoBool _) false]))

(define (fails-at [target : prune.Step]) : (-> prune.Step bool)
  (match target
    [(Intent)
      (lambda ([step : prune.Step]) : bool
        (match step
          [(Intent) true]
          [_ false]))]
    [(Move)
      (lambda ([step : prune.Step]) : bool
        (match step
          [(Move) true]
          [_ false]))]
    [(Marked)
      (lambda ([step : prune.Step]) : bool
        (match step
          [(Marked) true]
          [_ false]))]
    [(Restore)
      (lambda ([step : prune.Step]) : bool
        (match step
          [(Restore) true]
          [_ false]))]
    [(Purge)
      (lambda ([step : prune.Step]) : bool
        (match step
          [(Purge) true]
          [_ false]))]))

(define (two-slots) : names.Vec
  (let
    [slots : names.Vec (names.new)]
    (names.push-ref! (&mut slots) (slot "a"))
    (names.push-ref! (&mut slots) (slot "c"))
    (names.push-ref! (&mut slots) (slot "b"))
    slots))

(define (only-a) : names.Vec
  (let
    [referenced : names.Vec (names.new)]
    (names.push-ref! (&mut referenced) (slot "a"))
    referenced))

;; The token is the last field of the first `pruned` row.
(define (first-token [text : (& str)]) : String
  (let
    [start : i64 (+ (string.string-length "pruned ") 65)]
    [end : i64 (string.index-of-byte text start (cast '\n' : u8))]
    (if (and (string.is-string-prefix-at text "pruned " 0) (> end start))
      (string.substring text start (- end start))
      "")))

(test
  package-cache-prune-token-and-generation-names
  (for [good (array "1-2" "123456-64")]
    (test.assert-true (prune.token? good) "token accepted"))
  (for [bad (array "" "-1" "1-" "a-1" "1-2-3" "../1-2" "1-2/x" "1")]
    (test.assert-true (not (prune.token? bad)) "malformed token rejected"))
  (test.assert-true
    (prune.generation-name? (& (prune.generation-name (& (slot "a")) "7-1")))
    "generation name accepted")
  (test.assert-true
    (not (prune.generation-name? (& (str_cat.str-cat (slot "a") ".pruned.x"))))
    "generation token checked"))

(test
  package-cache-prune-dry-run-is-read-only-and-deterministic
  (let
    [slots : names.Vec (two-slots)]
    [root : String (fixture "prune-plan" (& slots))]
    [git : String (fs.path-join (& root) "git")]
    [_
      (ok! (fs.try-mkdir (& (fs.path-join (& git) "not-a-slot"))) "mkdir junk")]
    [referenced : names.Vec (only-a)]
    [first : prune.Report (prune.plan (& git) (& referenced))]
    [second : prune.Report (prune.plan (& git) (& referenced))]
    (test.assert-string-eq
      (& first.text)
      (&
        (str_cat.str-cat
          "candidate "
          (slot "b")
          " unreferenced\ncandidate "
          (slot "c")
          " unreferenced\n"))
      "sorted unreferenced candidates")
    (test.assert-string-eq (& first.text) (& second.text) "deterministic")
    (test.assert-true
      (not (exists? (& (fs.path-join (& root) "prune.lock"))))
      "dry run takes no guard")
    (test.assert-true
      (not (exists? (& (fs.path-join (& root) "prune"))))
      "dry run writes no journal")))

(test
  package-cache-prune-skips-live-lease-and-referenced-rows
  (let
    [slots : names.Vec (two-slots)]
    [root : String (fixture "prune-lease" (& slots))]
    [git : String (fs.path-join (& root) "git")]
    [b : String (fs.path-join (& git) (& (slot "b")))]
    [reader : fs.FsFileLock
      (match (fs.file-lock-acquire-shared
        (& (str_cat.str-cat (string.copy (& b)) ".lease")))
        [(OkFsFileLock lock) lock]
        [(ErrFsFileLock error) (io.panic (io.error-message error))])]
    [held : prune.Report
      (prune.run (& root) (Apply (only-a)) prune.never-fails)]
    (test.assert-true held.ok "apply succeeds with a live reader")
    (test.assert-true
      (string.contains
        (& held.text)
        (& (str_cat.str-cat "skipped " (slot "b") " in-use\n")))
      "live reader skipped")
    (test.assert-true (exists? (& b)) "leased entry stays")
    (test.assert-true
      (not (exists? (& (fs.path-join (& git) (& (slot "c"))))))
      "unleased entry moved")
    (test.assert-true
      (exists? (& (fs.path-join (& git) (& (slot "a")))))
      "referenced entry stays")
    (match (fs.file-lock-release reader)
      [(OkIoUnit) unit]
      [(ErrIoUnit error) (io.panic (io.error-message error))])
    (let
      [released : prune.Report
        (prune.run (& root) (Apply (only-a)) prune.never-fails)]
      (test.assert-true
        (string.is-string-prefix-at (& released.text) "pruned " 0)
        "released entry pruned")
      (test.assert-true (not (exists? (& b))) "released entry moved")
      (test.assert-true
        (exists? (& (str_cat.str-cat (string.copy (& b)) ".lease")))
        "lease file kept"))))

(test
  package-cache-prune-recovers-every-interrupted-step
  (for [step (array prune.Intent prune.Move prune.Marked)]
    (let
      [slots : names.Vec (names.new)]
      [_ (names.push-ref! (&mut slots) (slot "d"))]
      [root : String (fixture "prune-fault" (& slots))]
      [entry : String
        (fs.path-join (& (fs.path-join (& root) "git")) (& (slot "d")))]
      [interrupted : prune.Report
        (prune.run (& root) (Apply (names.new)) (fails-at step))]
      (test.assert-true (not interrupted.ok) "fault reported")
      (let
        ;; The next guard holder recovers, then prunes anything still live.
        [recovered : prune.Report
          (prune.run (& root) (Apply (names.new)) prune.never-fails)]
        [journal : String (fs.path-join (& root) "prune")]
        (test.assert-true recovered.ok "recovery succeeds")
        (test.assert-true (not (exists? (& entry))) "slot is quarantined")
        (match (fs.try-read-dir (& journal))
          [(OkIoStringVector tokens)
            (test.assert-true (= tokens.items.len 1) "one coherent record")
            (let
              [token : String
                (string.copy (& (array-ref tokens.items.slots 0)))]
              [record : String
                (match (io.try-read-file
                  (&
                    (fs.path-join
                      (& (fs.path-join (& journal) (& token)))
                      "record")))
                  [(OkIoBytes bytes) (byte_buf.to-string bytes)]
                  [(ErrIoBytes error) (io.panic (io.error-message error))])]
              (test.assert-true
                (string.contains (& record) "state=quarantined\n")
                "record quarantined")
              (test.assert-true
                (exists?
                  (&
                    (fs.path-join
                      (& (fs.path-join (& root) "git"))
                      (& (prune.generation-name (& (slot "d")) (& token))))))
                "generation present"))]
          [(ErrIoStringVector error) (io.panic (io.error-message error))])))))

(test
  package-cache-prune-purge-and-restore-ownership
  (let
    [slots : names.Vec (names.new)]
    [_ (names.push-ref! (&mut slots) (slot "e"))]
    [root : String (fixture "prune-purge" (& slots))]
    [git : String (fs.path-join (& root) "git")]
    [entry : String (fs.path-join (& git) (& (slot "e")))]
    [pruned : prune.Report
      (prune.run (& root) (Apply (names.new)) prune.never-fails)]
    [token : String (first-token (& pruned.text))]
    [generation : String
      (fs.path-join
        (& git)
        (& (prune.generation-name (& (slot "e")) (& token))))]
    (test.assert-true (not (string.eq (& token) "")) "token reported")
    (for [bad (array "" "../1-1" "1-1/x" "99999-1")]
      (test.assert-true
        (not
          (prune.run (& root) (Restore (string.copy bad)) prune.never-fails).ok)
        "bad token refused"))
    (let
      [refused : prune.Report
        (prune.run (& root) (Restore (string.copy (& token))) prune.never-fails)]
      (test.assert-true
        (and
          (not refused.ok)
          (string.contains (& refused.text) "source/key mismatch"))
        "unverifiable generation is not restored")
      (test.assert-true (exists? (& generation)) "refused generation kept"))
    (let
      [interrupted : prune.Report
        (prune.run
          (& root)
          (Purge (string.copy (& token)))
          (fails-at prune.Purge))]
      [finished : prune.Report
        (prune.run (& root) (Apply (names.new)) prune.never-fails)]
      (test.assert-true (not interrupted.ok) "purge fault reported")
      (test.assert-true finished.ok "purge recovery succeeds")
      (test.assert-true (not (exists? (& generation))) "generation destroyed")
      (test.assert-true
        (not
          (exists?
            (& (fs.path-join (& (fs.path-join (& root) "prune")) (& token)))))
        "record removed")
      (test.assert-true
        (exists? (& (str_cat.str-cat (string.copy (& entry)) ".lease")))
        "purge keeps the lease file")
      (test.assert-true
        (not
          (prune.run (& root) (Purge (string.copy (& token))) prune.never-fails).ok)
        "purged token is unknown"))))

;; A distinct slot name for each index below 256.
(define (numbered-slot [index : i64]) : String
  (let
    [digits : String "0123456789abcdef"]
    (str_cat.str-cat
      (string.substring (& digits) (/ index 16) 1)
      (string.substring (& digits) (% index 16) 1)
      (string.substring (& (slot "0")) 0 62))))

(test
  package-cache-prune-claims-a-token-for-every-candidate
  (let
    [count : i64 70]
    [slots : names.Vec (names.new)]
    [_
      (for [index (iterator.range 0 count)]
        (names.push-ref! (&mut slots) (numbered-slot index)))]
    [root : String (fixture "prune-many" (& slots))]
    [applied : prune.Report
      (prune.run (& root) (Apply (names.new)) prune.never-fails)]
    [pruned : i64 0]
    [at : i64 0]
    (test.assert-true applied.ok "every candidate pruned")
    (while (>= at 0)
      (when
        (string.is-string-prefix-at (& applied.text) "pruned " at)
        (set! pruned (+ pruned 1)))
      (let
        [end : i64 (string.index-of-byte (& applied.text) at (cast '\n' : u8))]
        (set!
          at
          (if (< end 0)
            -1
            (+ end 1)))))
    (test.assert-true (= pruned count) "one pruned row per candidate")
    (match (fs.try-read-dir (& (fs.path-join (& root) "prune")))
      [(OkIoStringVector tokens)
        (test.assert-true (= tokens.items.len count) "one record per candidate")]
      [(ErrIoStringVector error) (io.panic (io.error-message error))])))

(test
  package-cache-prune-recovers-an-interrupted-restore
  (let
    [slots : names.Vec (names.new)]
    [_ (names.push-ref! (&mut slots) (slot "f"))]
    [root : String (fixture "prune-restore-fault" (& slots))]
    [git : String (fs.path-join (& root) "git")]
    [entry : String (fs.path-join (& git) (& (slot "f")))]
    [pruned : prune.Report
      (prune.run (& root) (Apply (names.new)) prune.never-fails)]
    [token : String (first-token (& pruned.text))]
    [record : String
      (fs.path-join (& (fs.path-join (& root) "prune")) (& token))]
    ;; Restore renamed the generation back to its slot, then stopped before
    ;; it forgot the quarantined record.
    [_
      (ok!
        (fs.try-rename
          (&
            (fs.path-join
              (& git)
              (& (prune.generation-name (& (slot "f")) (& token)))))
          (& entry))
        "restore rename")]
    [purged : prune.Report
      (prune.run (& root) (Purge (string.copy (& token))) prune.never-fails)]
    (test.assert-true
      (and
        (not purged.ok)
        (string.contains (& purged.text) "unknown prune token"))
      "purge of a restored entry refused")
    (test.assert-true (exists? (& entry)) "restored entry stays live")
    (test.assert-true (not (exists? (& record))) "stale record forgotten")
    (test.assert-true
      (not
        (prune.run (& root) (Restore (string.copy (& token))) prune.never-fails).ok)
      "restore of a forgotten token refused")))

(test
  package-cache-pin-holds-one-lease-per-entry
  (let
    [slots : names.Vec (names.new)]
    [_ (names.push-ref! (&mut slots) (slot "9"))]
    [root : String (fixture "prune-pin" (& slots))]
    [entry : String
      (fs.path-join (& (fs.path-join (& root) "git")) (& (slot "9")))]
    (test.assert-true
      (not (cache.package-cache-entry-pinned? (& entry)))
      "unpinned")
    (test.assert-string-eq
      (cache.package-cache-pin-entry! (& entry))
      ""
      "pinned")
    (test.assert-true
      (cache.package-cache-entry-pinned? (& entry))
      "pin recorded")
    (test.assert-string-eq
      (cache.package-cache-pin-entry! (& entry))
      ""
      "repinned")
    (let
      [held : prune.Report
        (prune.run (& root) (Apply (names.new)) prune.never-fails)]
      (test.assert-true
        (string.contains
          (& held.text)
          (& (str_cat.str-cat "skipped " (slot "9") " in-use\n")))
        "the one pin still guards the entry"))))