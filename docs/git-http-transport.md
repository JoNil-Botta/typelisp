# Git smart-HTTP transport

`src/git_http_transport_core.tl` runs one `git_protocol_core` fetch session
over the smart HTTP protocol, composed on the injected-I/O exchange in
`stdlib/net/http_exchange.tl`. It opens no socket and never performs I/O
itself. The caller connects, waits and enforces deadlines; the production
wiring is separate (#7081).

## Requests

`git-http-endpoint` takes a parsed `url.HttpUrl` for the repository and
derives two URLs. It drops exactly one trailing `/` from the path and appends
`/info/refs` for discovery and `/git-upload-pack` for the POST. Any existing
query is kept on both requests. `service=git-upload-pack` is appended to the
discovery query only, joined with `&`. A repository URL with a fragment, or
with a query that already names `service`, is refused. Userinfo never gets
this far, because `url.parse-http-url` rejects it.

A fetch is exactly two exchanges:

1. `GET <repo>/info/refs?service=git-upload-pack` with `Git-Protocol:
   version=2`. The response must be `200` with media type
   `application/x-git-upload-pack-advertisement`. The media type is compared
   after lowercasing and stripping parameters and whitespace, and there must
   be exactly one `Content-Type`. The body must start with the
   `# service=git-upload-pack` packet and its flush, or with `version 2`;
   only a v2 server may omit the service header. The advertisement must end
   at the flush that completes it.
2. `POST <repo>/git-upload-pack` with `Content-Type:
   application/x-git-upload-pack-request`, `Accept:
   application/x-git-upload-pack-result` and a fixed-length body holding the
   session's request. `Git-Protocol: version=2` is sent only when the server
   advertised v2. A v0/v1 fallback POST omits it, so the server cannot answer
   in a protocol the request was not written for. The response must be `200`
   with media type `application/x-git-upload-pack-result`.

Each response body is fed to the session as it arrives. Pack bytes leave as
`GitHttpPack` events, one per sideband packet, so the pack is never buffered
whole. Bytes after the session's terminal flush are a protocol error.

## Driving

Start with `git-http-start endpoint session limits connection`, then call
`git-http-step` on each `GitHttpWait`. `HttpExchangeAdvance` means step again
immediately; any other interest means wait for that transport readiness, as
for an exchange step. Each step makes at most one exchange call. If the
discovery response closes its connection, the adapter returns
`GitHttpNeedConnection`; supply a fresh connection to the same origin with
`git-http-connect`. `GitHttpComplete` returns the session facts and the
POST's connection disposition.

Passing `HttpExchangeCancel` or `HttpExchangeTimeout` closes the current
connection at once and fails with `GitHttpCancelled` or `GitHttpTimedOut`.
Dropping a transport also closes its connection.

## Version 1 policy

- No retries. A redirect (3xx) fails as `GitHttpRedirect`, and `401` or `407`
  fails as `GitHttpAuthentication`. Nothing is followed or replayed, so no
  credential, cookie or request body crosses to another origin or downgrades
  to plain HTTP. Redirect and authentication policy can be layered on later
  through `http_redirect_chain`.
- No ls-refs. `git_protocol_core`'s session fetches the wants it is given.
  v2 callers must supply object IDs until the session gains an ls-refs step.
- Bounds (`GitHttpLimits`):
  - The exchange limits bound heads, chunks and each I/O call.
  - `max-request-bytes` bounds the POST body. A want list longer than the
    session's `max-refs` also fails, before any POST byte is written.
  - `max-discovery-bytes` and `max-response-bytes` bound the two response
    bodies, whether their length is declared or counted.
  - The session's own limits bound refs, capabilities and remote text.
- Errors (`GitHttpError`) say which request failed and why. They carry
  status codes and categories but never a URL, header or response byte.
  The exception is `GitHttpRemoteFailed`: remote `ERR` text that the session
  has sanitized and cut to `max-text-bytes`.

## Fixtures

`src/git_http_transport_tests.tl` replays real `git http-backend` bodies (git
2.56) for a one-commit repository through scripted HTTP/1.1 connections. It
covers every read split from 1 to 17 bytes, fixed and chunked framing, and
failures in status, media type, preamble, size, truncation and cancellation.
`tests/integration/git_http_transport_smoke.tl` runs the same harness
natively.

To regenerate the fixtures, run this in a scratch directory:

```sh
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=t \
  GIT_COMMITTER_EMAIL=t@e GIT_AUTHOR_DATE=2000-01-01T00:00:00Z \
  GIT_COMMITTER_DATE=2000-01-01T00:00:00Z
git init -q -b main work && printf 'hi\n' > work/a
git -C work add a && git -C work -c commit.gpgsign=false commit -qm one
git clone -q --bare work repo.git   # HEAD f8b5a0a4a14b1c03b92881af972930cd93adf4a6
cgi() { env -i PATH="$PATH" GIT_PROJECT_ROOT="$PWD" GIT_HTTP_EXPORT_ALL=1 \
  REQUEST_METHOD="$1" PATH_INFO="$2" QUERY_STRING="$3" CONTENT_TYPE="$4" \
  GIT_PROTOCOL="$5" CONTENT_LENGTH="$6" git http-backend; }
cgi GET /repo.git/info/refs service=git-upload-pack "" version=2 > v2-refs.cgi
cgi GET /repo.git/info/refs service=git-upload-pack "" "" > v0-refs.cgi
```

Write the session's requests to `v2-req` and `v0-req`. These are
`gh-v2-request` and `gh-v0-request` in the tests: a shallow, `ofs-delta`
fetch of the commit above. Then run:

```sh
cgi POST /repo.git/git-upload-pack "" application/x-git-upload-pack-request \
  version=2 "$(wc -c < v2-req)" < v2-req > v2-fetch.cgi
cgi POST /repo.git/git-upload-pack "" application/x-git-upload-pack-request \
  "" "$(wc -c < v0-req)" < v0-req > v0-fetch.cgi
```

Keep only the body after the CGI headers' blank line, hex-encode it into
`gh-v2-refs`, `gh-v0-refs`, `gh-v2-fetch` and `gh-v0-fetch`, and set `gh-pack`
to the concatenated sideband-1 payload. Progress text differs between git
versions, so `gh-pack` must be refreshed at the same time.
