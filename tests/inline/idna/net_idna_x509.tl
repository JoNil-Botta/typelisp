(import stdlib.base64)
(import stdlib.byte_buf)
(import stdlib.net_idna as idna)
(import stdlib.net_idna_x509 as handoff)
(import stdlib.profile)
(import stdlib.test)
(import stdlib.x509)

; Synthetic DER used only for SAN identity matching. The two dNSName values
; are XN--BCHER-KVA.Example and 123.456.
(define (certificate) : x509.Certificate
  (match (base64.decode
    (byte_buf.str-as-bytes
      "MIHzMIGmoAMCAQICAQEwBQYDK2VwMAwxCjAIBgNVBAMMAUEwHhcNNTAwMTAxMDAwMDAwWhcNNDkxMjMxMjM1OTU5WjAMMQowCAYDVQQDDAFBMCowBQYDK2VwAyEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACjLTArMCkGA1UdEQQiMCCCFVhOLS1CQ0hFUi1LVkEuRXhhbXBsZYIHMTIzLjQ1NjAFBgMrZXADQQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
    256)
    [(base64.Base64DecodeOk encoded)
      (match (x509.parse-der
        (byte_buf.as-bytes (& encoded))
        (x509.default-limits))
        [(x509.CertificateOk parsed) (return parsed)]
        [_ unit])]
    [_ unit])
  (test.assert-true false "valid certificate fixture")
  (x509.empty-certificate))

; The canonical domain ends here. The copied reference is inserted and
; matched by the caller after this scope.
(define (owned-reference [input : (& str)]) : x509.ServiceReference
  (match (idna.to-ascii input)
    [(idna.Ok domain)
      (let
        [allocated : i64 (profile.alloc-total)]
        [reference : x509.ServiceReference (handoff.dns-reference (& domain))]
        (test.assert-true
          (> (profile.alloc-total) allocated)
          "copy into owned storage")
        reference)]
    [_
      (test.assert-true false "valid lookup domain")
      (x509.Dns (x509.ServiceDnsName ""))]))

(define (add-domain!
  [references : (&mut x509.ServiceReferences)]
  [limits : x509.ServiceIdentityLimits]
  [input : (& str)]
  [canonical : (& str)]
  [accept : bool]) : unit
  (let
    [reference : x509.ServiceReference (owned-reference input)]
    (match (& reference)
      [(x509.Dns name)
        (test.assert-string-eq
          (& name.canonical)
          canonical
          "owned rootless DNS identity")]
      [_ (test.assert-true false "retain the DNS variant")])
    (match (x509.service-reference-add! references reference limits)
      [(x509.ServiceReferenceAdded)
        (test.assert-true accept "X.509 accepted the reference")]
      [(x509.ServiceReferenceAddErr error)
        (test.assert-true
          (and (not accept) (= error.kind (x509.InvalidReference)))
          "preserve X.509 input policy")
        (test.assert-i64-eq references.length 0 "no partial insertion")])))

(define (expect-match
  [cert : (& x509.Certificate)]
  [input : (& str)]
  [canonical : (& str)]
  [san : i64]) : unit
  (let
    [references : x509.ServiceReferences (x509.service-references-new)]
    [limits : x509.ServiceIdentityLimits (x509.service-identity-default-limits)]
    (add-domain! (&mut references) limits input canonical true)
    (match (x509.service-identity cert (& references) limits)
      [(x509.ServiceIdentityMatch reference-index san-index)
        (test.assert-i64-eq reference-index 0 "matching reference")
        (test.assert-i64-eq san-index san "matching SAN")]
      [_
        (test.assert-true
          false
          "certificate identity matches the IDNA reference")])))

(define (check-handoff) : unit
  (let
    [cert : x509.Certificate (certificate)]
    [references : x509.ServiceReferences (x509.service-references-new)]
    (expect-match (& cert) "bücher.Example." "xn--bcher-kva.example" 0)
    (expect-match (& cert) "bücher.Example" "xn--bcher-kva.example" 0)
    (expect-match (& cert) "123.456." "123.456" 1)
    (add-domain!
      (&mut references)
      (x509.service-identity-default-limits)
      "192.0.2.1."
      "192.0.2.1"
      false)))

(test idna-x509-owned-dns-reference (check-handoff))

(define (main) : i64
  (check-handoff)
  0)