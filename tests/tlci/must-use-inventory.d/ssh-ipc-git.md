## SSH, local IPC and Git (#8197, non-crypto)

Mark 99 declarations at `a223162ed`. Each is returned by an operation, and
dropping it loses a failure, a progress count, a fail-closed classification or
an owned handle. The `stdlib/crypto_*` declarations of #8197 stay with their
own rollout.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `stdlib/ssh_known_hosts_parse` | 4 | `KnownHostsScanResult`, `KnownHostsIdentityResult`, `KnownHostsLookupResult`, `KnownHostsPreflightResult` | Preserve policy-wide parse, identity and lookup errors. |
| `src/git_object_core` | 8 | `ResultGitObjectId`, `ResultGitAdvertisedRef`, `ResultGitObjectHeaders`, `ResultGitCommit`, `ResultGitTree`, `ResultGitTag`, `ResultGitCommitId`, `ResultGitVerifiedCommit` | Preserve object decoding and verification errors. |
| `stdlib/local_ipc` | 6 | `LocalIpcIoResult`, `LocalIpcStatus`, `LocalIpcConnectStep`, `LocalIpcPeerStep`, `LocalIpcIoStep`, `LocalIpcWaitStep` | Preserve close, connect, peer, data and wait failures and progress counts. `Connected` carries a native handle. |
| `stdlib/local_ipc_linux` | 2 | `LinuxIoOutcome`, `LinuxWaitOutcome` (structs) | Carry the step and the slot poison decision. |
| `stdlib/ssh_wire_core` | 7 | `SshWireCheck`, `SshIdentParse`, `SshIdentStep`, `SshFramePlanResult`, `SshFrameResult`, `SshBodyResult`, `SshPacketStep` | Preserve wire errors and consumed counts. |
| `src/git_protocol_core` | 15 | `ResultGitAdvertisement`, `ResultGitCapability`, `ResultGitFormat`, `ResultGitRef`, `ResultGitProtocolId`, `ResultGitUnit`, `ResultGitCapabilityList`, `ResultGitString`, `ResultGitLsRefsPlan`, `ResultGitLsRefs`, `ResultGitLsRef`, `ResultGitFetchPlan`, `ResultGitIds`, `GitFetchEvent`, `GitSessionEvent` | Preserve protocol errors. The two events carry pack bytes, bytes to send, remote failures and protocol errors. |
| `src/git_pkt_line_core` | 4 | `GitPktNext`, `ResultGitPktUnit`, `ResultGitPktBytes`, `ResultGitSideband` | Preserve framing errors and the next packet. |
| `src/git_acquire_core` | 5 | `ResultSelection`, `ResultVerified`, `Status`, `ResultNegotiated`, `ResultCheckout` | Preserve acquisition errors. |
| `src/git_checkout_collision_core` | 3 | `GitCollisionStart`, `GitCollisionInsert`, `GitCollisionTighten` | Preserve collision and budget errors. |
| `src/git_checkout_inventory_core` | 2 | `ResultGitCheckoutInventory`, `ResultGitInventoryBytes` | Preserve inventory errors. |
| `src/git_checkout_plan_core` | 1 | `CheckedObject` | Preserve object verification failures. |
| `src/git_delta_core` | 5 | `ResultGitDeltaVarint`, `ResultGitDeltaOfsBase`, `ResultGitDeltaBytes`, `ResultGitDeltaResolvedSet`, `ResultGitDeltaDependency` | Preserve delta decoding errors. |
| `src/git_http_transport_core` | 2 | `ResultGitHttpEndpoint`, `GitHttpVerdict` | Preserve endpoint and response rejection. |
| `src/git_pack_core` | 7 | `GitPackNew`, `GitPackProgress`, `GitPackResult`, `IdentityResult`, `ResolveResult`, `ResolveStatus`, `IndexResult` | Preserve pack errors and input progress. |
| `src/git_ssh_remote_core` | 6 | `ResultGitSshEndpoint`, `ResultGitSshPath`, `ResultGitSshPort`, `ResultGitSshRemote`, `ResultGitSshCommand`, `ResultGitSshUploadPackRequest` | Preserve remote syntax errors. |
| `stdlib/ssh_agent` | 2 | `EndpointResult`, `KeyCheck` | Preserve endpoint and key rejection. |
| `stdlib/ssh_auth_policy` | 1 | `ConfigResult` | Preserve configuration errors. |
| `stdlib/ssh_codec` | 2 | `Step`, `Encoded` | Preserve framing errors, consumed counts and encode errors. |
| `stdlib/ssh_credentials` | 5 | `Status`, `AlgorithmResult`, `SignResult`, `StateResult`, `Selection` | Preserve provider and sink failures. |
| `stdlib/ssh_exec` | 1 | `Decoded` | Preserve rejection of unmapped messages. |
| `stdlib/ssh_extensions` | 1 | `Read` | Preserve invalid extension data. |
| `stdlib/ssh_kex_exchange` | 1 | `Check` | Preserve key exchange check failures. |
| `stdlib/ssh_kex` | 1 | `ExtensionStep` | Preserve the cursor step and field errors. |
| `stdlib/ssh_key_blob` | 3 | `KeyResult`, `SignatureResult`, `EncodedBlob` | Preserve blob decoding and encoding errors. |
| `stdlib/ssh_known_hosts_hash` | 1 | `DecodedField` | Preserve invalid fields; `Field` owns a secret. |
| `stdlib/ssh_private_key_format` | 1 | `ArmorResult` | Preserve armor errors. |
| `stdlib/ssh_session` | 1 | `Setup` | Preserve configuration errors. |
| `stdlib/ssh_transport_policy` | 1 | `Start` | Preserve start errors. |
| `stdlib/ssh_transport` | 1 | `Io` | Preserve adapter failures and progress counts. |

Exclusions:

- `KnownHostsMarkerStatus`, `KnownHostsSelectorStatus` and
  `KnownHostsKeyStatus` are per-record data stored in `KnownHostsRecord`;
  indeterminate records stay visible through the record.
- `ResultGitObjectRecord` (`Ok` or `Missing`) reports presence.
- `LocalIpcConnectReply` and `LocalIpcIoReply` are adapter return records whose
  marked step field carries the decision; `local_ipc` consumes them.
- Error payloads and kinds (`LocalIpcErrorKind`, `KnownHostsErrorKind`,
  `GitProtocolError`, `GitPackError`, `GitSshRemoteError` and the other
  `*Error`, `Failure`, `Reason`, `Cause` and `Refusal` enums) are data.
- Inputs fed to a state machine (`ProviderOutcome`, `PeerEvent`, `Command`,
  `ChannelEvent`, `MockReply`, `Message`, `Input`) and states or phases
  (`PackPhase`) are not operation results.
- `ssh_known_hosts_hash/Status` is a per-record hash fact, and
  `GitCollisionCheck` classifies a budget comparison.
- Driver step, event and action enums outside the #8197 inventory
  (`GitHttpStep`, `GitSshStep`, `GitSshEnd`, `ssh_transport/Event`,
  `ssh_userauth_client/Event`, and the `Action` enums of `ssh_auth_policy`,
  `ssh_session` and `ssh_transport_policy`) need their own returning-API audit.
- `stdlib/base64.tl`, also in the #8197 inventory, is outside this rollout.

`tests/cli/ssh-ipc-git-must-use.cases` checks a discarded and a handled result
from `ssh_known_hosts_parse`, `local_ipc`, `ssh_wire_core`, `git_object_core`,
`git_pkt_line_core` and `git_protocol_core` through source imports, the
`local_ipc` results through the embedded stdlib (the SSH modules are not
embedded), and a discarded and a handled `LinuxIoOutcome` for the Linux target.
