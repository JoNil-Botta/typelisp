;# Canonical manifest records for interchange and ELF build identity.
(import native_link_manifest_types as n)
(import native_link_manifest_wire as wire)
(import native_link_manifest_binary as binary)
(import native_link_manifest_budget as budget)
(import native_link_manifest_codec as codec)
(import stdlib.clone)
(import native_link_manifest_encoder as encoder)
(import (encoder.encoder n.NativeLinkManifest) as manifest_encoder)

(define (normalize-manifest [value : n.NativeLinkManifest]) : n.NativeLinkManifest
  (set! value.roots (codec.sort-roots value.roots))
  value)

(define (encode-manifest-record
  [value : (& v n.NativeLinkManifest)]
  [limits : (& l binary.Limits)]) : codec.NativeBytesResult
  (let
    [check : budget.Budget (budget.new limits)]
    (budget.observe n.NativeLinkManifest (deref value) (&mut check))
    (when
      (not check.ok)
      (return (codec.NativeEncodeFailed (codec.InputBudgetExceeded))))
    (let
      [tree : wire.Value
        (manifest_encoder.encode
          (normalize-manifest (clone.deep (deref value))))]
      (match (binary.encode (& tree) (binary.ManifestDocument) limits)
        [(binary.Encoded data) (codec.NativeBytes data)]
        [(binary.EncodeFailed error)
          (codec.NativeEncodeFailed (codec.WireError error))]))))