# Native Git checkout staging

Use [checkout preflight](git-checkout-plan.md) to resolve a verified commit
and build its complete immutable plan. The native entry point is
`git_checkout_materialize_core.materialize`. It takes a borrow of the plan,
the path of an existing caller-owned unique staging directory, the bounded
lookup callback from the planning source, a cancellation callback, and
`Options(flush-files)`. Both callbacks run inside the writer's scratch scopes.
The writer calls them by name there, so the checker rejects a call that
passes a callback that stores an allocation where it would outlive an arena
scope, such as a global.

Use `git_checkout_materialize_core.native-digest(format)` as the digest
callback for commit resolution and planning. A bounded lookup receives a
canonical lowercase Git object ID and a ceiling in bytes. It checks the ceiling
before copying or constructing a record. It returns an object record and its
declared length, `Missing`, or `OverLimit`. The same lookup can read a
verified pack store. The writer selects its own native SHA-1 or SHA-256 digest
from the plan's format. File bytes come from a fresh lookup with the planned
length as its ceiling, checked by `verify-planned-blob`. The call checks format, ID, kind,
length and the Git preimage digest before the writer creates the file.

The caller supplies an empty directory on a supported filesystem and controls
its location and lifetime. The path prefix is trusted by `fs_rooted.open-root`.
Each child operation uses the live directory owner for the planned parent and
the exact entry component. The writer neither resolves the inventory path
nor reopens an existing child. The planner's exclusive subtree end tells the
writer when to close each directory. The scope of each file bounds the
lifetime of the reverified bytes, and the number of open directories is
bounded by the plan's depth plus the stage root. The stage root owner
allocates in the caller's active arena. Each entry allocates in its own
scratch scope.

File completion writes all promised bytes, applies regular or executable mode
on Linux, retains executable intent in the inventory on Windows, and closes
the file. Pass `true` for `flush-files` to request file-data flush before
close. The option controls file flushes. Pass `rooted.never-cancelled` when
there is no cancellation source. The writer checks for cancellation before
opening the stage, at entry boundaries, after lookup and after closing the
root. Rooted calls also receive the callback for cancellable native work.

Success borrows the exact canonical inventory from the plan after all
operations and closes succeed. Failures report the entry index and either
the planner verification error or the rooted operation and its status.
Index `-1` identifies the root. When an entry fails, directory unwinding
retains that first failure while closing each ancestor. The caller cleans up
an incomplete stage.

Containment is by handle. A rename of a live directory or file after its
handle is issued is not detected: later writes stay in the original object,
wherever it was moved, and the call can still succeed. Revalidating each
name against its handle before publication belongs to #7081. Publication, completion markers, and cache admission
belong to the caller's later transaction.

## Integration coverage

The fixture supplies raw Git commit, tree and blob records from SHA-1 and
SHA-256 repositories through the bounded lookup callback. Each repository
contains the same tree. Directory `a` contains an
empty directory `e` and an executable `run` with bytes `run\n`. Root file
`z` has bytes `hello`, one zero byte, and `world\n`. The native fixture
resolves the commits, preflights their trees,
and checks the staged bytes, mode, and inventory. It also checks exclusive
creation of existing files and directories, concurrent attempts, malformed
lookup results, cancellation, and a sentinel outside the stage.

A separate fixture feeds the corresponding SHA-1 and SHA-256 packs from
`git pack-objects --compression=6 --revs --stdout` to the pack reader. It
runs the same checkout assertions using bounded lookups in the verified store.

The opt-level integration shard runs both sources through the host fault fixture.
Its launcher uses the compiler supplied by the integration gate to compile
and run the staged test payload at O2. To run the payload directly, pass
`tests/integration/git_checkout_materialize_fault_payload.tl` to
`typelisp run` with `--stdlib-root src --stdlib-root stdlib --no-prebuilt-stdlib`
and `--cfg fs-rooted-linux-test-hooks` on Linux or
`--cfg rooted-windows-test` on Windows. The payload requires the selected
host's fault hooks. The rooted filesystem suites own the native
no-follow and redirection cases. The materializer's calls to
`rooted.create-directory` and `rooted.create-file` take only the borrowed
live parent and `plan.entry-component`.

The replacement-race case swaps one slot per run: the stage root, `a`, `a/e`,
`a/run` or `z`. A swap happens at the Nth call of the cancellation callback,
or at every call from the Nth, for each boundary of a clean run. The
substitutes are a link to an outside directory (an unprivileged junction on
Windows), a Linux symlink to the outside sentinel, a decoy directory and a
decoy file. A substitute present before a slot's exclusive create or the
root's open fails that operation with a filesystem error, identically on a
repeated run. A swap after the handle is issued never fails the writer, and
the planned bytes land in the original object. No case writes outside the
stage or changes a decoy. Linux creates a directory with `mkdirat` and then
reopens the name under the full rooted policy. An ordinary directory renamed
into that window becomes the stage directory, and a link fails the create.
Each slot must also be swapped at least once while its own handle is open.
The clean run records those windows: on Linux from the process's
descriptor depth, and on Windows only for the files `a/run` and `z`, while
they exist without their planned bytes. Linux must accept every live
rename. Windows may refuse to move a directory with an open descendant, so
it compares only outcomes between the two runs, and restoration retries
around brief third-party handles. File flushes are not swept.
A worker thread also renames `a` against the outside link while the writer
runs. The Linux fault payload repeats the sweep with one-byte writes, so
swaps also land between partial writes.
