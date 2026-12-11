## Build and package (#7458, #7459)

Mark 85 declarations: every `Result*` enum in the build, source-tool and
package lock, source, cache and dependency modules, plus the domain-named
outcomes that carry a failure or a fail-closed decision. The Git codec half of
#7459 is in the SSH, local IPC and Git section above.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `src/build_cli_core` | 33 | `ResultBuildConfig`, `ResultBuildCliConfig`, `ResultBuildPackageString`, `ResultBuildPackageLockEntry`, `ResultBuildManifest`, `BuildPackageRollbackDisposition`, `ResultBuildPackageCommit`, `ResultBuildPackageStagePaths`, `ResultBuildPackageFileDigest`, `ResultBuildPackageGraph`, `ResultBuildPackageGraphState`, `ResultBuildPackageGraphNode`, `ResultBuildGitDependency`, `ResultBuildResolvedGitDependency`, `ResultBuildString`, `ResultBuildPackageLockState`, `ResultBuildResolvedPkgDep`, `ResultBuildResolvedPkgDeps`, `ResultBuildPackageWorkerConfig`, `ResultBuildPackageGraphWorker`, `ResultBuildPackageSchedulePass`, `ResultBuildPackageWait`, `ResultBuildPackageCheckoutProof`, `ResultBuildPackageCheckpoint`, `ResultBuildCachedGitCheckout`, `ResultBuildPackageLinkInputs`, `ResultBuildPackageTlciText`, `ResultBuildPackageTlciExports`, `ResultBuildPackageLibFingerprint`, `ResultBuildPackageLibraryPlan`, `ResultBuildPackageLibraryPublication`, `ResultBuildPackageGraphGuard`, `ResultBuildPackageGraphLocks` | Preserve option, manifest, graph, dependency, stage, digest, worker, schedule, wait, checkout, TLCI, library publication and graph lock failures. `BuildPackageRollbackDisposition` carries retained `.previous` backups and secondary rollback errors. |
| `src/build_run_core` | 13 | `SourceToolCommandStatus`, `ResultSourceToolCommand`, `ResultSourceToolString`, `ResultSourceToolTarget`, `ResultSourceToolBackendMode`, `ResultSourceToolLinkInputs`, `ResultSourceToolArchiveMembers`, `SourceToolRunOutcome`, `ResultSourceToolBindings`, `ResultSourceToolWorkerCommand`, `ResultSourceToolWorkerPayload`, `ResultSourceToolDependencyWorker`, `SourceToolCancellableOutcome` | Preserve command construction, target, backend, link input, archive, binding and dependency worker failures. `SourceToolCommandStatus` and `SourceToolRunOutcome` report command, link and spawn failures. `SourceToolCancellableOutcome` carries a cancellable tool's process result or its interruption. |
| `src/package_cache_core` | 8 | `ResultPackageCacheRemoteSpec`, `ResultPackageCacheKey`, `PackageCacheEntryState`, `ResultPackageCachePinKind`, `ResultPackageCacheProof`, `ResultPackageCacheProofRead`, `ResultPackageVerifiedInventory`, `PackageCacheMetadataState` | Preserve remote spec, cache key, pin, proof and inventory errors. `PackageCacheEntryState` and `PackageCacheMetadataState` carry the partial or corrupt classification that forces a refetch. |
| `src/package_cache_inventory` | 3 | `BlobVerification`, `ResultPackageInventoryWalk`, `ResultPackageInventoryEntry` | Preserve walk and entry errors. `BlobVerification` is the content check; dropping it admits unverified bytes. |
| `src/package_cache_prune` | 3 | `ResultRecord`, `Outcome`, `ResultRecordReport` | Preserve record errors and per-entry prune failures. |
| `src/package_cache_transaction` | 4 | `ResultStage`, `Admission`, `ResultPublication`, `PublishAttempt` | Preserve stage and publication errors. `Admission` and `PublishAttempt` carry the verification and publication decisions. |
| `src/package_dep_core` | 3 | `ResultPackageDepActivation`, `ResultPackageDepContext`, `ResultPackageDepSource` | Preserve dependency activation, context and source errors. |
| `src/package_lock_core` | 10 | `ResultPackageLockString`, `ResultPackageLockPinKind`, `ResultPackageLockPin`, `ResultPackageLockEntry`, `ResultPackageLockEntryList`, `ResultPackageLockFile`, `ResultPackageLockSnapshot`, `ResultPackageLockCommit`, `ResultPackageEditSnapshot`, `ResultPackageEditGuard` | Preserve lock parse, validation, snapshot, commit, edit snapshot and edit guard failures. |
| `src/package_profile_core` | 1 | `ResultPackageProfile` | Preserve profile parse errors. |
| `src/package_source_core` | 7 | `ResultPackageSourceSet`, `ResultPackageSourceSetDiagnostic`, `ResultPackageSourceList`, `ResultPackageSourceConfinedPath`, `ResultPackageSourceDigest`, `ResultPackageSourceDigestDiagnostic`, `PackageSourceBindingVerification` | Preserve source enumeration, confinement and digest errors. `PackageSourceBindingVerification` rejects a stale, unreadable or malformed TLCI source binding. |

Exclusions:

- Lookups and observations: `PackageLockMaybeEntry` (absence),
  `BuildMaybeLockEntry`, `BuildPackageArtifactState`,
  `BuildPackageArchiveFreshness` (a `Stale` state is not a failure),
  `PackageSourceMembership` and `package_cache_prune/Presence` (its one caller
  matches `Unknown`).
- Success payloads inside a marked result: `PackageLockCommitOutcome`,
  `package_cache_transaction/Publication`, `BuildPackageTlciEmitted`, and
  `BuildPackageBackupRollback` inside `BuildPackageRollbackDisposition`.
- Inputs, policies and classifications: `BuildConfig`, `BuildCliConfig`,
  `PackagePolicy`, `BuildPackageSourceProvenance`,
  `BuildPackageValidation`, `SourceToolRole`, `SourceToolProgram`,
  `SourceToolLinkDestination`, `SourceToolCancel`, `PackageCachePinKind`,
  `CompletionWrite`, `PackageSourceConfinedPathKind`, `PackageEditLockValidator`,
  `PackageDepContext`, `PackageDepTargets`, `PackageDepSource`,
  `PackageProfile`, and the fault and state selectors
  `package_cache_prune/Step`, `package_cache_prune/Operation`,
  `package_cache_transaction/Checkpoint` and `StageState`.
- Error payloads: `BuildPackageFailure`, `SourceToolDependencyWorkerFailure`,
  `PackageSourceFailure` and `PackageSourceDigestFailure`.
- Owned containers with cleanup: `BuildPackageGraphWorkerList` and
  `BuildPackageGraphLocks`.

The marks exposed four discards, all in `package-lock-stage-write-opened`:
stage removal after a failed stage write, flush or close. They now go through
`package-lock-stage-failed`, which attempts the removal and keeps the stage
error (first error wins; a failed removal leaves only an unreferenced stage
file). Every other consumer already matched, propagated or bound its value.
The repository lint gate checks that no unused value remains.

`tests/cli/build-package-must-use.cases` (gate `stage2-build-package-must-use`)
checks that a discarded `ResultBuildPackageCommit`, `SourceToolCommandStatus`,
`ResultPackageLockFile` and `ResultPackageCacheKey` is flagged, that underscore
bindings and a match are accepted, and that discarding the excluded
`PackageLockMaybeEntry`, `BuildPackageArtifactState` and prune `Presence` is not.
`package-lock-stage-failure-keeps-first-error` in
`src/tests/package_lock_smoke.tl` checks that `package-lock-stage-failed`
removes a removable stage and that, when the removal fails too, the stage
write error is returned.

Existing failure coverage for the cleanup and worker paths:

| Path | Test |
| --- | --- |
| Rollback removal failure | `src/build_cli_core_tests.tl`: `build-package-commit-rollback-recovery` (`build-package-rollback-remove-failure-test-ok?`) |
| Rollback restore failure, retained `.previous` | `build-package-commit-rollback-recovery` (`build-package-rollback-partial-restore-test-ok?`) |
| Complete rollback and stage cleanup after it | `build-package-commit-rollback-recovery` (`build-package-rollback-complete-test-ok?`), `build-package-debug-pair-rollback` |
| Interrupted archive commit, commit preflight | `build-package-commit-rollback-recovery` |
| Backup cleanup after a successful commit (success only) | `build-package-commit-rollback-recovery` (`build-package-commit-success-cleanup-test-ok?`) |
| Worker start failure drains started children (#7585) | `build-package-worker-start-error-drains-started-child` |
| Lock stage and replace faults | `src/tests/package_lock_smoke.tl`: `package-lock-atomic-transaction`; `tests/cli/selfhost-build-run.cases`: `package-graph-github-lock-fault-before-stage`, `-during-stage`, `-before-replace` |
| Source-tool temp removal failure, after success and after a failure | `src/build_run_core_tests.tl`: `source-tool-temp-cleanup-keeps-first-error` |

`source-tool-clean-temp` attempts every removal (assembly, object, PDB,
binary, directory) and returns the first failure as `SourceToolCommandStatus`.
`source-tool-temp-cleanup-status` reports it and fails a command that
succeeded; a command that failed keeps its status. Callers whose primary
failure is already known bind the cleanup result to `_cleanup`.

Gaps: no test injects a failed backup removal after a successful commit or a
failed worker wait.
