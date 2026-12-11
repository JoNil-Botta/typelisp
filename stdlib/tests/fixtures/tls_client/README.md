# TLS client fixtures

The OpenSSL trace uses a P-256 test scalar of one, a client random containing
00 through 1f, SNI localhost and ALPN h2. An OpenSSL TLS 1.3 server negotiated
AES-128-GCM, signed CertificateVerify using RSA-PSS and presented an RSA
certificate signed with PKCS#1 v1.5. It verified the client's Finished,
read the seven bytes `request` and sent `response`. Rows hold hexadecimal
transport records, including record headers.

The client offers rsa_pss_rsae_sha384 and ecdsa_secp384r1_sha384 since
2026-12-11, which changed its ClientHello and so every later key. The captures
were resealed outside the repository with the Python `cryptography` package:
the client scalar of one makes each traffic secret computable from the
ServerHello, so every record was decrypted under the old ClientHello and sealed
at the same epoch, sequence number and length under the new one, with a fresh
CertificateVerify and Finished. ServerHello and all other plaintext are
unchanged. `rsa_sha384` is the OpenSSL flight signed with RSA-PSS-SHA384.

The coalesced, split, negative and KeyUpdate records were sealed independently
with AES-GCM using OpenSSL's traffic-secret log and RFC 9846 HKDF labels.
Bad-signature and bad-Finished records have valid AEAD tags. The epochs file
continues the same server application epoch across 192 successive KeyUpdates.
The retry trace uses an ECDSA-signed P-256 leaf and its own explicit CA. It
checks a cookie-only retry, an initial CertificateRequest, and the client's
empty Certificate and Finished against independently computed record bytes.
Its CA and leaf were replaced when it was resealed, since the old leaf key was
not kept. The `p384*` rows continue the same retry with a P-384 leaf from that
CA; the `*_wrong_scheme` rows carry valid signatures under a scheme that does
not belong to the leaf's curve.

The loopback fixture uses a disposable RSA leaf private key and a certificate
signed using RSA-PSS. The live client authenticates the 127.0.0.1 IP SAN while
sending the independent DNS SNI sni.test. The test uses validation time
1798761600000 ms, starts one local OpenSSL server on a kernel-assigned port,
verifies the HTTP response and closes both TLS directions. The root private
key is unnecessary for any test.

RFC 8448 sections 3 and 5 provide the published wire, transcript, schedule
and record vectors in the existing TLS suites. That RFC's simple-handshake
leaf has a 1024-bit RSA key and no service SAN. The authenticated client
fixtures exercise the production key and identity requirements.

The rfc8448 file contains the published section 5 P-256 private input,
peer point, handshake messages and encrypted records in hexadecimal. The
client key adapter consumes the retried transcript, authenticates the
encrypted server flight, verifies Finished and reproduces the exact encrypted
client Finished. The crossed-update rows check a one-byte partial write,
simultaneous update requests, both responses and the second traffic epoch.

The limits trace reuses the captured handshake and traffic secrets. Its
834-byte Certificate body has a four-byte handshake header split across two
authenticated records. Separate rows carry the remaining body, an empty
server certificate list, and expected fatal alert ciphertexts. The five-byte
fragment rows replay the captured handshake at the minimum client record
limits and give the expected first application-epoch KeyUpdate.

The admission rows reuse the captured leaf. One carries a nonempty server
Certificate context. Two attach an unoffered `status_request` extension to
the leaf or its issuer. Separate records give the expected fatal alerts.
