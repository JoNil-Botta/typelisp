## HTTP, TLS and URL (#7625, partial)

Mark 129 declarations in `stdlib/net/http*.tl`, `stdlib/net/tls*.tl` and
`stdlib/net/url.tl`. Each is returned by an operation or an I/O callback, and
dropping it loses a parse, validation, construction or transport failure, the
only successor parser or body state, a consumed or produced byte count, or an
owned handle. The twelve carriers the HTTPS client marked (`HttpClientNew`,
`HttpClientRequestResult`, `HttpClientRead`, `HttpClientResult`,
`HttpTlsProfileResult`, `tls_client/Start`, `Installed`, `Application`,
`TlsConfigResult`, `TlsConnect`, `TlsIo`, `TlsClose`) keep their marks. The IP,
socket, TCP, UDP and DNS modules stay with their own rollout.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `http_types` | 3 | `HttpFieldLineResult`, `HttpFieldLinePartsResult`, `HttpTypedFieldResult` | Preserve offset-bearing field errors. |
| `http_head_codec` | 16 | `HttpRequestSerializeResult`, `HttpLengthResult`, `HttpStatusLineResult`, `HttpContentLengthResult`, `HttpTransferEncodingResult`, `HttpConnectionFieldResult`, `HttpResponseFieldResult`, `HttpResponsePlanResult`, `HttpTrailerNamesResult`, `HttpResponseFeedResult`, `HttpResponseFinishResult`, `HttpResponseParserNewResult`, `HttpParserLineResult`, `HttpRequestValidationResult`, `HttpRequestHeaderFactsResult`, `HttpPreparedRequestResult` | Preserve head errors, checked lengths, the successor framing state and the parser's consumed count. |
| `http_trailer_policy` | 4 | `HttpTrailerPolicyNewResult`, `HttpTrailerPolicyAddResult`, `HttpTrailerValidationResult`, `HttpTrailerFieldDispositionResult` | Preserve policy and multiplicity errors. |
| `http_trailer` | 5 | `HttpResponseTrailerParserNewResult`, `HttpResponseTrailerFeedResult`, `HttpResponseTrailerFinishResult`, `HttpResponseTrailerFieldsResult`, `HttpResponseTrailerLineResult` | Preserve the successor parser, consumed count, owned fields and errors. |
| `http_body_decode` | 5 | `HttpBodyDecoderNewResult`, `HttpBodyStep`, `HttpBodyFinishResult`, `HttpBodyCompletionResult`, `HttpBodyFramingByteResult` | Preserve decoder errors and progress. `HttpBodyCompletionUnavailable` returns the decoder. |
| `http_body_encode` | 4 | `HttpRequestBodyNewResult`, `HttpRequestBodyStep`, `HttpRequestBodyProgressResult`, `HttpRequestBodyTerminalSizeResult` | Preserve encoder errors and frames. |
| `http_body_source` | 9 | `HttpBodyClose`, `HttpBodyProducerFill`, `HttpBodyProducerFinish`, `HttpBodySourceNew`, `HttpBodyFill`, `HttpBodyFinish`, `HttpBodyPreparedFinish`, `HttpBodyFactoryNew`, `HttpBodyFactoryStep` | Preserve close and producer failures, produced counts and owned sources and factories. |
| `http_exchange` | 10 | `HttpExchangeIo`, `HttpExchangeIdleProbe`, `HttpExchangeStart`, `HttpExchangeHeadStep`, `HttpExchangeBodyStep`, `HttpExchangeSourceStart`, `HttpExchangeSourceStep`, `HttpExchangeDecoderResult`, `HttpExchangePreparation`, `HttpExchangeStageResult` | Preserve transport progress counts, exchange failures and the owned exchange. |
| `http_collect` | 2 | `HttpCollectLimitResult`, `HttpCollectStep` | Preserve limit and collection failures. |
| `http_connector` | 4 | `HttpConnectResult`, `OriginPlanResult`, `SecurityCheck`, `SecureResult` | Preserve connect, plan and TLS rejection and the owned stream. |
| `http_pool` | 12 | `HttpPoolNewResult`, `HttpPoolCheckoutResult`, `HttpPoolBodyRead`, `HttpPoolCollectResult`, `HttpPoolRequestResult`, `HttpPoolSourceResult`, `HttpPoolFactoryResult`, `HttpPoolAuthResult`, `DriveHeadOutcome`, `DriveSourceOutcome`, `RequestStart`, `AuthSend` | Preserve pool failures, the anchored deadline and the leased connection, response, source, factory or returned auth body. |
| `http_client` | 1 | `SendOutcome` | Preserve the send failure and the body owner. |
| `http_redirect` | 3 | `HttpRedirectRequestResult`, `HttpRedirectResult`, `HttpRedirectRebuild` | Preserve the redirect decision and rejections. |
| `http_redirect_chain` | 4 | `ChainStep`, `ChainGate`, `ChainFactoryClose`, `InitialBodyAction` | Preserve chain failures, the factory close status and the body rejection. |
| `http_auth` | 3 | `HttpAuthParseResult`, `AuthStep`, `AuthValueResult` | Preserve challenge parse errors. |
| `http_auth_wire` | 9 | `CredentialCheck`, `ApprovedResult`, `FrameResult`, `OpenResult`, `PublicStart`, `Round`, `FrameSent`, `SourceStart`, `SourceRound` | Preserve credential, framing and round failures and owned material, including the returned frame sink. |
| `http_origin_auth` | 4 | `ProviderResult`, `AuthResult`, `SessionResult`, `AuthDecision` | Preserve provider failures, supplied credentials and the retry decision. |
| `tls_wire` | 19 | `TlsWireCheck`, `TlsRecordHeaderResult`, `TlsRecordStep`, `TlsInnerPlaintextResult`, `TlsHandshakeNext`, `TlsExtensionsResult`, `TlsCodeResult`, `TlsCodesResult`, `TlsBytesResult`, `TlsBytesListResult`, `TlsKeySharesResult`, `TlsKeyShareResult`, `TlsClientHelloResult`, `TlsServerHelloResult`, `TlsCertificateRequestResult`, `TlsCertificateResult`, `TlsCertificateVerifyResult`, `TlsNewSessionTicketResult`, `TlsAlertResult` | Preserve wire errors and record and handshake progress. |
| `tls_transcript` | 4 | `TlsTranscriptNewResult`, `TlsTranscriptStatus`, `TlsTranscriptDigestResult`, `TlsTranscriptHashResult` | Preserve transcript errors. |
| `tls_client_hello` | 1 | `ServerChoice` | Preserve the negotiation error and the retry decision. |
| `tls_client_verify` | 1 | `Verification` | Preserve the certificate rejection. |
| `tls_stream` | 1 | `Session` | Preserve the session start failure. |
| `url` | 5 | `UriReferenceResult`, `HttpUrlResult`, `UrlTextResult`, `UrlAuthorityResult`, `UrlPortResult` | Preserve URL parse errors. |

Exclusions:

- Error payloads and kinds (`*Error`, `*ErrorKind`, `*Failure`,
  `HttpExchangeRejection`, `AuthFailure`, `HttpRedirectNonFollow`,
  `TlsTranscriptError`, `Rejection`) are data.
- Plans, framing, intents, modes and policies: `HttpRequestBodyPlan`,
  `HttpResponseBodyPlan`, `HttpWireFraming`, `HttpRequestBodyIntent`,
  `HttpBodyFraming`, `HttpBodyCapability`, `HttpConnectCapability`,
  `HttpChunkedAuthorization`, `HttpResponseRequestMethod`, `HttpTlsMode`,
  `HttpTlsTrust`, `HttpTransportPolicy`, `HttpOverallDeadline`, the
  `HttpRedirect*Mode` and disclosure enums, `SecurityPlan`,
  `ValidationTime`, `UrlHost`, `UrlPart`, `HttpScheme` and other plain values.
- States, phases and stored reports: the body decoder, encoder, source and
  exchange phases and states, `HttpResponseTrailerParserState`, the transcript
  lifecycle, retry and boundary enums, the `tls_client` phase, end and slot
  enums, `tls_stream` `Health` and `Pump`, `PoolSlot`, `HttpTlsSessionConfig`,
  `RetrySlot`, `ChainSourceReport`, `AttemptHistory` and `ChainHead`.
- Inputs: `HttpExchangeControl`, `HttpExchangeInterest`,
  `HttpExchangeUploadInput`, `HttpExchangeDriveInput`, `ChainBodyInput`,
  `ChainUploadInput`, `HttpClientBody`, `HttpBodyScriptStep`, the auth
  write sinks `AuthWriter`, `FrameSink`, `IdleSink`, `UploadSink` and
  `HttpSecretSink`, `PoolAuthBody`, `HttpClientAuth`, `AuthHeld` and
  `tls_client/TransportStatus`.
- Observations and classifications: `tls_client/Event` (`poll` observes a
  borrowed client), `HttpBodyRemaining`, `HttpRedirectFilter`,
  `HttpBodyTerminalSignal`, `HttpBodyDisposition`, `HttpBodyCompletionKind`,
  the transport retry-safety, disposition and phase enums, and
  `HttpExchangeDisposition`, the success payload of a completed body.

The marks exposed six discards, all body owner closes. `http_client` binds
`_closed` where a terminal failure or a rejected request already outranks the
close status, and where the final response is returned (the client has no slot
for a close status). `tests/integration/http_pool.tl` now requires a clean
factory close on success and binds it before a panic. Every other consumer
already matched, propagated or bound its value. The marked files also drop 15
redundant reborrows.
