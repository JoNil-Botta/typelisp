# Network core must-use inventory

Decisions for handwritten outcome enums in `stdlib/net*.tl` and
`stdlib/net/**`, excluding the HTTP and TLS modules (#7625). A marked value
carries a recoverable failure, an owned resource or the only successor state,
so callers must consume it or bind it to an underscore-prefixed name.
`tests/cli/net-core-must-use.cases` checks a sample through source and
embedded stdlib.

## Marked

| Module | Declarations |
| --- | --- |
| `net.tl` | `NetStatus`, `SocketAddrResult`, `NetStep`, `NetWaitSlice`, `OwnerResult`, `CreateResult`, `TcpStreamResult`, `TcpListenerResult`, `UdpSocketResult`, `TcpAcceptResult`, `NetOptionResult`, `NetPendingError` |
| `net_linux_core.tl` | `PollResult` |
| `net_windows_winsock.tl` | `WinsockTableResult`, `WinsockSocketResult`, `WinsockDuplicateResult`, `WinsockIdentityResult`, `WinsockAcquireResult` |
| `net_windows_socket.tl` | `SlotLookup`, `OwnerLookup` |
| `net_idna.tl` | `LabelValidation`, `LabelConversion` (`Result` was already marked) |
| `net/connect.tl` | `Result` |
| `net/dns_name.tl` | `DnsNameResult` |
| `net/dns/wire.tl` | `DnsNameResult`, `DnsQueryResult`, `DnsResponseResult`, `DnsMatchResult` |
| `net/idna_punycode.tl` | `EncodeResult`, `DecodeResult` |
| `net/ip.tl` | `Ipv4AddrResult`, `Ipv6AddrResult`, `IpAddrResult`, `Ipv6PartResult` |
| `net/resolver.tl` | `ResolveResult`, `OpenResult`, `ReloadResult`, `QuestionResult` |
| `net/resolver_cache.tl` | `LookupResult`, `InsertResult` |
| `net/resolver_config.tl` | `NameserverResult`, `HostsSnapshotResult`, `ResolverConfigResult`, `ConfigStatus` |
| `net/resolver_config_linux.tl` | `ConfigBytesResult`, `ConfigReadStep` |
| `net/resolver_hosts_windows.tl` | `FileRead` |
| `net/resolver_iphelper_windows.tl` | `LoadResult` |
| `net/resolver_linux.tl`, `net/resolver_windows.tl` | `OpenResult` |
| `net/resolver_policy.tl` | `Plan`, `Host` |
| `net/resolver_query.tl` | `ResolverQuestionOutcome`, `Exchange`, `ClockCheck` |
| `net/url.tl` | `UriReferenceResult`, `HttpUrlResult`, `UrlTextResult`, `UrlAuthorityResult`, `UrlPortResult` |

## Excluded

- `net_idna.LabelResult`: a label boundary or its absence, with no failure.
- `net/resolver_query.SocketFailure`: stored evidence inside `QueryError`,
  not an operation outcome.
- Error kinds, error records, option and family selectors, and plain address
  values are data.

## Acknowledged discards

Error paths that close or release a socket after an earlier failure bind the
close outcome to `_close-after-failure` or `_release-after-failure`, so the
first failure stays the reported one. Lexical owner cleanup binds
`_cleanup-close` because it has no caller to report to.
