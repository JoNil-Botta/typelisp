# IP, HTTP codec and caller-result coverage

Four imports extend the graph from independent checkpoint `517e897ed`. The two HTTP parser modules each import the shared types and trailer policy. Omitting IP, head codec, trailer or caller-result individually from the Linux default root loses 45, 55, 28 or 9 declarations respectively. The earlier JSON record specialization and cleanup vector retain their original identities. The roots run offline. [Checked roots](roots.tl)

| Additional module | Distinct owners per target | Functions | With checked boundary path | With blocked call closure | Generated | New contracts |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| net.ip | 45 | 35 | 6 | 9 | 0 | 4 |
| net.http_types | 74 | 46 | 21 | 15 | 6 | 7 |
| net.http_head_codec | 55 | 35 | 25 | 25 | 0 | 2 |
| net.http_trailer | 28 | 18 | 4 | 4 | 0 | 1 |
| net.http_trailer_policy | 34 | 24 | 13 | 13 | 1 | 2 |
| io_caller_result | 9 | 8 | 3 | 1 | 0 | 4 |

All 245 new owners occur on both targets, with 238 source declarations and seven generated declarations. Across the 128 configurations and 32 representative graphs, each pre-existing owner has the same declaration, edges, effects, reachable operations and generator metadata as before. The union grows from 3,324 to 3,569 owners. Linux has 3,281 and Windows has 3,259, including 310 Linux-only and 288 Windows-only owners.

For each representative graph, start with declarations marked unsafe, foreign bindings and owners of directly observed operations classified unsafe by the surface policy. Follow resolved calls backwards in that graph. Count distinct qualified owners per target after traversal. A path and a blocked closure can coexist when a different call remains unresolved. The three caller-result paths include the test helper `test-string-eq`.

## Contracts and gaps

On main at `6a8d81428`, the new Linux TCP implementation changes the adapter
polling path in `net.tl`, adds native stream and listener code in
`net_linux.tl` and `net_linux_sys.tl`, and restricts Winsock lease cleanup
to Windows in `net_windows_winsock.tl`. Those transport modules fall
outside the checked codec root closure. Their source predicates are checked
by the configuration census. Their transport state, resource cleanup and
native ABI contracts remain an open coverage gap under #7467.

On `ca67d1355`, the rooted trailer policy gains a generated policy clone.
Its row remains blocked under #7467 pending evidence that the copied backing
slots are initialized and independently owned, with the original logical
length, limits and byte tally preserved. The new HTTP exchange, origin-auth
and TLS record APIs also remain outside the checked roots.

On the 144-source base at `0d5322c02`, the rooted HTTP head codec emits
`HttpRequestPlanFixed 0` for an explicitly framed empty request with
`Content-Length: 0`. The request serialization contract stays blocked
on the existing framing and output obligations. The new HTTP body-source
and redirect-chain modules and Windows TCP implementation contribute to
the source census. Their transport and ownership contracts remain open.

For #7467, 69 of the 236 additional owners have a witnessed boundary path. Two IPv4/IPv6 text formatters directly use unsafe operations. The other 67 reach a boundary through helpers. Six of the 69 have new rows, leaving 63 witnessed owners without contracts. The issue also calls for support decisions such as address parsing, hash and equality, head sizing, ownership and trailer policy even where the observer cannot establish a full path. The ten other rows cover two text parsers, head-limit validation and seven generated clone hooks. Together the 16 network contracts have 44 owner/risk pairs. [Network contracts](rows.d/net-codec-roots.tsv) · [Clone contracts](rows.d/net-codec-generated.tsv)

Each address formatter borrows a fixed-size address. IPv4 emits at most four three-digit octets and three dots. The IPv6 formatter selects a zero run before emitting into 39 bytes of scratch. Each formatter allocates for the final cursor and copies its initialized prefix. The remaining proof concerns every cursor transition, exact String construction and the lifetime of the resulting bytes. `serialize-request-head` calls the request validators, output length calculation and emitter. Trailer validation calls the field validator, byte length and policy helpers. Their residual obligations include cap arithmetic, preserved suffixes, complete typed output on success and the underlying ByteBuf/String contracts owned by #7466. [IP](../../stdlib/net/ip.tl) · [HTTP head codec](../../stdlib/net/http_head_codec.tl) · [Trailer policy](../../stdlib/net/http_trailer_policy.tl)

The generator for all seven HTTP clones is `stdlib.clone/gen-clone-named`. Six identities belong to the HTTP types module and one to trailer policy. The generated field and policy-entry hooks call the generated name hook, which calls `stdlib.byte_buf/clone-byte-buf`. The collection clones traverse backing slots and retain the logical length. Allocation, initialized backing slots, independent ownership and source/native-TLCI parity remain open. Each pin carries the observed owner, generator, item and specialization. [Identity pins](identities.d/net-codec-generated.tsv)

For #7468, two qualified wrappers and two constructors add four contracts and ten risk pairs. `read-file-or-result` calls `io/try-read-file`, both constructors and `byte_buf/to-string`. The materializer calls `string/copy` for fallback text and returns the owned field otherwise. The struct, two discriminator accessors and two test helpers account for the five additional observed owners outside this four-owner requirement. With the earlier I/O addendum, 288 of 632 scoped owners have rows and 344 still need review. The previous register describes its original 628 owners. [Caller-result contracts](rows.d/io-caller-result.tsv) · [Earlier I/O register](io-fs-env-os-scope.tsv)

## Existing evidence

The IP inline test checks canonical text and an ordinary parse error. The caller-result inline test checks the fallback selected after a structured read error and materialization from the two result branches. Across the new shards eight one-sided evidence entries resolve to two distinct inline declarations. These tests leave file-read success, borrow escape, storage independence and full memory bounds open. All 20 contracts remain blocked. [IP evidence](evidence.d/net-codec-roots.tsv) · [Caller-result evidence](evidence.d/io-caller-result.tsv)

Selected existing stdlib fixture functions exercised address round trips, formatter allocations, request serialization, head and trailer consumption with a suffix, split inputs and typed trailer multiplicity. These ran on native Linux and compiled to Windows x86-64 assembly. The ledger witness schema accepts inline declarations and registered fixture or gate selectors. The standalone stdlib fixture observations are supplementary. Native Windows execution and a complete set of independent positive and adversarial witnesses remain open. [IP tests](../../stdlib/tests/net_ip_api.tl) · [Head tests](../../stdlib/tests/http_head_codec.tl) · [Trailer tests](../../stdlib/tests/http_trailer.tl) · [Policy tests](../../stdlib/tests/http_trailer_policy.tl)
