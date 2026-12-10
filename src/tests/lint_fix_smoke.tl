;; lint_fix_smoke.tl - `lint --fix` and `--fix-dry-run` batches (#7280). Two
;; selected files, `a` importing `b`, each offer a redundant-reborrow fix. A
;; write publishes both together and a rerun finds nothing left; a dry run
;; prints the diff and writes nothing; a batch with a conflicting fix, or one
;; whose fixed sources no longer check (also through an import of a fixed
;; file), or that trades a denied finding for another denied rule's, changes
;; no file. The same pair as a package's sources fixes alike. A write that
;; fails after replacing the first file leaves both unchanged, and one that
;; dies there is recovered by the next fix before it reads the files.
(import stdlib.iterator)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector String) as lint_svec)
(import compiler_ast_types as ast)
(import compiler_diagnostic as diag)
(import compiler_load as load)
(import lint_driver_core as lint_driver)
(import cli_option_core as cli_option)
(import lint_baseline_cli as baseline)
(import lint_config_core as lint_config)
(import lint_core)
(import lint_fix_plan_core as planner)
(import lint_policy_core as lint_policy)
(import rewrite_tx_core as rewrite_tx)

(define (b-source) : String
  "(define (get [h : (& i64)]) : i64
  (deref h))

(define (via [h : (& i64)]) : i64
  (get (& h)))")

(define (a-source) : String
  "(import b)

(define (twice [h : (& i64)]) : i64
  (+ (b.get (& h)) (b.via h)))")

(define (b-fixed) : String
  "(define (get [h : (& i64)]) : i64
  (deref h))

(define (via [h : (& i64)]) : i64
  (get h))")

(define (a-fixed) : String
  "(import b)

(define (twice [h : (& i64)]) : i64
  (+ (b.get h) (b.via h)))")

(define (read-text [path : (& str)]) : String
  (match (io.try-read-file path)
    [(OkIoBytes contents) (byte_buf.to-string contents)]
    [(ErrIoBytes _) ""]))

(define (write-text [path : String] [contents : String]) : unit
  (io.write-file path (byte_buf.str-as-bytes (& contents))))

;; A fresh copy of both files under `target/lint_fix/<name>`; `a` first.
(define (fixture [name : (& str)]) : lint_svec.Vec
  (let
    [dir : String (str_cat.str-cat "target/lint_fix/" name)]
    [paths : lint_svec.Vec (lint_svec.new)]
    (load.compiler-load-test-mkdir "target/lint_fix")
    (load.compiler-load-test-mkdir (& dir))
    (write-text (str_cat.str-cat (& dir) "/a.tl") (a-source))
    (write-text (str_cat.str-cat (& dir) "/b.tl") (b-source))
    (lint_svec.push-ref! (&mut paths) (str_cat.str-cat (& dir) "/a.tl"))
    (lint_svec.push-ref! (&mut paths) (str_cat.str-cat (& dir) "/b.tl"))
    paths))

(define (holds? [paths : (& lint_svec.Vec)] [a : (& str)] [b : (& str)]) : bool
  (and
    (string.eq (& (read-text (& (lint_svec.get paths 0 "")))) a)
    (string.eq (& (read-text (& (lint_svec.get paths 1 "")))) b)))

(define (unchanged? [paths : (& lint_svec.Vec)]) : bool
  (holds? paths (& (a-source)) (& (b-source))))

(define (outcome-code [outcome : lint_driver.SelfhostLintFixOutcome]) : i64
  (match outcome
    [(FixNoChange) 0]
    [(FixWouldChange) 1]
    [(FixCommitted) 2]
    [(FixFailed) 3]))

(define (fix-options [dry-run : bool]) : lint_driver.SelfhostLintFix
  (lint_driver.SelfhostLintFix
    (if dry-run
      FixDryRun
      FixWrite)
    false))

(define (run-fix-with
  [paths : (& lint_svec.Vec)]
  [dry-run : bool]
  [fault : (-> i64 i64 rewrite_tx.Fault)]) : i64
  (outcome-code
    (lint_driver.selfhost-lint-fix-run
      paths
      (& (lint_driver.selfhost-lint-fix-file-scope (lint_svec.new)))
      (& (fix-options dry-run))
      (& (lint_driver.selfhost-lint-fix-cwd ""))
      (& (lint_driver.selfhost-lint-default-invocation true))
      fault)))

(define (run-fix [paths : (& lint_svec.Vec)] [dry-run : bool]) : i64
  (run-fix-with paths dry-run rewrite_tx.no-faults))

;; `action` once the first file of the batch has been replaced.
(define (after-first-replaced [action : rewrite_tx.Fault]) : (->
    i64
    i64
    rewrite_tx.Fault)
  (lambda ([step : i64] [index : i64]) : rewrite_tx.Fault
    (if (and (= step rewrite_tx.step-replaced) (= index 0))
      action
      Continue)))

;; A machine-applicable fix of `b` that replaces columns `start` to `end`
;; (exclusive) of `line` with `replacement`.
(define (b-candidate
  [path : (& str)]
  [id : (& str)]
  [line : i64]
  [start : i64]
  [end : i64]
  [replacement : (& str)]) : planner.LintFixCandidate
  (planner.LintFixCandidate
    (string.copy id)
    (diag.compiler-diagnostic-with-fix
      (diag.compiler-diagnostic-from-ast-span
        (string.copy path)
        (ast.AstSourceSpan
          (cast line : i32)
          (cast start : i32)
          (cast line : i32)
          (cast (- end 1) : i32))
        "injected")
      (&
        (diag.compiler-diagnostic-fix-new
          "injected"
          CompilerDiagnosticMachineApplicable
          (diag.CompilerDiagnosticTextEditSeq
            (__tl_make-array
              (diag.compiler-diagnostic-text-edit-new
                (diag.CompilerDiagnosticSpan "" line start line end)
                (string.copy replacement)))
            1))))
    (lint_driver.selfhost-lint-fix-identities
      (planner.snapshot (string.copy path) (b-source) 1 true))))

;; A library package whose sources are the fixture's `a` and `b`.
(define (package-fixture) : lint_svec.Vec
  (let
    [paths : lint_svec.Vec (lint_svec.new)]
    (load.compiler-load-test-mkdir "target/lint_fix")
    (load.compiler-load-test-mkdir "target/lint_fix/pkg")
    (load.compiler-load-test-mkdir "target/lint_fix/pkg/src")
    (write-text
      "target/lint_fix/pkg/typelisp.pkg"
      "(package
  (name \"lint_fix_pkg\")
  (version \"0.1.0\")
  (kind \"lib\")
  (entry \"src/a.tl\"))
")
    (write-text "target/lint_fix/pkg/src/a.tl" (a-source))
    (write-text "target/lint_fix/pkg/src/b.tl" (b-source))
    (lint_svec.push-ref! (&mut paths) "target/lint_fix/pkg/src/a.tl")
    (lint_svec.push-ref! (&mut paths) "target/lint_fix/pkg/src/b.tl")
    paths))

;; `lint --manifest-path` with a fix mode over the fixture package.
(define (run-package [dry-run : bool]) : i64
  (lint_driver.selfhost-lint-package
    "target/lint_fix/pkg/typelisp.pkg"
    true
    (cli_option.cli-compile-options)
    (lint_config.lint-compatibility)
    true
    (fix-options dry-run)
    (baseline.options)))

;; The default invocation with redundant-reborrow and single-begin denied.
(define (deny-invocation) : lint_driver.SelfhostLintInvocation
  (let
    [invocation : lint_driver.SelfhostLintInvocation
      (lint_driver.selfhost-lint-default-invocation true)]
    [slots : (__tl_dyn-array lint_policy.LintPolicyAssignment)
      (__tl_make-array lint_policy.LintPolicyAssignment 2)]
    (set!
      (array-ref slots 0)
      (lint_policy.lint-policy-rule-assignment
        (lint_core.lint-rule-redundant-reborrow-id)
        Deny
        Cli
        Exact
        true
        (lint_policy.lint-policy-origin "smoke" "deny")))
    (set!
      (array-ref slots 1)
      (lint_policy.lint-policy-rule-assignment
        (lint_core.lint-rule-single-begin-id)
        Deny
        Cli
        Exact
        true
        (lint_policy.lint-policy-origin "smoke" "deny")))
    (set!
      invocation.policy
      (lint_policy.lint-policy-resolve
        (lint_policy.lint-policy-groups-empty)
        (lint_policy.LintPolicyAssignments slots 2)))
    invocation))

;; Lint the fixture, add `extra` to the candidates of `b`, and write the batch.
(define (run-with-candidate
  [paths : (& lint_svec.Vec)]
  [extra : planner.LintFixCandidate]
  [invocation : lint_driver.SelfhostLintInvocation]) : i64
  (let
    [sources : lint_svec.Vec (lint_svec.new)]
    (lint_svec.push-ref! (&mut sources) (a-source))
    (lint_svec.push-ref! (&mut sources) (b-source))
    (let
      [files : lint_driver.SelfhostLintFixFiles
        (lint_driver.selfhost-lint-fix-lint-files
          paths
          (& sources)
          (& (lint_driver.selfhost-lint-fix-file-scope (lint_svec.new)))
          (& invocation))]
      [b : lint_driver.SelfhostLintFixFile
        (lint_driver.clone-selfhost-lint-fix-file (& (array-ref files.slots 1)))]
      [count : i64 b.candidates.len]
      [slots : (__tl_dyn-array planner.LintFixCandidate)
        (__tl_make-array planner.LintFixCandidate (+ count 1))]
      (for [index (iterator.range 0 count)]
        (set!
          (array-ref slots index)
          (planner.clone-lint-fix-candidate
            (& (array-ref b.candidates.slots index)))))
      (set! (array-ref slots count) extra)
      (set!
        (array-ref files.slots 1)
        (lint_driver.SelfhostLintFixFile
          b.status
          b.source
          (planner.LintFixCandidateSeq slots (+ count 1))
          b.fixable
          b.denied))
      (outcome-code
        (lint_driver.selfhost-lint-fix-batch
          paths
          (& files)
          (& (fix-options false))
          (& (lint_driver.selfhost-lint-fix-file-scope (lint_svec.new)))
          (& (lint_driver.selfhost-lint-fix-cwd ""))
          (& invocation)
          rewrite_tx.no-faults)))))

(define (main) : i64
  (let
    [pair : lint_svec.Vec (fixture "pair")]
    [written : i64 (run-fix (& pair) false)]
    [written-ok : bool (holds? (& pair) (& (a-fixed)) (& (b-fixed)))]
    [again : i64 (run-fix (& pair) false)]
    [dry : lint_svec.Vec (fixture "dry")]
    [dry-run : i64 (run-fix (& dry) true)]
    [conflict : lint_svec.Vec (fixture "conflict")]
    ;; Replaces the same `(& h)` as the reborrow fix, with other text.
    [conflicting : i64
      (run-with-candidate
        (& conflict)
        (b-candidate
          (& (lint_svec.get (& conflict) 1 ""))
          "injected@conflict"
          5
          8
          13
          "(do h)")
        (lint_driver.selfhost-lint-default-invocation true))]
    [recheck : lint_svec.Vec (fixture "recheck")]
    ;; Renames `deref` to an unbound name: plannable, but the fixed `b` no
    ;; longer typechecks.
    [rejected : i64
      (run-with-candidate
        (& recheck)
        (b-candidate
          (& (lint_svec.get (& recheck) 1 ""))
          "injected@recheck"
          2
          4
          9
          "missing")
        (lint_driver.selfhost-lint-default-invocation true))]
    [visible : lint_svec.Vec (fixture "visible")]
    ;; Renames `b.via`: `b` still checks, but `a` sees the fixed `b` and no
    ;; longer does.
    [hidden : i64
      (run-with-candidate
        (& visible)
        (b-candidate
          (& (lint_svec.get (& visible) 1 ""))
          "injected@visible"
          4
          10
          13
          "pass")
        (lint_driver.selfhost-lint-default-invocation true))]
    [trade : lint_svec.Vec (fixture "trade")]
    ;; With both rules denied, the reborrow fix of `b` is applied alongside a
    ;; fix that wraps `get`'s body in a single begin: the denied total of
    ;; `b` stays one, but a denied single-begin finding is new.
    [traded : i64
      (run-with-candidate
        (& trade)
        (b-candidate
          (& (lint_svec.get (& trade) 1 ""))
          "injected@trade"
          2
          3
          12
          "(begin (deref h))")
        (deny-invocation))]
    [package : lint_svec.Vec (package-fixture)]
    [package-dry : i64 (run-package true)]
    [package-dry-ok : bool (unchanged? (& package))]
    [package-written : i64 (run-package false)]
    [atomic : lint_svec.Vec (fixture "atomic")]
    ;; The write fails after `a` is replaced: both files keep their contents.
    [rolled-back : i64
      (run-fix-with (& atomic) false (after-first-replaced Fail))]
    [atomic-ok : bool (unchanged? (& atomic))]
    [crash : lint_svec.Vec (fixture "crash")]
    ;; The fix dies after `a` is replaced; the next fix recovers the old set
    ;; before reading it, then fixes both files.
    [crashed : i64 (run-fix-with (& crash) false (after-first-replaced Crash))]
    [rerun : i64 (run-fix (& crash) false)]
    (cond
      [(!= written 2) (+ 10 written)]
      [(not written-ok) 20]
      [(!= again 0) (+ 30 again)]
      [(!= dry-run 1) (+ 40 dry-run)]
      [(not (unchanged? (& dry))) 50]
      [(!= conflicting 3) (+ 60 conflicting)]
      [(not (unchanged? (& conflict))) 70]
      [(!= rejected 3) (+ 80 rejected)]
      [(not (unchanged? (& recheck))) 90]
      [(!= hidden 3) (+ 150 hidden)]
      [(not (unchanged? (& visible))) 160]
      [(!= traded 3) (+ 170 traded)]
      [(not (unchanged? (& trade))) 180]
      [(!= package-dry 1) (+ 190 package-dry)]
      [(not package-dry-ok) 200]
      [(!= package-written 0) (+ 210 package-written)]
      [(not (holds? (& package) (& (a-fixed)) (& (b-fixed)))) 220]
      [(!= rolled-back 3) (+ 100 rolled-back)]
      [(not atomic-ok) 110]
      [(!= crashed 3) (+ 120 crashed)]
      [(!= rerun 2) (+ 130 rerun)]
      [(not (holds? (& crash) (& (a-fixed)) (& (b-fixed)))) 140]
      [else 42])))