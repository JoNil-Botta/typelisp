;; Live Windows registry trust stores through the ntdll-only adapter.
(cfg windows (import stdlib.asn1_der as der))
(import stdlib.byte_buf)
(import stdlib.byte_le as le)
(import stdlib.byte_reader)
(cfg windows (import stdlib.io))
(import stdlib.iterator)
(cfg windows (import stdlib.str_cat))
(import stdlib.string)
(cfg windows (import stdlib.vector))
(cfg windows (import stdlib.x509))
(cfg windows (import stdlib.x509_trust as trust))
(cfg windows (import stdlib.x509_trust_windows as windows))
(cfg windows (import stdlib.x509_trust_windows_host as host))
(cfg windows (import (vector.vector String) as names))

;; Translate a PE RVA using the file-backed portions of the section table.
(define (file-offset
  [image : (& byte_buf.ByteBuf)]
  [sections : i64]
  [count : i64]
  [rva : i64]
  [width : i64]) : i64
  (for [index (iterator.range 0 count)]
    (let
      [section : i64 (+ sections (* 40 index))]
      [displacement : i64 (- rva (le.read-u32 (& image.slots) (+ section 12)))]
      [size : i64 (le.read-u32 (& image.slots) (+ section 16))]
      [offset : i64
        (+ (le.read-u32 (& image.slots) (+ section 20)) displacement)]
      (when
        (and
          (byte_reader.range-present? size displacement width)
          (byte_reader.range-present? image.len offset width))
        (return offset))))
  -1)

(define (name-at?
  [image : (& byte_buf.ByteBuf)]
  [offset : i64]
  [name : (& str)]) : bool
  (let
    [length : i64 (string.string-length name)]
    (unless
      (byte_reader.range-present? image.len offset (+ length 1))
      (return false))
    (for [i (iterator.range 0 length)]
      (let
        [raw : i64 (le.byte-le-at (& image.slots) (+ offset i))]
        [lower : i64
          (if (and (>= raw 65) (<= raw 90))
            (+ raw 32)
            raw)]
        (unless (= lower (cast (string.char-at name i) : i64)) (return false))))
    (= (le.byte-le-at (& image.slots) (+ offset length)) 0)))

;; Check this fixture's direct imports. The OS may load dependencies of the
;; system DLLs itself. The executable must import exactly kernel32 and ntdll.
(define (audited-pe? [image : (& byte_buf.ByteBuf)]) : bool
  (unless (>= image.len 64) (return false))
  (let
    [pe : i64 (le.read-u32 (& image.slots) 60)]
    (unless (byte_reader.range-present? image.len pe 152) (return false))
    (unless
      (and
        (= (le.read-u32 (& image.slots) pe) 0x4550)
        (= (le.read-u16 (& image.slots) (+ pe 24)) 0x20b))
      (return false))
    (let
      [count : i64 (le.read-u16 (& image.slots) (+ pe 6))]
      [sections : i64 (+ pe 24 (le.read-u16 (& image.slots) (+ pe 20)))]
      (unless
        (byte_reader.range-present? image.len sections (* count 40))
        (return false))
      (let
        [rva : i64 (le.read-u32 (& image.slots) (+ pe 144))]
        [table : i64 (file-offset image sections count rva 60)]
        (when (< table 0) (return false))
        (let
          [first : i64
            (file-offset
              image
              sections
              count
              (le.read-u32 (& image.slots) (+ table 12))
              1)]
          [second : i64
            (file-offset
              image
              sections
              count
              (le.read-u32 (& image.slots) (+ table 32))
              1)]
          (for [i (iterator.range (+ table 40) (+ table 60))]
            (unless (= (le.byte-le-at (& image.slots) i) 0) (return false)))
          (or
            (and
              (name-at? image first "kernel32.dll")
              (name-at? image second "ntdll.dll"))
            (and
              (name-at? image first "ntdll.dll")
              (name-at? image second "kernel32.dll"))))))))

;; Replay only the failing entry and print its framing metadata, never its body.
(cfg
  windows
  (define (report-framing [blob : (& byte_buf.ByteBuf)] [offset : i64]) : unit
    (io.println "Blob framing rejected at byte {} of {}" offset blob.len)
    (let
      [header : i64 0]
      (while (byte_reader.range-present? blob.len header 12)
        (let
          [length : i64 (le.read-u32 (& blob.slots) (+ header 8))]
          (when
            (< offset (+ header 12))
            (io.println
              "Property ID {} length {} reserved {} at byte {}"
              (le.read-u32 (& blob.slots) header)
              length
              (le.read-u32 (& blob.slots) (+ header 4))
              header)
            (return unit))
          (set! header (+ header 12 length))))
      (if (= offset blob.len)
        (io.println "Blob ended without a nonempty certificate property")
        (io.println "Incomplete property header at byte {}" offset)))))

(cfg
  windows
  (define (report-der
    [certificate : (& byte_buf.ByteBuf)]
    [limits : x509.Limits]) : unit
    (match (x509.parse-der (byte_buf.as-bytes certificate) limits)
      [(x509.CertificateOk _) (io.println "Certificate DER parsed on replay")]
      [(x509.CertificateErr issue)
        (let
          [reason : String
            (match (& issue.kind)
              [(der.InvalidLimit) "InvalidLimit"]
              [(der.LimitExceeded) "LimitExceeded"]
              [(der.Truncated) "Truncated"]
              [(der.InvalidTag) "InvalidTag"]
              [(der.InvalidLength) "InvalidLength"]
              [(der.InvalidValue) "InvalidValue"]
              [(der.TrailingData) "TrailingData"]
              [(der.Duplicate) "Duplicate"]
              [(der.AlgorithmMismatch) "AlgorithmMismatch"]
              [(der.InvalidTime) "InvalidTime"]
              [(der.InvalidEnvelope) "InvalidEnvelope"]
              [(der.InvalidBase64) "InvalidBase64"]
              [(der.UnsupportedGeneralName tag)
                (io.println "Unsupported GeneralName tag {}" tag)
                "UnsupportedGeneralName"]
              [(der.UnsupportedType tag)
                (io.println "Unsupported DER type {}" tag)
                "UnsupportedType"])]
          (io.println
            "Certificate DER rejected as {} at byte {} of {}"
            reason
            issue.offset
            certificate.len))])))

(cfg
  windows
  (define (report-entry
    [registry : (& windows.Registry)]
    [store : i64]
    [entry : i64]
    [limits : trust.Limits]) : unit
    (match (windows.store-entries registry store limits)
      [(windows.ListOk ordered)
        (let
          [items (names.view (& ordered))]
          (when
            (< entry (length items))
            (let
              [path : String
                (str_cat.str-cat
                  (windows.store-path store)
                  "\\Certificates\\"
                  (string.copy (& (array-ref items entry))))]
              (io.println "Registry leaf {}" path)
              (match (registry.value
                (windows.store-hive store)
                path
                "Blob"
                limits.max-input-bytes)
                [(windows.ValueMissing)
                  (io.println "Registry Blob value is missing")]
                [(windows.ValueMalformed)
                  (io.println
                    "Registry adapter rejected the Blob value type or length")]
                [(windows.Value blob)
                  (match (windows.parse-element (byte_buf.as-bytes (& blob)))
                    [(windows.ElementMalformed offset)
                      (report-framing (& blob) offset)]
                    [(windows.ElementOk element)
                      (report-der (& element.der) limits.certificate)]
                    [(windows.ElementRestrictionInvalid id certificate)
                      (io.println
                        "Restricting property {} is unsupported or invalid"
                        id)
                      (report-der (& certificate) limits.certificate)])]
                [_ (io.println "Registry Blob could not be read on replay")])
              (return unit))))]
      [_ unit])
    (io.println "Registry entry could not be located on replay")))

(cfg
  windows
  (define (report-malformed
    [registry : (& windows.Registry)]
    [error : (& trust.LoadError)]
    [limits : trust.Limits]) : unit
    (match (& error.kind)
      [(trust.Malformed issue entry)
        (io.println "Store error at entry {} byte {}" entry issue.offset)
        (match (& error.source)
          [(trust.WindowsStore name)
            (for [store (iterator.range 0 11)]
              (let
                [store-name : String (windows.store-name store)]
                (when
                  (string.eq name (& store-name))
                  (if (< entry 0)
                    (io.println
                      "Registry adapter rejected {}\\Certificates enumeration"
                      store-name)
                    (report-entry registry store entry limits))
                  (return unit))))
            (io.println "Registry key has invalid policy data")]
          [_ unit])]
      [_ unit])))

(define (main) : i64
  (cfg
    windows
    (begin
      (unless
        (audited-pe? (& (io.read-file (io.arg 0))))
        (io.println "Unexpected Windows trust-store PE imports")
        (return 3))
      (let
        [registry : windows.Registry (host.host-registry)]
        [limits : trust.Limits (trust.default-limits)]
        (match (windows.system-anchors (& registry) limits)
          ;; Every anchor passed the strict DER parser while loading.
          [(windows.SystemOk loaded)
            (if (> (trust.count (& loaded.anchors)) 0)
              42
              1)]
          [(windows.SystemErr error _)
            (io.println "{}" (trust.error-message (& error)))
            (report-malformed (& registry) (& error) limits)
            2])))
    42))