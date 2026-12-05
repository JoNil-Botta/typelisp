# Thread, synchronization and atomic contracts (#7470)

The scope, counts and measurements below describe the archived review. On
main at `6557f479d`, the four submitted scalar observers retain their
checked declarations, transitive facts and executable witnesses. Typed
thread owners now carry registered tokens. The old
`concurrency-issue` function is absent. Its four risk rows had no
witnesses. #10577 addressed #7753 with registered tokens, leases and detach
on join. #7754 was closed as not planned. Standalone semaphore operations
retain their caller obligations for validity and quiescence. The applicable
proof rows remain blocked under #7470. The semaphore fixture exercises the
raw caller contract.

Four scalar observers have submitted evidence. The other 270 owners remain blocked. The four submissions cover the i32 and i64 buffer length queries and the handwritten and generated i64 join-result fallback functions. The integration case `concurrency_contract_observers` checks empty and nonempty buffers, a successful zero result and an error with a distinct fallback. The join-result observers only inspect an already constructed result. The same fixture polls an issued worker before joining it, and exercises a single-permit semaphore from creation through close.

## Checked scope

The expanded roots import thread, sync, atomic, and concrete i64 handle, channel and mutex modules. Sync also imports the shared concurrency registry. The table counts distinct compiler owners, including types and values. Each target covers 64 configurations represented by 16 distinct profiles. Counts in parentheses are owner/risk pairs. The two target columns overlap.

| Family | Linux | Windows | Union | Functions, macros and externs in union | Generated owners | Unsafe declaration effect | Submitted |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Thread | 94 (317) | 106 (366) | 108 (375) | 84 | 7 | 54 | 2 |
| Sync, including channel and mutex | 92 (311) | 94 (319) | 95 (321) | 76 | 39 | 49 | 0 |
| Atomic | 14 (46) | 14 (46) | 14 (46) | 12 | 0 | 0 | 2 |
| Concurrency registry | 57 (178) | 57 (178) | 57 (178) | 28 | 0 | 21 | 0 |
| **Total** | **257 (852)** | **271 (909)** | **274 (920)** | **200** | **46** | **124** | **4** |

The 228 source owners include the three generator macros. In every profile, the generated i64 handle contributes seven owners, the channel 16 and the mutex 23. Their keys join to the compiler's generator, item and specialization fields. This includes the two family markers, the result enums, and the mutex guard. Thirteen ordinary registry table initializers have a checked path to an unsafe declaration. The shard class records the producer's declaration effect, including on types and values. Issuance, valid construction, cleanup and native ABI correctness need separate evidence.

Linux-only declarations are the thread runtime-init and backtrace-stack-set externs and the sync ChannelPollFd struct. The backtrace extern requires compiler-backtrace. Windows adds the three sync externs for exit and virtual memory, the eight thread externs for entry, thread creation, wait, close, semaphore creation and release, processor count and yield, and six thread functions prefixed thread-windows- for default worker count, join, spawn, native start, wait and startup acknowledgement. Several linux-prefixed functions have declarations on both targets. The profile's resolved call edges give the selected implementation.

The saved profiles omit the bool and unit handle expansions and channel and mutex payload specializations beyond i64. Existing bool, unit, String, array and aggregate fixtures exercise additional specializations. Their results need their own compiler owner keys before joining evidence. Backend-provided cleanup operations such as the generated channel release and mutex unlock have no separate function owners in these expansions. Their runtime obligations remain with the type and its users. Imported arena, runtime and compiler primitive contracts depend on #7465, #7464 and the producer/authority work in #7463 and #7069.

## Contracts and outstanding evidence

On main at `6a8d81428`, `create-initial-ok?` releases the temporary authority
after attempting to close the mutex. `mutex-register` releases it if grant
issuance fails after registration. Both contracts remain blocked pending
evidence for the failure paths and for reclamation of the authority and
native resources. The registry production declarations retain their previous
contracts. Its inline witnesses now manage their own authorities through
cleanup scopes and retain the same names and target selectors.

- **Thread.** A typed spawn accepts a direct nullary closure with structurally sendable captures. A bounded wait borrows the handle. Polling, timeout and wait errors preserve its single consuming join. Linux keeps control and stack mappings through completion and reads its result after clear-TID. Windows waits for acknowledgement that the trampoline copied its start context. Its separate result cell must stay live until native completion and result access. An entry pointer has a declaration effect and a callable type. The Windows entry value carries the unsafe non-null C callable type even though its extern declaration is ordinary.
- **Aggregate ownership.** String and i64 vector workers copy the result or live prefix into a spanning atomic arena. The box worker writes the scalar there and join constructs a fresh box in that arena. The fixtures observe joined values. The proof still needs the owner of every backing cell across start failure, worker termination, join failure and eventual reclamation. #7753 owns checked typed task issuance. #7754 owns lease-checked semaphore sharing and close under #7718. Native semaphore users need an issued live handle and a single quiescent close. #7742 closed the Windows entry-callable effect work.
- **Channel.** The generated creator supplies the family marker and the payload size and alignment. Each operation acquires a seven-field lease. Reservation serializes slot access and coordinates the item and space tokens. A precommit send error returns the input. A committed send transfers it, including on poison. A committed receive returns the payload, including on poison. Close detaches at zero leases and disposes of the ring and semaphores. Arena-backed payloads retain their spanning owner. Positive i64 fixtures check transfer and close. Token accounting, rollback, poison, cleanup of all acquisitions and host-specific wakeup behavior still need complete evidence.
- **Mutex.** A validated lock holds a registry lease across semaphore acquisition and guard use. Guarded operations validate the current holder before accessing the cell. Cleanup clears the holder, posts the permit and releases the lease. Close requires quiescence. Channel raw snapshots serialize an identity pair and import issues another share. The mutex serializer issues a token Box and transfers its address for reconstruction. The obligations for ownership, backing lifetime and exactly-once cleanup differ. #7755 and #7756 closed the mutex/guard and channel capability repairs. Their closure supplies implementation context. Generated cleanup paths and complete lifecycle proofs remain open under #7470.
- **Registry.** The lock serializes validation of family, Box address, generations, layout and lease count. Register requires initialized fields. A successful close yields a detached claim for one native disposal. Authority cleanup revokes its issued identity. It leaves native disposal to the adapter. The inert registry fixtures distinguish a surviving share, a live lease that prevents close and the refusal to share a thread-family authority. Cross-thread issuance still needs a spanning owner for each token, as required by the registry source contract.
- **Atomic.** The owned buffers borrow a typed descriptor and address one bounds-checked i32 or i64 slot. The documented load, store and read-modify-write order is sequential consistency. Fetch-add returns the previous value. The scatter fixture checks final values and old values. Raw sync atomics require aligned, initialized, live storage and matching access discipline. An atomic arena supplies allocation lifetime. Shared mutations still require synchronization. Volatile accesses supply no inter-thread ordering. Target lowering, ABI, alignment, aliasing and bounds evidence remain open.

There are 13 distinct blocked call closures. Twelve belong to thread startup, including the handle template and generated spawn. The other belongs to the generated mutex create-initial-or cleanup path. Direct and transitive operations, extern links, SCCs and unresolved sites remain in the corresponding profile under the same owner key.

Of 920 risk pairs, 77 have a positive anchor, 11 have an edge-case anchor, and 838 have neither. A fixture call identifies a checked example within its enclosing test. A check-only program establishes admission. Neither supplies a universal scheduling or ownership proof. In particular, platform failure cleanup, cross-thread publication, contention and panic/cancellation behavior still require evidence. Native resource counts, allocation and latency measurements are outstanding under #7470.

## Verification and integration

The shard inputs were checked against the expanded facts from producer a60c95e15 and the four module sources at 036492bc7. The sorted full graph union contains 47,615 records with SHA-256 `07ca45568da596113a77e5c2e46c364a4c850b150a10f41e9a93b9343bed60ec`. The real verifier accepted the full union and each target union with the matching owner and evidence subsets. The producer's exact-line and compiler inline-list checks resolved 69 distinct evidence IDs. The new fixture passed format checking, built and exited 42 on Linux, and typechecked for Windows x86-64. The Linux native integration manifest validated.

To reproduce the family join, sort the saved profile graphs with `LC_ALL=C sort -u`, strip the headers from the four row and four evidence shards, and run the producer's `verify FACTS ROWS EVIDENCE OPEN-GAPS`. The family-only issue input contains JoNil-Botta/typelisp#7470, #7753 and #7754 with the full repository prefix on each line. For combined integration, refresh open gaps, regenerate the ledger and run the full proof-ledger verifier on the integration revision. Native Windows execution and combined snapshot verification remain pending.
