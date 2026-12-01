;# Canonical manifest records for interchange and ELF build identity.
(import native_link_manifest_types as n)
(import native_link_manifest_wire as wire)
(import native_link_manifest_binary as binary)
(import native_link_manifest_budget as budget)
(import native_link_manifest_codec as codec)
(import stdlib.clone)
(import stdlib.serialize)
(import (serialize.serialize wire n.NativeLinkManifest) as manifest_codec)

(defenum NativeManifestResult
  (NativeManifest n.NativeLinkManifest)
  (NativeManifestFailed codec.NativeCodecError))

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
        (manifest_codec.encode (normalize-manifest (clone.deep (deref value))))]
      (match (binary.encode (& tree) (binary.ManifestDocument) limits)
        [(binary.Encoded data) (codec.NativeBytes data)]
        [(binary.EncodeFailed error)
          (codec.NativeEncodeFailed (codec.WireError error))]))))

(define (decode-manifest-record
  [data : (& b (__tl_dyn-array u8))]
  [limits : (& l binary.Limits)]) : NativeManifestResult
  (match (binary.decode data (binary.ManifestDocument) limits)
    [(binary.DecodeFailed error) (NativeManifestFailed (codec.WireError error))]
    [(binary.Decoded tree)
      (match (manifest_codec.decode tree)
        [(manifest_codec.Err error)
          (NativeManifestFailed (codec.SchemaError error))]
        [(manifest_codec.Ok value)
          (match (encode-manifest-record (& value) limits)
            [(codec.NativeEncodeFailed error) (NativeManifestFailed error)]
            [(codec.NativeBytes canonical)
              (if (codec.bytes-equal? data (& canonical))
                (NativeManifest value)
                (NativeManifestFailed (codec.NonCanonicalRecord)))])])]))